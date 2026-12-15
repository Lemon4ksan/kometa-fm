// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Standalone interactive terminal UI binary (`kometa-tui`) backed by `kometa-d`.
import std;
import os;
import platform.loon;
import loon from "nicodes/loon@v0.7.1";
import loon.terminal;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import kometa_tui from ".";

fn parse_u16_cli(s: const u8[:]) -> u16, bool {
    guard s.len > 0 else { return 0, false; }
    var v: i64 = 0;
    for b in s {
        guard b >= '0' && b <= '9' else { return 0, false; }
        v = v * 10 + (b - '0');
        guard v <= 65535 else { return 0, false; }
    }
    return v as! u16, true;
}

fn main() {
    var port_ovr:  u16      = 0;
    var dir_ovr:   u8[>..]  = [];
    var arg_text:  u8[>..]  = [];
    var arg_spans: i64[>..] = [];
    var allow_spawn = true;

    let argc = kometa_ipc::proc_arg_count();
    for k in argc {
        let s = arg_text.len;
        kometa_ipc::proc_arg(k, arg_text);
        arg_spans.push(s);
        arg_spans.push(arg_text.len);
    }

    var raw: const u8[:][>..] = [];
    for k in argc {
        raw.push(arg_text[arg_spans[k * 2]..arg_spans[k * 2 + 1]]);
    }

    var open_uris: const u8[:][>..] = [];
    var i:         i64              = 1;
    let raw_len = raw.len;
    while i < raw_len {
        if raw[i] == "--port" && i + 1 < raw_len {
            i += 1;
            let p, ok = parse_u16_cli(raw[i]);
            if ok { port_ovr = p; }
        } else if raw[i] == "--dir" && i + 1 < raw_len {
            i += 1;
            dir_ovr.clear();
            dir_ovr.append(raw[i]);
        } else if raw[i] == "--no-spawn" {
            allow_spawn = false;
        } else if raw[i].len > 0 {
            open_uris.push(raw[i]);
        }
        i += 1;
    }

    let port, ok_p = kometa_tui::tui_discover_or_spawn(dir_ovr[..], port_ovr, allow_spawn);
    if !ok_p {
        print("kometa-tui: kometa-d is not running and could not be started\n");
        exit(1);
    }

    var tok_buf: u8[>..] = [];
    let _ = kometa_tui::tui_read_daemon_token(dir_ovr[..], tok_buf);

    for uri_i in open_uris.len {
        var clean: u8[>..] = [];
        kometa_tui::tui_clean_dropped_uri(open_uris[uri_i], clean);
        if clean.len > 0 && clean.len <= 256 {
            var cmd = kometa_ipc::DaemonCmd {
                kind: if uri_i == 0 {
                    kometa_ipc::DaemonCmdKind.QueueOpenUri
                } else {
                    kometa_ipc::DaemonCmdKind.QueueAddUri
                },
                ..
            };
            kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, clean[..]);
            let _ = kometa_tui::tui_http_post_cmd(port, cmd, tok_buf[..]);
        }
    }

    var model = kometa_tui::TuiModel { .. };
    kometa_tui::model_init(model);
    model.port = port;
    let _ = kometa_tui::tui_sync_daemon_token(model, dir_ovr[..]);
    model.show_welcome = kometa_tui::tui_mark_first_open(dir_ovr[..]);
    kometa_tui::tui_theme_ensure_init();
    var ddir: u8[>..] = [];
    if kometa_ipc::resolve_data_dir(dir_ovr[..], ddir) && ddir.len > 0 {
        var base: u8[>..] = [];
        base.append(ddir[..]);
        if base[base.len - 1] != '/' && base[base.len - 1] != '\\' { base.push('/'); }
        let themes_dir = str(base[..], "themes");
        let _ = kometa_tui::tui_theme_load_dir(kometa_tui::g_theme_reg, themes_dir[..]);
        let plugins_dir = str(base[..], "plugins");
        let _ = kometa_tui::vis_plugin_scan_dir(kometa_tui::g_wasm_reg, plugins_dir[..]);
        let milk_dir = str(base[..], "milk");
        let _ = kometa_tui::milk_scan_dir(kometa_tui::g_milk_reg, milk_dir[..]);
        let cfg = str(base[..], "tui_vis.json");
        if cfg.len <= 256 {
            for ci in cfg.len { model.vis_cfg_path[ci] = cfg[ci]; }
            model.vis_cfg_len = cfg.len as! u16;
            if kometa_tui::vis_layout_load_json(model.vis_layout, cfg[..]) {
                kometa_tui::tui_sync_theme_from_layout(model);
                kometa_tui::model_sync_prefs_from_layout(model);
            }
        }
    }
    let exe_arg = if raw.len > 0 { raw[0] } else { "" };
    let _ = kometa_tui::pm_bridge_init(ddir[..], exe_arg);
    defer kometa_tui::vis_plugin_free_all(kometa_tui::g_wasm_pool);
    defer kometa_tui::milk_pool_free_all(kometa_tui::g_milk_pool);
    defer kometa_tui::pm_bridge_shutdown(kometa_tui::g_pm_bridge);

    var opts = loon_terminal::options();
    opts.input = loon::InputModes {
        mouse:         loon::MouseMode.Drag,
        paste:         true,
        extended_keys: false,
        ..
    };

    let ok_run = loon_terminal::run(opts) { session =>
        kometa_tui::tui_run(session, model)
    };
    if !ok_run {
        print("kometa-tui: terminal session failed\n");
        exit(1);
    }
}

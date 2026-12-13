// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Standalone CLI entrypoint (`kometa-soloist`) for the Spotify Connect (Soloist) source plugin.
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import kometa_soloist from ".";

const SOLOIST_PLUGIN_VERSION: const u8[:] = "0.1.0";

fn print_usage() {
    print("kometa-soloist ", SOLOIST_PLUGIN_VERSION, " (abi ", kometa_soloist::SOLOIST_PLUGIN_ABI, ")\n");
    print("usage: kometa-soloist [options]\n");
    print("options:\n");
    print("  -h, --help                Show this help and exit\n");
    print("  -v, --version             Show version and exit\n");
    print("  --pair                    Run Spotify Connect pairing mode (--pair)\n");
    print("  --host-ws <url>           Kometa host WebSocket URL (ws://127.0.0.1:<port>/ws/plugin)\n");
    print("  --data-dir <dir>          Plugin data directory for soloist_data/soloist_cache\n");
    print("  --soloist-path <path>     Path to user-supplied Spotify Soloist executable\n");
    print("  --api-key <key>           Spotify Soloist API key (never logged)\n");
    print("  --device-name <name>      Spotify Connect speaker name (default: Kometa FM)\n");
    print("env:\n");
    print("  KOMETA_HOST_WS_URL, KOMETA_HUB_PORT, KOMETA_PLUGIN_TOKEN, KOMETA_DATA_DIR\n");
}

fn parse_u16_str(s: const u8[:]) -> u16, bool {
    guard s.len > 0 else { return 0, false; }
    var v: i64 = 0;
    for b in s {
        guard b >= '0' && b <= '9' else { return 0, false; }
        v = v * 10 + (b - '0');
        guard v <= 65535 else { return 0, false; }
    }
    guard v > 0 && v <= 65535 else { return 0, false; }
    return v as! u16, true;
}

fn cli_take_val(
    raw_arg: const u8[:],
    flag:    const u8[:],
    idx:     i64&,
    argc:    i64,
    out_val: u8[>..]&,
) -> i32 {
    if raw_arg == flag {
        if idx + 1 >= argc { return -1; }
        idx += 1;
        out_val.clear();
        arg(idx, out_val);
        return 1;
    }
    if raw_arg.len > flag.len + 1 && starts_with(raw_arg, flag) && raw_arg[flag.len] == '=' {
        out_val.clear();
        out_val.append(raw_arg[(flag.len + 1)..]);
        return 1;
    }
    return 0;
}

fn cli_take_opt(
    raw_arg:      const u8[:],
    idx:          i64&,
    argc:         i64,
    host_ws_url:  u8[>..]&,
    data_dir:     u8[>..]&,
    soloist_path: u8[>..]&,
    api_key:      u8[>..]&,
    device_name:  u8[>..]&,
) -> i32 {
    let flags = ["--host-ws", "--data-dir", "--soloist-path", "--api-key", "--device-name"];
    var val: u8[>..] = [];
    for f, k in flags {
        let rc = cli_take_val(raw_arg, f, idx, argc, val);
        if rc < 0 { return -1; }
        if rc == 1 {
            if k == 0 { host_ws_url.clear(); host_ws_url.append(val[..]); }
            else if k == 1 { data_dir.clear(); data_dir.append(val[..]); }
            else if k == 2 { soloist_path.clear(); soloist_path.append(val[..]); }
            else if k == 3 { api_key.clear(); api_key.append(val[..]); }
            else { device_name.clear(); device_name.append(val[..]); }
            return 1;
        }
    }
    return 0;
}

fn main() {
    var host_ws_url:  u8[>..] = [];
    var plugin_token: u8[>..] = [];
    var data_dir:     u8[>..] = [];
    var soloist_path: u8[>..] = [];
    var api_key:      u8[>..] = [];
    var device_name:  u8[>..] = [];
    var pair_once = false;

    let argc = arg_count();
    var arg_buf: u8[>..] = [];
    var i:       i64     = 1;
    while i < argc {
        arg_buf.clear();
        arg(i, arg_buf);
        let a = arg_buf[..];
        if a == "-h" || a == "--help" {
            print_usage();
            exit(0);
        } else if a == "-v" || a == "--version" {
            print("kometa-soloist ", SOLOIST_PLUGIN_VERSION, " (abi ", kometa_soloist::SOLOIST_PLUGIN_ABI, ")\n");
            exit(0);
        } else if a == "--pair" {
            pair_once = true;
        } else {
            let matched = cli_take_opt(a, i, argc, host_ws_url, data_dir, soloist_path, api_key, device_name);
            if matched < 0 {
                write_stderr("kometa-soloist: missing value for option\n");
                exit(2);
            }
            if matched == 0 {
                write_stderr("kometa-soloist: unknown option (pass --help for usage)\n");
                exit(2);
            }
        }
        i += 1;
    }

    var env_buf: u8[>..] = [];
    if host_ws_url.len == 0 {
        if env("KOMETA_HOST_WS_URL", env_buf) && env_buf.len > 0 {
            host_ws_url.append(env_buf[..]);
        } else {
            env_buf.clear();
            if env("KOMETA_HUB_PORT", env_buf) {
                let p, ok_p = parse_u16_str(env_buf[..]);
                if ok_p { let _ = kometa_soloist::build_hub_ws_url(p, host_ws_url); }
            }
        }
    }
    env_buf.clear();
    if env("KOMETA_PLUGIN_TOKEN", env_buf) && env_buf.len > 0 {
        plugin_token.append(env_buf[..]);
    }
    if data_dir.len == 0 {
        env_buf.clear();
        if env("KOMETA_DATA_DIR", env_buf) && env_buf.len > 0 {
            data_dir.append(env_buf[..]);
        } else {
            env_buf.clear();
            if env("KOMETA_PLUGIN_DATA_DIR", env_buf) && env_buf.len > 0 {
                data_dir.append(env_buf[..]);
            }
        }
    }
    if device_name.len == 0 {
        device_name.append(kometa_soloist::SOLOIST_DEFAULT_DEV_NAME);
    }
    if host_ws_url.len == 0 && !pair_once {
        write_stderr("kometa-soloist: missing --host-ws or KOMETA_HOST_WS_URL (pass --help for usage)\n");
        exit(2);
    }

    var cfg = kometa_soloist::SoloistConfig { .. };
    guard kometa_soloist::set_config_fields(
        cfg,
        soloist_path[..],
        api_key[..],
        device_name[..],
        "",
        data_dir[..],
    ) else {
        write_stderr("kometa-soloist: configuration field exceeds capacity\n");
        exit(2);
    };

    let code = kometa_soloist::run_soloist_plugin(host_ws_url[..], plugin_token[..], cfg, pair_once);
    exit(code);
}

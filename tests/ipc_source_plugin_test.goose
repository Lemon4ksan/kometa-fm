// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: ipc source plugin ok
import std;
import os;
import json;
import kometa_ipc from "../ipc";

fn run_child_worker(mode: const u8[:]) {
    if mode == "exit10" {
        var cwd: u8[>..] = [];
        let _ = kometa_ipc::proc_cwd(cwd);
        var port_v: u8[>..] = [];
        var tok_v:  u8[>..] = [];
        var ddir_v: u8[>..] = [];
        var path_v: u8[>..] = [];
        let has_port = env("KOMETA_HUB_PORT", port_v);
        let has_tok = env("KOMETA_PLUGIN_TOKEN", tok_v);
        let has_ddir = env("KOMETA_PLUGIN_DATA_DIR", ddir_v);
        let has_path = env("PATH", path_v) || env("Path", path_v);
        print("PORT=", if has_port { port_v[..] } else { "" }, "\n");
        print("TOKEN=", if has_tok { tok_v[..] } else { "" }, "\n");
        print("DDIR=", if has_ddir { ddir_v[..] } else { "" }, "\n");
        print("HAS_PATH=", if has_path && path_v.len > 0 { "1" } else { "0" }, "\n");
        print("CWD=", cwd[..], "\n");
        write_stderr("ERR_LINE\n");
        flush_stdout();
        exit(10);
    }
    if mode == "sleep" {
        print("CHILD_READY\n");
        flush_stdout();
        for _ in 200 {
            sleep_ms(50);
        }
        exit(0);
    }
    exit(2);
}

fn cleanup_dir_tree(dir: const u8[:]) {
    guard is_dir(dir) else { return; }
    var dir_buf:  u8[>..]  = [];
    var dir_offs: i64[>..] = [];
    var dir_lens: i64[>..] = [];
    dir_offs.push(0);
    dir_lens.push(dir.len);
    dir_buf.append(dir);

    var listing: u8[>..] = [];
    var p:       u8[>..] = [];
    var idx:     i64     = 0;
    while idx < dir_offs.len {
        let off = dir_offs[idx];
        let dlen = dir_lens[idx];
        let cur = dir_buf[off..(off + dlen)];
        listing.clear();
        if list_dir(cur, listing) {
            each_split(listing[..], '\n') { line =>
                let name = trim(line);
                if name.len > 0 {
                    p.clear();
                    p.append(cur);
                    p.push('/');
                    p.append(name);
                    if is_dir(p[..]) {
                        dir_offs.push(dir_buf.len);
                        dir_lens.push(p.len);
                        dir_buf.append(p[..]);
                    } else {
                        let _ = delete_file(p[..]);
                    }
                }
            };
        }
        idx += 1;
    }

    var rev = dir_offs.len - 1;
    while rev >= 0 {
        let off = dir_offs[rev];
        let dlen = dir_lens[rev];
        let _ = delete_dir(dir_buf[off..(off + dlen)]);
        rev -= 1;
    }
}

fn is_lower_hex_64(s: const u8[:]) -> bool {
    guard s.len == 64 else { return false; }
    for b in s {
        let ok = (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f');
        if !ok { return false; }
    }
    return true;
}

fn test_exe_dir_csprng_and_private_write(base: const u8[:]) {
    var exe_dir: u8[>..] = [];
    assert(kometa_ipc::proc_exe_dir(exe_dir));
    assert(exe_dir.len > 0 && is_dir(exe_dir[..]));

    var tok1: u8[>..] = [];
    assert(kometa_ipc::random_token_hex(tok1, 32));
    assert(is_lower_hex_64(tok1[..]));
    let tok2, ok2 = kometa_ipc::random_token_hex(32);
    assert(ok2 && is_lower_hex_64(tok2[..]));
    assert(tok1[..] != tok2[..]);
    let _, bad_len_zero = kometa_ipc::random_token_hex(0);
    assert(!bad_len_zero);
    let _, bad_len_big = kometa_ipc::random_token_hex(257);
    assert(!bad_len_big);

    let priv_dir = str(base, "/priv");
    assert(make_dir(priv_dir));
    let secret_path = str(priv_dir, "/config.json");
    assert(kometa_ipc::write_file_private(secret_path, "{\"api_key\":\"secret-1\"}\n"));
    var got: u8[>..] = [];
    assert(read_file(secret_path, got));
    assert(got[..] == "{\"api_key\":\"secret-1\"}\n");

    // Atomic overwrite must replace contents and leave zero temp files behind.
    assert(kometa_ipc::write_file_private(secret_path, "{\"api_key\":\"secret-2\"}\n"));
    got.clear();
    assert(read_file(secret_path, got));
    assert(got[..] == "{\"api_key\":\"secret-2\"}\n");
    var listing: u8[>..] = [];
    assert(list_dir(priv_dir, listing));
    assert(trim(listing[..]) == "config.json");

    // Empty file private write and fail-closed invalid path
    let empty_path = str(priv_dir, "/empty.txt");
    assert(kometa_ipc::write_file_private(empty_path, ""));
    assert(file_exists(empty_path));
    assert(!kometa_ipc::write_file_private("", "data"));
}

fn test_supervised_process_and_env_merge(base: const u8[:]) {
    var self_exe: u8[>..] = [];
    kometa_ipc::proc_arg(0, self_exe);
    assert(self_exe.len > 0);

    let work_dir = str(base, "/work");
    assert(make_dir(work_dir));
    var work_canon: u8[>..] = [];
    var wk = kometa_ipc::PathKind.Missing;
    assert(kometa_ipc::proc_canonical_path(work_dir, work_canon, wk));
    assert(wk == kometa_ipc::PathKind.Dir);

    let tok, ok_t = kometa_ipc::random_token_hex(32);
    assert(ok_t);
    var env_nul: u8[>..] = [];
    assert(kometa_ipc::proc_build_plugin_env(48123, tok[..], work_canon[..], env_nul));

    let args1: const u8[:][2] = ["--child-worker", "exit10"];
    var args_nul: u8[>..] = [];
    assert(kometa_ipc::proc_pack_nul(args1[..], args_nul));

    let h1 = kometa_ipc::proc_spawn_supervised(self_exe[..], args_nul[..], env_nul[..], work_canon[..]);
    assert(h1 != 0);
    assert(kometa_ipc::proc_supervised_pid(h1) > 0);

    var code: i32 = 0;
    var exited = false;
    for _ in 200 {
        if kometa_ipc::proc_poll_exit(h1, code) {
            exited = true;
            break;
        }
        sleep_ms(20);
    }
    assert(exited && code == 10);

    var logs: u8[>..] = [];
    for _ in 10 {
        let _ = kometa_ipc::proc_read_log(h1, logs);
        sleep_ms(5);
    }
    kometa_ipc::proc_terminate(h1);

    let log_s = logs[..];
    assert(find(log_s, "PORT=48123") >= 0);
    assert(find(log_s, str("TOKEN=", tok[..])[..]) >= 0);
    assert(find(log_s, str("DDIR=", work_canon[..])[..]) >= 0);
    assert(find(log_s, "HAS_PATH=1") >= 0);
    assert(find(log_s, "ERR_LINE") >= 0);

    // Slice overload + non-blocking poll while alive + immediate kill via proc_terminate
    let args2: const u8[:][2] = ["--child-worker", "sleep"];
    let envs2: const u8[:][1] = ["KOMETA_TEST_SLICE=ok"];
    let h2 = kometa_ipc::proc_spawn_supervised(self_exe[..], args2[..], envs2[..], work_canon[..]);
    assert(h2 != 0);
    let child_pid = kometa_ipc::proc_supervised_pid(h2);
    assert(child_pid > 0 && kometa_ipc::proc_is_alive(child_pid));

    var code2: i32 = 0;
    assert(!kometa_ipc::proc_poll_exit(h2, code2));

    var logs2: u8[>..] = [];
    var saw_ready = false;
    for _ in 100 {
        let _ = kometa_ipc::proc_read_log(h2, logs2);
        if find(logs2[..], "CHILD_READY") >= 0 {
            saw_ready = true;
            break;
        }
        sleep_ms(20);
    }
    assert(saw_ready);
    assert(!kometa_ipc::proc_poll_exit(h2, code2));

    kometa_ipc::proc_terminate(h2);
    sleep_ms(50);
    assert(!kometa_ipc::proc_is_alive(child_pid));
}

fn host_entry_key() -> const u8[:] {
    return match kometa_ipc::proc_platform() {
        Windows => "entry_windows",
        MacOS => "entry_macos",
        Linux => "entry_linux",
    };
}

fn test_manifest_and_discovery(base: const u8[:]) {
    let data_root = str(base, "/data_root");
    let plugins_dir = str(data_root, "/plugins");
    let sources_dir = str(plugins_dir, "/sources");
    let valid_dir = str(sources_dir, "/soloist");
    let bad_dir = str(sources_dir, "/bad-id");
    assert(make_dir(data_root));
    assert(make_dir(plugins_dir));
    assert(make_dir(sources_dir));
    assert(make_dir(valid_dir));
    assert(make_dir(bad_dir));

    assert(write_file_atomic(str(valid_dir, "/plugin.exe"), "bin"));
    assert(write_file_atomic(str(valid_dir, "/plugin.bin"), "bin"));

    let valid_json = str(
        "{\"id\":\"soloist\",\"name\":\"Soloist\",\"version\":\"1.0.0\",\"abi\":\"kometa_source_v1\",",
        "\"entry_windows\":\"plugin.exe\",\"entry_linux\":\"plugin.bin\",\"entry_macos\":\"plugin.bin\",",
        "\"attribution_label\":\"Soloist Ref\",\"attribution_url\":\"https://example.com/soloist\",",
        "\"capabilities\":[\"play\",\"pause\",\"seek\",\"volume\",\"shuffle\",\"repeat\",\"queue\",\"toggle\",\"plugin_ui\"],",
        "\"policy\":{\"allow_dvr\":false,\"allow_record\":false,\"allow_restream\":false,\"allow_crossfade\":false,\"require_attribution\":true},",
        "\"settings_schema\":[",
        "{\"key\":\"bin_path\",\"label\":\"Binary\",\"type\":\"path\",\"required\":true,\"default\":\"soloist.exe\",\"placeholder\":\"path\"},",
        "{\"key\":\"api_key\",\"label\":\"API Key\",\"type\":\"secret\",\"required\":true,\"default\":\"super-secret-value\"},",
        "{\"key\":\"dev_name\",\"label\":\"Device\",\"type\":\"string\",\"required\":false,\"default\":\"Kometa\"},",
        "{\"key\":\"auto_pair\",\"label\":\"Auto Pair\",\"type\":\"bool\",\"required\":false,\"default\":true},",
        "{\"key\":\"poll_ms\",\"label\":\"Poll ms\",\"type\":\"int\",\"required\":false,\"default\":250},",
        "{\"key\":\"gain\",\"label\":\"Gain\",\"type\":\"float\",\"required\":false,\"default\":1.5},",
        "{\"key\":\"quality\",\"label\":\"Quality\",\"type\":\"select\",\"required\":false,\"default\":\"high\",\"options\":[\"low\",\"high\"]},",
        "{\"key\":\"cap_dev\",\"label\":\"Capture\",\"type\":\"capture_device\",\"required\":false},",
        "{\"key\":\"out_dev\",\"label\":\"Output\",\"type\":\"output_device\",\"required\":false}",
        "]}",
    );
    assert(write_file_atomic(str(valid_dir, "/manifest.json"), valid_json));

    var mf = kometa_ipc::PluginManifest { .. };
    assert(kometa_ipc::manifest_parse(valid_json, valid_dir, mf));
    assert(mf.status == kometa_ipc::SourcePluginStatus.Ready);
    assert(kometa_ipc::ipc_text(mf.id, mf.id_len) == "soloist");
    assert(kometa_ipc::ipc_text(mf.name, mf.name_len) == "Soloist");
    assert(kometa_ipc::ipc_text(mf.attribution_label, mf.attribution_label_len) == "Soloist Ref");
    assert(kometa_ipc::ipc_text(mf.attribution_url, mf.attribution_url_len) == "https://example.com/soloist");
    let expected_caps = kometa_ipc::PLUGIN_CAP_PLAY
        | kometa_ipc::PLUGIN_CAP_PAUSE
        | kometa_ipc::PLUGIN_CAP_SEEK
        | kometa_ipc::PLUGIN_CAP_VOLUME
        | kometa_ipc::PLUGIN_CAP_SHUFFLE
        | kometa_ipc::PLUGIN_CAP_REPEAT
        | kometa_ipc::PLUGIN_CAP_QUEUE
        | kometa_ipc::PLUGIN_CAP_TOGGLE
        | kometa_ipc::PLUGIN_CAP_UI;
    assert(mf.caps_mask == expected_caps);
    assert(!mf.policy.allow_dvr && !mf.policy.allow_record && !mf.policy.allow_restream);
    assert(!mf.policy.allow_crossfade && mf.policy.require_attribution);
    assert(mf.setting_count == 9);
    assert(mf.settings[0].kind == kometa_ipc::PluginSettingType.Path);
    assert(mf.settings[1].kind == kometa_ipc::PluginSettingType.Secret);
    assert(mf.settings[3].kind == kometa_ipc::PluginSettingType.Bool);
    assert(kometa_ipc::ipc_text(mf.settings[3].default_val, mf.settings[3].default_len) == "true");
    assert(mf.settings[6].kind == kometa_ipc::PluginSettingType.Select && mf.settings[6].option_count == 2);
    assert(mf.settings[7].kind == kometa_ipc::PluginSettingType.CaptureDevice);
    assert(mf.settings[8].kind == kometa_ipc::PluginSettingType.OutputDevice);
    assert(mf.entry_path_len > 0 && file_exists(kometa_ipc::ipc_text(mf.entry_path, mf.entry_path_len)));

    // Capabilities object form
    let obj_caps_json = str(
        "{\"id\":\"soloist\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v1\",",
        "\"entry_windows\":\"plugin.exe\",\"entry_linux\":\"plugin.bin\",\"entry_macos\":\"plugin.bin\",",
        "\"capabilities\":{\"play\":true,\"pause\":false,\"toggle\":true,\"plugin_ui\":true}}",
    );
    assert(kometa_ipc::manifest_parse(obj_caps_json[..], valid_dir, mf));
    assert(mf.caps_mask == (kometa_ipc::PLUGIN_CAP_PLAY | kometa_ipc::PLUGIN_CAP_TOGGLE | kometa_ipc::PLUGIN_CAP_UI));

    // Missing binary on host -> returns true with MissingBinary
    let miss_json = str(
        "{\"id\":\"soloist\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v1\",",
        "\"entry_windows\":\"missing.exe\",\"entry_linux\":\"missing.bin\",\"entry_macos\":\"missing.bin\"}",
    );
    assert(kometa_ipc::manifest_parse(miss_json[..], valid_dir, mf));
    assert(mf.status == kometa_ipc::SourcePluginStatus.MissingBinary);

    // Unsupported platform -> returns true with UnsupportedPlatform
    let unsup_key = match kometa_ipc::proc_platform() {
        Windows => "entry_linux",
        MacOS => "entry_linux",
        Linux => "entry_windows",
    };
    let unsup_json = str(
        "{\"id\":\"soloist\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v1\",\"",
        unsup_key,
        "\":\"other.bin\"}",
    );
    assert(kometa_ipc::manifest_parse(unsup_json[..], valid_dir, mf));
    assert(mf.status == kometa_ipc::SourcePluginStatus.UnsupportedPlatform);

    // Security rejections (traversal, directory entry, non-https URL, bad ID, bad ABI, bad setting type)
    let bad_entries: const u8[:][5] = [
        "../evil.exe",
        "sub/evil.exe",
        "sub\\\\evil.exe",
        "C:\\\\evil.exe",
        "dir_as_entry",
    ];
    assert(make_dir(str(valid_dir, "/dir_as_entry")));
    let ek = host_entry_key();
    for &be in bad_entries {
        let j = str("{\"id\":\"soloist\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v1\",\"", ek, "\":\"", be, "\"}");
        assert(!kometa_ipc::manifest_parse(j[..], valid_dir, mf));
        assert(mf.status == kometa_ipc::SourcePluginStatus.InvalidPath);
    }

    let bad_url = "{\"id\":\"soloist\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v1\",\"entry_windows\":\"plugin.exe\",\"attribution_url\":\"http://insecure.example\"}";
    assert(!kometa_ipc::manifest_parse(bad_url, valid_dir, mf));
    let bad_abi = "{\"id\":\"soloist\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v2\",\"entry_windows\":\"plugin.exe\"}";
    assert(!kometa_ipc::manifest_parse(bad_abi, valid_dir, mf));
    let bad_id = "{\"id\":\"Bad_ID\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v1\"}";
    assert(!kometa_ipc::manifest_parse(bad_id, valid_dir, mf));
    let bad_st = "{\"id\":\"soloist\",\"name\":\"Soloist\",\"abi\":\"kometa_source_v1\",\"settings_schema\":[{\"key\":\"x\",\"type\":\"bogus\"}]}";
    assert(!kometa_ipc::manifest_parse(bad_st, valid_dir, mf));

    // Directory name mismatch (`bad-id` dir with `id: "other"`) must be skipped by discovery
    assert(write_file_atomic(
        str(bad_dir, "/manifest.json"),
        "{\"id\":\"other\",\"name\":\"Other\",\"abi\":\"kometa_source_v1\"}",
    ));
    var found: kometa_ipc::PluginManifest[>..] = [];
    let cnt = kometa_ipc::discover_source_plugins_in_dir(sources_dir, found);
    assert(cnt == 1 && found.len == 1);
    assert(kometa_ipc::ipc_text(found[0].id, found[0].id_len) == "soloist");

    // Global discovery must upgrade an unbuilt CWD `MissingBinary` `"soloist"` with `<data_root>`'s `Ready` one
    var global_found: kometa_ipc::PluginManifest[>..] = [];
    let gcnt = kometa_ipc::discover_source_plugins(data_root, global_found);
    assert(gcnt >= 1 && gcnt == global_found.len);
    var saw_ready_soloist = false;
    for &gm in global_found {
        if kometa_ipc::ipc_text(gm.id, gm.id_len) == "soloist" {
            assert(gm.status == kometa_ipc::SourcePluginStatus.Ready);
            saw_ready_soloist = true;
        }
    }
    assert(saw_ready_soloist);

    // `sources_list_encode_json` must NOT leak secret default values
    var list_json = kometa_ipc::DaemonSourcesListJson { .. };
    assert(kometa_ipc::sources_list_encode_json(found[..], "soloist", list_json, 7));
    let list_txt = kometa_ipc::ipc_text(list_json.data, list_json.len);
    assert(find(list_txt, "\"active\":\"soloist\"") >= 0);
    assert(find(list_txt, "\"status\":\"ready\"") >= 0);
    assert(find(list_txt, "super-secret-value") < 0);
}

fn test_ui_node_schema_and_roundtrip() {
    let ui_raw = str(
        "{\"type\":\"plugin_ui\",\"id\":\"soloist\",\"revision\":42,\"root\":{",
        "\"kind\":\"window\",\"id\":\"win\",\"title\":\"Soloist Setup\",\"variant\":\"accent\",\"children\":[",
        "{\"type\":\"col\",\"children\":[",
        "{\"kind\":\"text\",\"label\":\"Status\",\"value\":\"Connected\",\"variant\":\"ok\"},",
        "{\"kind\":\"kv\",\"label\":\"Device\",\"value\":\"Living Room\",\"variant\":\"dim\"},",
        "{\"kind\":\"input\",\"id\":\"api_key\",\"label\":\"API Key\",\"value\":\"abc\",\"placeholder\":\"Enter key\",\"secret\":true},",
        "{\"kind\":\"toggle\",\"id\":\"auto\",\"label\":\"Auto Connect\",\"checked\":true,\"action\":\"toggle_auto\"},",
        "{\"kind\":\"select\",\"id\":\"dev\",\"label\":\"Output\",\"selected\":\"DAC\",\"options\":[\"Speakers\",\"DAC\",\"Headphones\"]},",
        "{\"kind\":\"slider\",\"id\":\"vol\",\"label\":\"Volume\",\"value\":75,\"min\":0,\"max\":100,\"step\":5},",
        "{\"kind\":\"progress\",\"id\":\"prog\",\"label\":\"Track\",\"value\":0.5,\"min\":0.0,\"max\":1.0},",
        "{\"kind\":\"row\",\"children\":[",
        "{\"kind\":\"button\",\"id\":\"pair\",\"label\":\"Pair\",\"action\":\"click\",\"variant\":\"warn\",\"disabled\":false},",
        "{\"kind\":\"button\",\"id\":\"stop\",\"label\":\"Reset\",\"action\":\"reset\",\"variant\":\"danger\",\"disabled\":true}",
        "]},",
        "{\"kind\":\"divider\"},",
        "{\"kind\":\"cover\",\"id\":\"art\",\"value\":\"https://example.com/art.png\"},",
        "{\"kind\":\"menu\",\"id\":\"m\",\"options\":[\"One\",\"Two\"],\"selected\":1}",
        "]}",
        "]}}",
    );

    var ui_msg = kometa_ipc::PluginUiTreeJson { .. };
    var tree = kometa_ipc::UiTree { .. };
    assert(kometa_ipc::plugin_ui_to_msg(ui_raw[..], ui_msg, tree));
    assert(kometa_ipc::ipc_text(ui_msg.id, ui_msg.id_len) == "soloist");
    assert(ui_msg.revision == 42);
    assert(tree.root_idx == 0 && tree.node_count == 15);
    assert(tree.nodes[0].kind == kometa_ipc::UiNodeKind.Window);
    assert(tree.nodes[0].variant == kometa_ipc::UiVariant.Accent);
    assert(tree.node_label(0) == "Soloist Setup");

    // Verify `type` alias on child 1 (`col`), `secret` input, `toggle`, `select` string selection, numeric `slider`/`progress`, and `row` children
    let col_idx = tree.nodes[0].first_child as i64;
    assert(col_idx == 1 && tree.nodes[col_idx].kind == kometa_ipc::UiNodeKind.Col);
    assert(tree.nodes[4].secret && tree.node_placeholder(4) == "Enter key");
    assert(tree.nodes[5].kind == kometa_ipc::UiNodeKind.Toggle && tree.nodes[5].checked);
    assert(tree.node_action(5) == "toggle_auto");
    assert(tree.nodes[6].kind == kometa_ipc::UiNodeKind.Select && tree.nodes[6].selected == 1);
    assert(tree.node_option(6, 1) == "DAC");
    assert(tree.nodes[7].kind == kometa_ipc::UiNodeKind.Slider && tree.nodes[7].has_num_value);
    assert(tree.nodes[7].num_value == 75.0 && tree.nodes[7].min_val == 0.0 && tree.nodes[7].max_val == 100.0 && tree.nodes[7].step_val == 5.0);
    assert(tree.nodes[8].kind == kometa_ipc::UiNodeKind.Progress && tree.nodes[8].has_num_value && tree.nodes[8].num_value == 0.5);
    let row_first = tree.nodes[9].first_child as i64;
    let row_second = tree.nodes[row_first].next_sibling as i64;
    assert(tree.nodes[row_first].kind == kometa_ipc::UiNodeKind.Button && tree.nodes[row_first].variant == kometa_ipc::UiVariant.Warn);
    assert(tree.nodes[row_second].disabled && tree.nodes[row_second].variant == kometa_ipc::UiVariant.Danger);
    assert(tree.nodes[10].kind == kometa_ipc::UiNodeKind.Divider);
    assert(tree.nodes[11].kind == kometa_ipc::UiNodeKind.Cover);
    assert(tree.nodes[12].kind == kometa_ipc::UiNodeKind.Menu && tree.nodes[12].selected == 1);

    // Re-parse canonical serialized JSON
    var tree2 = kometa_ipc::UiTree { .. };
    var id2:  u8[>..] = [];
    var rev2: u64     = 0;
    assert(kometa_ipc::plugin_ui_from_json(kometa_ipc::ipc_text(ui_msg.data, ui_msg.len), id2, rev2, tree2));
    assert(id2[..] == "soloist" && rev2 == 42 && tree2.node_count == tree.node_count);
    assert(tree2.nodes[6].selected == 1 && tree2.nodes[7].num_value == 75.0);

    // Tolerate `#202`-style `plugin_ui` without `id`/`revision`
    let min_ui = "{\"type\":\"plugin_ui\",\"root\":{\"type\":\"text\",\"title\":\"Minimal\"}}";
    assert(kometa_ipc::plugin_ui_from_json(min_ui, id2, rev2, tree2));
    assert(id2.len == 0 && rev2 == 0 && tree2.node_label(0) == "Minimal");

    // Reject unknown node kind and verify rollback
    assert(!kometa_ipc::ui_tree_from_json("{\"kind\":\"bogus\"}", tree2));
    assert(tree2.node_count == 0 && tree2.root_idx == -1);
}

fn test_ws_plugin_codecs_and_schema_lock() {
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"plugin_hello\"}") == kometa_ipc::PluginWsMsgKind.PluginHello);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"plugin_state\"}") == kometa_ipc::PluginWsMsgKind.PluginState);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"plugin_queue\"}") == kometa_ipc::PluginWsMsgKind.PluginQueue);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"plugin_error\"}") == kometa_ipc::PluginWsMsgKind.PluginError);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"plugin_ui\"}") == kometa_ipc::PluginWsMsgKind.PluginUi);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"host_config\"}") == kometa_ipc::PluginWsMsgKind.HostConfig);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"host_command\"}") == kometa_ipc::PluginWsMsgKind.HostCommand);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"host_ui_action\"}") == kometa_ipc::PluginWsMsgKind.HostUiAction);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"host_shutdown\"}") == kometa_ipc::PluginWsMsgKind.HostShutdown);
    assert(kometa_ipc::plugin_ws_msg_type("{\"type\":\"other\"}") == kometa_ipc::PluginWsMsgKind.Unknown);

    // plugin_hello roundtrip & fail-closed default policy
    var hello = kometa_ipc::PluginHelloMsg {
        target_pid:      4321,
        allow_dvr:       false,
        allow_record:    false,
        allow_restream:  false,
        allow_crossfade: false,
        require_attrib:  true,
        ..
    };
    kometa_ipc::ipc_set_text8(hello.id, hello.id_len, "soloist");
    kometa_ipc::ipc_set_text8(hello.audio_route_hint, hello.route_hint_len, "process_loopback");
    kometa_ipc::ipc_set_text8(hello.capture_device_id, hello.capture_dev_len, "dev-1");
    kometa_ipc::ipc_set_text8(hello.audio_badge, hello.audio_badge_len, "FLAC 48k");
    var js: u8[>..] = [];
    assert(kometa_ipc::plugin_hello_to_json(hello, js));
    var hello2 = kometa_ipc::PluginHelloMsg { .. };
    assert(kometa_ipc::plugin_hello_from_json(js[..], hello2));
    assert(hello2.target_pid == 4321 && hello2.has_policy && hello2.require_attrib && !hello2.allow_dvr);
    assert(kometa_ipc::ipc_text(hello2.audio_badge, hello2.audio_badge_len) == "FLAC 48k");
    assert(!kometa_ipc::plugin_hello_from_json("{\"type\":\"plugin_hello\",\"id\":\"\"}", hello2));

    // plugin_state: bitmask 1..512 (1023), string array, idle/stopped/buffering, HTTPS check
    var st = kometa_ipc::PluginStateMsg {
        connected:         true,
        logged_in:         true,
        is_active:         true,
        status:            kometa_ipc::PLUGIN_STATUS_PLAYING,
        duration_ms:       240000,
        position_ms:       12345,
        timestamp_ms:      999999,
        speed:             1.0,
        volume:            80,
        shuffle:           true,
        repeat:            kometa_ipc::PLUGIN_REPEAT_CONTEXT,
        available_actions: 1023,
        ..
    };
    kometa_ipc::ipc_set_text8(st.id, st.id_len, "soloist");
    kometa_ipc::ipc_set_text8(st.title, st.title_len, "Night Song");
    kometa_ipc::ipc_set_text8(st.external_url, st.external_url_len, "https://example.com/track/1");
    kometa_ipc::ipc_set_text8(st.cover_url, st.cover_url_len, "https://example.com/cover.jpg");
    assert(kometa_ipc::plugin_state_to_json(st, js));
    var st2 = kometa_ipc::PluginStateMsg { .. };
    assert(kometa_ipc::plugin_state_from_json(js[..], st2));
    assert(st2.status == kometa_ipc::PLUGIN_STATUS_PLAYING && st2.repeat == kometa_ipc::PLUGIN_REPEAT_CONTEXT);
    assert(st2.available_actions == 1023 && st2.volume == 80 && st2.shuffle);
    assert(kometa_ipc::ipc_text(st2.cover_url, st2.cover_url_len) == "https://example.com/cover.jpg");

    let arr_state = str(
        "{\"type\":\"plugin_state\",\"status\":\"idle\",\"repeat\":\"track\",",
        "\"available_actions\":[\"play\",\"pause\",\"next\",\"prev\",\"seek\",\"volume\",\"shuffle\",\"repeat\",\"queue\",\"toggle\"],",
        "\"cover_url\":\"http://insecure.example/c.jpg\"}",
    );
    assert(kometa_ipc::plugin_state_from_json(arr_state[..], st2));
    assert(st2.status == kometa_ipc::PLUGIN_STATUS_STOPPED && st2.repeat == kometa_ipc::PLUGIN_REPEAT_TRACK);
    assert(st2.available_actions == 1023);
    assert(st2.cover_url_len == 0);

    let mask_alias_state = "{\"type\":\"plugin_state\",\"status\":3,\"repeat\":0,\"actions_mask\":513}";
    assert(kometa_ipc::plugin_state_from_json(mask_alias_state, st2));
    assert(st2.status == kometa_ipc::PLUGIN_STATUS_BUFFERING && st2.available_actions == 513);
    assert(!kometa_ipc::plugin_state_from_json("{\"type\":\"plugin_state\",\"status\":\"invalid\"}", st2));

    // plugin_queue cap (10 prev, 50 upcoming)
    var pq = kometa_ipc::PluginQueueMsg { prev_count: 2, upcoming_count: 2, .. };
    kometa_ipc::ipc_set_text8(pq.id, pq.id_len, "soloist");
    kometa_ipc::ipc_set_text8(pq.previous[0].title, pq.previous[0].title_len, "Prev 1");
    pq.upcoming[1].source = kometa_ipc::PLUGIN_QUEUE_SRC_QUEUE;
    kometa_ipc::ipc_set_text8(pq.upcoming[1].title, pq.upcoming[1].title_len, "Up 2");
    assert(kometa_ipc::plugin_queue_to_json(pq, js));
    var pq2 = kometa_ipc::PluginQueueMsg { .. };
    assert(kometa_ipc::plugin_queue_from_json(js[..], pq2));
    assert(pq2.prev_count == 2 && pq2.upcoming_count == 2);
    assert(pq2.upcoming[1].source == kometa_ipc::PLUGIN_QUEUE_SRC_QUEUE);

    // plugin_queue excess entries clamp cleanly to 10 previous + 50 upcoming
    var big_pq_js: u8[>..] = [];
    big_pq_js.append("{\"type\":\"plugin_queue\",\"previous\":[");
    for i in 12 {
        if i > 0 { big_pq_js.push(','); }
        big_pq_js.append("{\"title\":\"P\"}");
    }
    big_pq_js.append("],\"upcoming\":[");
    for i in 55 {
        if i > 0 { big_pq_js.push(','); }
        big_pq_js.append("{\"title\":\"U\"}");
    }
    big_pq_js.append("]}");
    assert(kometa_ipc::plugin_queue_from_json(big_pq_js[..], pq2));
    assert(pq2.prev_count == 10 && pq2.upcoming_count == 50);

    // plugin_error HTTPS validation
    var pe = kometa_ipc::PluginErrorMsg { .. };
    kometa_ipc::ipc_set_text8(pe.id, pe.id_len, "soloist");
    kometa_ipc::ipc_set_text8(pe.code, pe.code_len, "expired_build");
    kometa_ipc::ipc_set_text8(pe.message, pe.message_len, "Upgrade required");
    kometa_ipc::ipc_set_text8(pe.action_url, pe.action_url_len, "https://example.com/update");
    assert(kometa_ipc::plugin_error_to_json(pe, js));
    var pe2 = kometa_ipc::PluginErrorMsg { .. };
    assert(kometa_ipc::plugin_error_from_json(js[..], pe2));
    assert(kometa_ipc::ipc_text(pe2.code, pe2.code_len) == "expired_build");
    assert(!kometa_ipc::plugin_error_from_json(
        "{\"type\":\"plugin_error\",\"code\":\"x\",\"action_url\":\"http://bad\"}",
        pe2,
    ));

    // host_config roundtrip
    var hc = kometa_ipc::HostConfigMsg { setting_count: 4, .. };
    kometa_ipc::ipc_set_text8(hc.id, hc.id_len, "soloist");
    kometa_ipc::ipc_set_text16(hc.data_dir, hc.data_dir_len, "C:/data/soloist");
    kometa_ipc::ipc_set_text8(hc.output_device_id, hc.output_device_id_len, "dev-out-1");
    kometa_ipc::ipc_set_text8(hc.settings[0].key, hc.settings[0].key_len, "api_key");
    hc.settings[0].kind = kometa_ipc::HostSettingValKind.Str;
    kometa_ipc::ipc_set_text16(hc.settings[0].str_val, hc.settings[0].str_len, "secret");
    kometa_ipc::ipc_set_text8(hc.settings[1].key, hc.settings[1].key_len, "flag");
    hc.settings[1].kind = kometa_ipc::HostSettingValKind.Bool;
    hc.settings[1].bool_val = true;
    kometa_ipc::ipc_set_text8(hc.settings[2].key, hc.settings[2].key_len, "num");
    hc.settings[2].kind = kometa_ipc::HostSettingValKind.Int;
    hc.settings[2].int_val = 42;
    kometa_ipc::ipc_set_text8(hc.settings[3].key, hc.settings[3].key_len, "gain");
    hc.settings[3].kind = kometa_ipc::HostSettingValKind.Num;
    hc.settings[3].num_val = 1.25;
    assert(kometa_ipc::host_config_to_json(hc, js));
    var hc2 = kometa_ipc::HostConfigMsg { .. };
    assert(kometa_ipc::host_config_from_json(js[..], hc2));
    assert(hc2.setting_count == 4 && hc2.settings[1].bool_val && hc2.settings[2].int_val == 42);
    assert(hc2.settings[3].num_val == 1.25);
    assert(kometa_ipc::host_config_from_json(
        "{\"type\":\"host_config\",\"id\":\"soloist\",\"settings\":{\"huge\":1e30}}",
        hc2,
    ));
    assert(hc2.setting_count == 1 && hc2.settings[0].kind == kometa_ipc::HostSettingValKind.Num);

    // host_command: must emit both mode/repeat_mode AND index/queue_idx (#204)
    var hcmd = kometa_ipc::HostCommandMsg {
        command:     kometa_ipc::HostCommandKind.PlayQueueIdx,
        position_ms: 5000,
        volume:      65,
        enabled:     true,
        mode:        kometa_ipc::PLUGIN_REPEAT_TRACK,
        index:       3,
        ..
    };
    kometa_ipc::ipc_set_text16(hcmd.uri, hcmd.uri_len, "track:3");
    assert(kometa_ipc::host_command_to_json(hcmd, js));
    assert(find(js[..], "\"mode\":\"track\"") >= 0);
    assert(find(js[..], "\"repeat_mode\":\"track\"") >= 0);
    assert(find(js[..], "\"index\":3") >= 0);
    assert(find(js[..], "\"queue_idx\":3") >= 0);
    var hcmd2 = kometa_ipc::HostCommandMsg { .. };
    assert(kometa_ipc::host_command_from_json(js[..], hcmd2));
    assert(hcmd2.command == kometa_ipc::HostCommandKind.PlayQueueIdx && hcmd2.mode == 2 && hcmd2.index == 3);
    assert(kometa_ipc::host_command_from_json(
        "{\"type\":\"host_command\",\"cmd\":\"set_repeat\",\"repeat_mode\":\"context\",\"queue_idx\":9}",
        hcmd2,
    ));
    assert(hcmd2.command == kometa_ipc::HostCommandKind.SetRepeat && hcmd2.mode == 1 && hcmd2.index == 9);

    // host_ui_action & host_shutdown
    var uia = kometa_ipc::HostUiActionMsg { .. };
    kometa_ipc::ipc_set_text8(uia.id, uia.id_len, "pair");
    kometa_ipc::ipc_set_text8(uia.action, uia.action_len, "click");
    kometa_ipc::ipc_set_text16(uia.value, uia.value_len, "123456");
    assert(kometa_ipc::host_ui_action_to_json(uia, js));
    var uia2 = kometa_ipc::HostUiActionMsg { .. };
    assert(kometa_ipc::host_ui_action_from_json(js[..], uia2));
    assert(kometa_ipc::ipc_text(uia2.value, uia2.value_len) == "123456");

    assert(kometa_ipc::host_shutdown_to_json("daemon_exit", js));
    var reason: u8[>..] = [];
    assert(kometa_ipc::host_shutdown_from_json(js[..], reason));
    assert(reason[..] == "daemon_exit");
}

fn fill_ascii(buf: u8[:], len8: u8&, ch: u8) {
    for i in buf.len { buf[i] = ch; }
    len8 = min(buf.len, 255) as! u8;
}

fn test_snapshot_max_len_under_60000_and_new_cmds() {
    let new_cmds: kometa_ipc::DaemonCmdKind[7] = [
        kometa_ipc::DaemonCmdKind.SourceActivate,
        kometa_ipc::DaemonCmdKind.SourceDeactivate,
        kometa_ipc::DaemonCmdKind.SourceRestart,
        kometa_ipc::DaemonCmdKind.SetOutputDevice,
        kometa_ipc::DaemonCmdKind.RefreshAudioDevices,
        kometa_ipc::DaemonCmdKind.PlaylistNewPreserve,
        kometa_ipc::DaemonCmdKind.SourceUiAction,
    ];
    for &ck in new_cmds {
        var c = kometa_ipc::DaemonCmd { kind: ck, arg_i64: 11, arg_bool: true, .. };
        kometa_ipc::ipc_set_text16(c.text, c.text_len, "soloist:click");
        var js: u8[>..] = [];
        assert(kometa_ipc::cmd_to_json(c, js));
        var c2 = kometa_ipc::DaemonCmd { .. };
        assert(kometa_ipc::cmd_from_json(js[..], c2));
        assert(c2.kind == ck && c2.arg_i64 == 11 && c2.arg_bool);
    }

    var snap = kometa_ipc::DaemonStateSnapshot {
        state_ver:           999999,
        playing:             true,
        paused:              false,
        crossfading:         true,
        crossfade_alpha:     0.5,
        active_deck:         1,
        position_ms:         1234567,
        duration_ms:         7654321,
        seekable:            true,
        is_live:             true,
        volume:              0.9,
        playback_rate:       1.25,
        pitch_preserve:      true,
        repeat_mode:         2,
        shuffle:             true,
        crossfade_ms:        5000,
        crossfade_curve:     2,
        silence_trim:        true,
        silence_trim_db:     -48.5,
        lufs_norm:           true,
        limiter_enabled:     true,
        vis_tap_pre_eq:      true,
        gen_active:          true,
        gen_kind:            1,
        gen_freq_hz:         1000.0,
        gen_gain_db:         -6.0,
        sample_rate:         192000,
        channels:            2,
        eq_mode:             3,
        eq_bypass:           false,
        eq_preamp_db:        -3.5,
        eq_auto_preamp:      true,
        eq_peak_gain_db:     6.5,
        eq_band_count:       32,
        queue_count:         1000,
        queue_idx:           42,
        queue_window_start:  32,
        queue_window_len:    16,
        reconnecting:        true,
        recording:           true,
        rec_ms:              54321,
        dvr_secs:            3600,
        clip_count:          12,
        cued_active:         true,
        queue_rev:           88,
        playlist_rev:        44,
        bitrate_kbps:        1411,
        bit_depth:           24,
        ext_active:          true,
        ext_route_mode:      kometa_ipc::EXT_ROUTE_PROCESS_LOOPBACK,
        ext_connected:       true,
        ext_logged_in:       true,
        ext_is_active:       true,
        ext_shuffle:         true,
        ext_repeat:          2,
        ext_volume:          95,
        ext_pos_ms:          222222,
        ext_sync_mono_ms:    333333,
        ext_speed:           1.0,
        ext_dur_ms:          444444,
        ext_actions_mask:    1023,
        policy_no_dvr:       true,
        policy_no_record:    true,
        policy_no_restream:  true,
        policy_no_crossfade: true,
        out_dev_fallback:    true,
        meta_track_num:      7,
        meta_lufs_db:        -13.8,
        ..
    };
    fill_ascii(snap.format_name[..], snap.format_len, 'F');
    fill_ascii(snap.title[..], snap.title_len, 'T');
    for i in snap.uri.len { snap.uri[i] = 'U'; }
    snap.uri_len = 256;
    fill_ascii(snap.icy_title[..], snap.icy_title_len, 'I');
    fill_ascii(snap.eq_preset[..], snap.eq_preset_len, 'P');
    for i in 32 {
        snap.eq_bands[i] = kometa_ipc::EqBandDto {
            enabled: true, channel: 0, kind: 5, freq_hz: 1000.0 + i, q: 1.41, gain_db: 3.25,
        };
    }
    for i in 16 {
        fill_ascii(snap.queue_items[i].title[..], snap.queue_items[i].title_len, 'Q');
        fill_ascii(snap.queue_items[i].uri[..], snap.queue_items[i].uri_len, 'R');
        snap.queue_items[i].duration_ms = 240000;
        snap.queue_items[i].is_stream = true;
    }
    fill_ascii(snap.last_error[..], snap.last_error_len, 'E');
    fill_ascii(snap.cued_title[..], snap.cued_title_len, 'C');
    fill_ascii(snap.active_playlist[..], snap.active_playlist_len, 'L');
    fill_ascii(snap.ext_id[..], snap.ext_id_len, 's');
    fill_ascii(snap.ext_name[..], snap.ext_name_len, 'S');
    fill_ascii(snap.ext_artist[..], snap.ext_artist_len, 'A');
    fill_ascii(snap.ext_album[..], snap.ext_album_len, 'B');
    fill_ascii(snap.ext_attrib_label[..], snap.ext_attrib_label_len, 'X');
    fill_ascii(snap.ext_attrib_url[..], snap.ext_attrib_url_len, 'h');
    fill_ascii(snap.ext_url[..], snap.ext_url_len, 'u');
    fill_ascii(snap.ext_cover_url[..], snap.ext_cover_url_len, 'c');
    fill_ascii(snap.ext_audio_badge[..], snap.ext_audio_badge_len, 'b');
    fill_ascii(snap.ext_device_name[..], snap.ext_device_name_len, 'd');
    fill_ascii(snap.ext_notice[..], snap.ext_notice_len, 'n');
    fill_ascii(snap.out_dev_id[..], snap.out_dev_id_len, 'o');
    fill_ascii(snap.meta_genre[..], snap.meta_genre_len, 'g');
    fill_ascii(snap.meta_codec[..], snap.meta_codec_len, 'm');

    var snap_js: u8[>..] = [];
    assert(kometa_ipc::snapshot_to_json(snap, snap_js));
    assert(snap_js.len > 0 && snap_js.len < 60000);

    var snap2 = kometa_ipc::DaemonStateSnapshot { .. };
    assert(kometa_ipc::snapshot_from_json(snap_js[..], snap2));
    assert(snap2.ext_active && snap2.ext_route_mode == kometa_ipc::EXT_ROUTE_PROCESS_LOOPBACK);
    assert(snap2.ext_actions_mask == 1023 && snap2.policy_no_dvr && snap2.policy_no_crossfade);
    assert(snap2.out_dev_id_len == 128 && snap2.out_dev_fallback);
    assert(snap2.meta_track_num == 7 && snap2.meta_genre_len == 32 && snap2.meta_codec_len == 24);
}

fn main() {
    if kometa_ipc::proc_arg_count() >= 3 {
        var a1: u8[>..] = [];
        kometa_ipc::proc_arg(1, a1);
        if a1[..] == "--child-worker" {
            var a2: u8[>..] = [];
            kometa_ipc::proc_arg(2, a2);
            run_child_worker(a2[..]);
            return;
        }
    }

    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    let base = str(".lit/cache/ipc_src_test_", kometa_ipc::proc_pid());
    cleanup_dir_tree(base);
    assert(make_dir(base));
    defer cleanup_dir_tree(base);

    test_exe_dir_csprng_and_private_write(base);
    test_supervised_process_and_env_merge(base);
    test_manifest_and_discovery(base);
    test_ui_node_schema_and_roundtrip();
    test_ws_plugin_codecs_and_schema_lock();
    test_snapshot_max_len_under_60000_and_new_cmds();
    print("ipc source plugin ok\n");
}

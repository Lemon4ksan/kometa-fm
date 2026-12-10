// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: PASS: soloist_protocol

import std;
import os;
import json;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import kometa_soloist from "..";

namespace ks = kometa_soloist;

fn test_url_and_redaction() {
    var host: u8[>..] = [];
    var port: u16     = 0;
    var path: u8[>..] = [];
    assert(ks::parse_ws_url("ws://127.0.0.1:48123/ws/plugin", host, port, path));
    assert(host[..] == "127.0.0.1" && port == 48123 && path[..] == "/ws/plugin");
    assert(ks::parse_ws_url("ws://[::1]:9090/ws/plugin", host, port, path));
    assert(host[..] == "::1" && port == 9090);
    assert(ks::parse_ws_url("ws://localhost:7777", host, port, path));
    assert(host[..] == "localhost" && port == 7777 && path[..] == "/ws/plugin");
    assert(!ks::parse_ws_url("ws://192.168.1.2:9090/ws/plugin", host, port, path));
    assert(!ks::parse_ws_url("wss://127.0.0.1:9090/ws/plugin", host, port, path));

    var hub: u8[>..] = [];
    assert(ks::build_hub_ws_url(48123, hub) && hub[..] == "ws://127.0.0.1:48123/ws/plugin");

    assert(ks::is_safe_https_url("https://i.scdn.co/image/ab67616d"));
    assert(!ks::is_safe_https_url("http://i.scdn.co/image/ab67616d"));
    assert(!ks::is_safe_https_url("javascript:alert(1)"));
    assert(!ks::is_safe_https_url("https://example.com/a\"b"));

    var red: u8[>..] = [];
    ks::redact_soloist_secrets("cmd --api-key=tok123 -k key456 val=super_secret_99", red, "super_secret_99");
    assert(find(red[..], "super_secret_99") < 0 && find(red[..], "tok123") < 0 && find(red[..], "key456") < 0);

    var perr: u8[>..] = [];
    assert(!ks::validate_soloist_path_syntax("../soloist.exe", true, perr));
    assert(!ks::validate_soloist_path_syntax("\\\\server\\share\\soloist.exe", true, perr));
    assert(!ks::validate_soloist_path_syntax("C:\\tools\\evil.exe", true, perr));
    assert(ks::validate_soloist_path_syntax("C:\\tools\\soloist.exe", true, perr));
    assert(ks::validate_soloist_path_syntax("/usr/local/bin/soloist", false, perr));

    var badge: u8[>..] = [];
    assert(ks::extract_audio_badge_from_log("audio format: lossless FLAC 24-bit 44.1 kHz", badge));
    assert(find(badge[..], "FLAC") >= 0);

    var ec: u8[>..] = [];
    var em: u8[>..] = [];
    var eu: u8[>..] = [];
    ks::diagnose_exit_code(ks::SOLOIST_EXIT_EXPIRED_BUILD, ec, em, eu, false);
    assert(ec[..] == "expired_build" && eu[..] == ks::SOLOIST_EXPIRED_URL);
}

fn test_host_handlers(st: ks::SoloistPluginState&) {
    var batch = ks::SoloistCmdBatch { .. };
    let cfg_json = "{\"type\":\"host_config\",\"id\":\"soloist\",\"data_dir\":\"C:/tmp/kdata\",\"settings\":{\"soloist_path\":\"C:/tools/soloist.exe\",\"api_key\":\"secret_api_key_42\",\"device_name\":\"Studio Rig\",\"capture_device_id\":\"cable_1\"}}";
    assert(ks::apply_host_ws_message(st, cfg_json, batch));
    assert(st.configured && st.respawn_needed && st.hello_dirty);
    assert(st.env_data_dir[..] == "C:/tmp/kdata");
    assert(st.cfg.device_name[..] == "Studio Rig");

    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"play\"}", batch));
    assert(batch.count == 1 && ks::out_frame_slice(batch.frames[0]) == "{\"type\":\"command\",\"command\":\"play\"}");

    st.status = ks::SOLOIST_STATUS_PLAYING;
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"toggle\"}", batch));
    assert(batch.count == 1 && find(ks::out_frame_slice(batch.frames[0]), "\"pause\"") >= 0);

    st.status = ks::SOLOIST_STATUS_PAUSED;
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"toggle\"}", batch));
    assert(batch.count == 1 && find(ks::out_frame_slice(batch.frames[0]), "\"play\"") >= 0);

    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"next\"}", batch));
    assert(find(ks::out_frame_slice(batch.frames[0]), "\"skip_next\"") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"prev\"}", batch));
    assert(find(ks::out_frame_slice(batch.frames[0]), "\"skip_prev\"") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"seek\",\"position_ms\":42000}", batch));
    assert(find(ks::out_frame_slice(batch.frames[0]), "42000") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"set_volume\",\"volume\":65}", batch));
    assert(find(ks::out_frame_slice(batch.frames[0]), "65") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"set_shuffle\",\"enabled\":true}", batch));
    assert(find(ks::out_frame_slice(batch.frames[0]), "true") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"set_repeat\",\"mode\":\"context\"}", batch));
    assert(batch.count == 2 && find(ks::out_frame_slice(batch.frames[1]), "\"set_repeat_context\",\"enabled\":true") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"set_repeat\",\"mode\":\"off\"}", batch));
    assert(batch.count == 2 && find(ks::out_frame_slice(batch.frames[1]), "\"set_repeat_track\",\"enabled\":false") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"play\",\"uri\":\"spotify:track:abc\"}", batch));
    assert(batch.count == 1 && find(ks::out_frame_slice(batch.frames[0]), "spotify:track:abc") >= 0);
    assert(!ks::apply_host_ws_message(st, "{\"type\":\"host_config\",\"id\":\"other\",\"settings\":{}}", batch));

    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"activate\"}", batch));
    assert(find(ks::out_frame_slice(batch.frames[0]), "\"activate\"") >= 0);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"deactivate\"}", batch));
    assert(find(ks::out_frame_slice(batch.frames[0]), "\"deactivate\"") >= 0);

    st.respawn_needed = false;
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"restart\"}", batch));
    assert(st.respawn_needed);

    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_ui_action\",\"id\":\"soloist\",\"action\":\"pair\"}", batch));
    assert(st.pending_pair && st.pairing_required);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_ui_action\",\"id\":\"soloist\",\"action\":\"unpair\"}", batch));
    assert(!st.logged_in && st.pairing_required);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_ui_action\",\"id\":\"soloist\",\"action\":\"reconnect\"}", batch));
    assert(st.respawn_needed && !st.pairing_required);
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_shutdown\",\"reason\":\"daemon_stop\"}", batch));
    assert(st.shutdown_requested && st.shutdown_reason[..] == "daemon_stop");
    st.shutdown_requested = false;
}

fn test_soloist_events_and_encoders(st: ks::SoloistPluginState&) {
    st.connected_soloist = true;
    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"auth_state\",\"logged_in\":true,\"is_active\":true,\"device_name\":\"Living Room\"}"));
    assert(st.logged_in && st.is_active && st.device_name[..] == "Living Room");

    let pb = "{\"type\":\"playback_state\",\"status\":\"playing\",\"is_active\":true,\"volume\":77,\"position\":{\"position_ms\":12500,\"timestamp_ms\":1700000,\"speed\":1.0},\"options\":{\"shuffle\":true,\"repeat\":\"track\"},\"available_actions\":{\"play\":true,\"pause\":true,\"skip_next\":true},\"item\":{\"uri\":\"spotify:track:2JRo0gjbX4GrCqBYdRohoo\",\"decorations\":{\"identity\":{\"name\":\"Night Drive\"},\"visual_identity\":{\"cover\":[{\"url\":\"http://bad.local/c.jpg\",\"size\":\"xlarge\"},{\"url\":\"https://i.scdn.co/image/good123\",\"size\":\"large\"}]},\"parent\":{\"entity\":{\"decorations\":{\"identity\":{\"name\":\"Midnight EP\"}}}},\"creators\":[{\"entity\":{\"decorations\":{\"identity\":{\"name\":\"Synth Artist\"}}}}],\"playback\":{\"duration_ms\":215000}}}}";
    assert(ks::soloist_ws_apply_event(st, pb));
    assert(st.status == ks::SOLOIST_STATUS_PLAYING && st.volume == 77 && st.shuffle && st.repeat == ks::SOLOIST_REPEAT_TRACK);
    assert(st.title[..] == "Night Drive" && st.artist[..] == "Synth Artist" && st.album[..] == "Midnight EP");
    assert(st.cover_url[..] == "https://i.scdn.co/image/good123");
    assert(st.external_url[..] == "https://open.spotify.com/track/2JRo0gjbX4GrCqBYdRohoo");
    assert((st.available_actions & ks::SOLOIST_ACT_NEXT) != 0);

    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"track\",\"title\":\"Unsafe\",\"cover_url\":\"http://insecure.example/x.png\"}"));
    assert(st.title[..] == "Unsafe" && st.cover_url.len == 0);

    let q_ev = "{\"type\":\"queue_changed\",\"previous\":[{\"uri\":\"spotify:track:prev1\",\"title\":\"Prev Song\",\"source\":\"context\"}],\"upcoming\":[{\"uri\":\"spotify:track:up1\",\"title\":\"Next Up\",\"artist\":\"DJ Test\",\"duration_ms\":180000,\"source\":\"queue\"}]}";
    assert(ks::soloist_ws_apply_event(st, q_ev));
    assert(st.prev_count == 1 && st.upcoming_count == 1);

    var batch = ks::SoloistCmdBatch { .. };
    assert(ks::apply_host_ws_message(st, "{\"type\":\"host_command\",\"command\":\"play_queue_idx\",\"index\":0}", batch));
    assert(batch.count == 1 && find(ks::out_frame_slice(batch.frames[0]), "spotify:track:up1") >= 0);

    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"error\",\"code\":\"auth_err\",\"message\":\"bad key secret_api_key_42\",\"action_url\":\"http://evil.invalid\"}"));
    assert(find(st.error_message[..], "secret_api_key_42") < 0 && st.error_url.len == 0);

    var out: u8[>..] = [];
    assert(ks::encode_plugin_hello(st, out) && find(out[..], "\"policy_no_dvr\":true") >= 0);
    assert(ks::encode_plugin_state(st, out) && find(out[..], "secret_api_key_42") < 0);
    assert(ks::encode_plugin_queue(st, out) && find(out[..], "Next Up") >= 0);
    assert(ks::encode_plugin_error(st.error_code[..], st.error_message[..], st.error_url[..], st.cfg.api_key[..], out));
    assert(find(out[..], "secret_api_key_42") < 0);
    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"volume\",\"volume\":44}") && st.volume == 44);
    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"shuffle\",\"enabled\":false}") && !st.shuffle);
    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"repeat\",\"mode\":\"context\"}") && st.repeat == ks::SOLOIST_REPEAT_CONTEXT);
    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"position_sync\",\"position_ms\":33000,\"timestamp_ms\":1800000,\"speed\":1.25}"));
    assert(st.position_ms == 33000 && st.timestamp_ms == 1800000);
    assert(ks::soloist_ws_apply_event(st, "{\"type\":\"command_result\",\"command\":\"play\",\"ok\":false,\"message\":\"err secret_api_key_42\"}"));
    assert(find(st.error_message[..], "secret_api_key_42") < 0);

    assert(ks::encode_plugin_ui(st, out) && find(out[..], "\"kind\":\"window\"") >= 0);
    st.expired_build = true;
    assert(ks::encode_plugin_ui(st, out) && find(out[..], "Expired Build (Exit 10)") >= 0);
}

fn main() {
    test_url_and_redaction();
    var st = ks::SoloistPluginState { .. };
    test_host_handlers(st);
    test_soloist_events_and_encoders(st);
    print("PASS: soloist_protocol\n");
}

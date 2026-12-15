// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Main-thread coordination loop connecting `PlayerEngine` to `hub_worker` queues and persistence.
namespace kometa_daemon;

import std;
import os;
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
import kometa_ipc from "../ipc";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace net = wing_net;

fn daemon_publish_eq_sidecars(eng: const PlayerEngine&) {
    let ddir = kometa_ipc::ipc_text(eng.data_dir, eng.data_dir_len);
    if ddir.len > 0 {
        var plist = kometa_ipc::DaemonPresetList { .. };
        if storage_list_presets(ddir, plist) {
            let _ = qput(plist);
        }
    }
    var apo_buf: u8[4096] = [0; 4096];
    let n, ok = eng.eq.format_apo_config(apo_buf[..]);
    if ok {
        var msg = kometa_ipc::DaemonApoText { .. };
        kometa_ipc::ipc_set_text16(msg.data, msg.len, apo_buf[..n]);
        let _ = qput(msg);
    }
}

fn daemon_publish_queue_sidecar(eng: const PlayerEngine&) {
    var qtxt = kometa_ipc::DaemonQueueText { .. };
    eng.export_queue_text(qtxt);
    let _ = qput(qtxt);
}

fn daemon_publish_playlists_sidecar(eng: const PlayerEngine&) {
    var pllist = kometa_ipc::DaemonPlaylistList { .. };
    eng.export_playlists(pllist);
    let _ = qput(pllist);
}

fn daemon_publish_sources_sidecar(eng: const PlayerEngine&) {
    var slist = kometa_ipc::DaemonSourcesListJson { .. };
    eng.export_sources_list(slist);
    let _ = qput(slist);
}

fn daemon_publish_audio_devices_sidecar(eng: const PlayerEngine&) {
    var dlist = kometa_ipc::DaemonAudioDevicesJson { .. };
    eng.export_audio_devices(dlist);
    let _ = qput(dlist);
}

fn daemon_publish_sidecars(eng: const PlayerEngine&) {
    daemon_publish_eq_sidecars(eng);
    daemon_publish_queue_sidecar(eng);
    daemon_publish_playlists_sidecar(eng);
    daemon_publish_sources_sidecar(eng);
    daemon_publish_audio_devices_sidecar(eng);
}

fn daemon_drain_plugin_ipc(eng: PlayerEngine&) {
    loop {
        let hello, ok_h = qpoll<kometa_ipc::PluginHelloMsg>();
        if !ok_h { break; }
        engine_handle_plugin_hello(eng, hello);
    }
    loop {
        let st, ok_s = qpoll<kometa_ipc::PluginStateMsg>();
        if !ok_s { break; }
        engine_handle_plugin_state(eng, st);
    }
    loop {
        let pq, ok_q = qpoll<kometa_ipc::PluginQueueMsg>();
        if !ok_q { break; }
        engine_handle_plugin_queue(eng, pq);
    }
    loop {
        let pe, ok_e = qpoll<kometa_ipc::PluginErrorMsg>();
        if !ok_e { break; }
        engine_handle_plugin_error(eng, pe);
    }
    loop {
        let pd, ok_d = qpoll<kometa_ipc::PluginDisconnectMsg>();
        if !ok_d { break; }
        engine_handle_plugin_disconnect(eng, pd);
    }
    loop {
        let cfg_msg, ok_cfg = qpoll<kometa_ipc::DaemonSourceConfigSaveMsg>();
        if !ok_cfg { break; }
        let ack = engine_handle_source_config_save(eng, cfg_msg);
        if eng.sources_rev != eng.pub_sources_rev {
            daemon_publish_sources_sidecar(eng);
            eng.pub_sources_rev = eng.sources_rev;
        }
        let _ = qput(ack);
    }
}

fn daemon_publish_vis(eng: const PlayerEngine&) {
    var vis_tmp = kometa_ipc::DaemonVisPacket { .. };
    eng.export_vis(vis_tmp);
    let _ = qput(vis_tmp);
}

// Executes one main-thread coordinator tick: drains commands/APO uploads, steps audio DSP,
// and publishes snapshots & VIS1 frames to `hub_worker`. Returns `true` when Quit is requested.
fn daemon_step_once(
    eng:      PlayerEngine&,
    meta:     kometa_ipc::HubMetaMsg&,
    dt_ms:    i64,
    last_ver: u64&,
    snap_tmp: kometa_ipc::DaemonStateSnapshot&,
) -> bool {
    var quit_req = false;
    var sidecar_dirty = false;

    loop {
        let hm, ok_h = qpoll<kometa_ipc::HubMetaMsg>();
        if !ok_h { break; }
        meta = hm;
    }

    daemon_drain_plugin_ipc(eng);

    loop {
        let cmd, ok_c = qpoll<kometa_ipc::DaemonCmd>();
        if !ok_c { break; }
        if cmd.kind == kometa_ipc::DaemonCmdKind.Quit {
            quit_req = true;
            break;
        }
        let ok_a = eng.apply_cmd(cmd);
        if ok_a && (cmd.kind == kometa_ipc::DaemonCmdKind.EqSetBand
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqSetGraphicBand
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqSetPreamp
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqSetAutoPreamp
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqSetMode
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqResetFlat
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqLoadPreset
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqSavePreset
            || cmd.kind == kometa_ipc::DaemonCmdKind.EqDeletePreset)
        {
            sidecar_dirty = true;
        }
    }

    loop {
        let up, ok_u = qpoll<kometa_ipc::DaemonApoUpload>();
        if !ok_u { break; }
        if eng.apply_apo_text(kometa_ipc::ipc_text(up.data, up.len), up.reset) {
            sidecar_dirty = true;
        }
    }

    var changed = false;
    let _ = eng.step_tick(dt_ms, changed);

    if changed || eng.state_ver != last_ver {
        last_ver = eng.state_ver;
        eng.export_snapshot(snap_tmp);
        let _ = qput(snap_tmp);
    }
    if sidecar_dirty {
        daemon_publish_eq_sidecars(eng);
    }
    if eng.queue_rev != eng.pub_queue_rev {
        daemon_publish_queue_sidecar(eng);
        eng.pub_queue_rev = eng.queue_rev;
    }
    if eng.playlist_rev != eng.pub_playlist_rev {
        daemon_publish_playlists_sidecar(eng);
        eng.pub_playlist_rev = eng.playlist_rev;
    }
    if eng.sources_rev != eng.pub_sources_rev {
        daemon_publish_sources_sidecar(eng);
        eng.pub_sources_rev = eng.sources_rev;
    }
    if eng.audio_devs_rev != eng.pub_audio_devs_rev {
        daemon_publish_audio_devices_sidecar(eng);
        eng.pub_audio_devs_rev = eng.audio_devs_rev;
    }
    if meta.vis_subscribers > 0 {
        daemon_publish_vis(eng);
    }
    return quit_req;
}

var g_daemon_eng: PlayerEngine = PlayerEngine { .. };

fn daemon_run_with_engine(
    eng:      PlayerEngine&,
    data_dir: const u8[:],
    port:     u16,
    backend:  kometa_audio::AudioBackend,
) -> bool {
    let _ = net::install_shutdown_signals();
    if backend != kometa_audio::AudioBackend.Null {
        let _ = kometa_ipc::proc_boost_audio_priority();
    }
    var api_tok:  u8[..128] = [];
    var plug_tok: u8[..128] = [];
    guard kometa_ipc::random_token_hex(api_tok, 32) else { return false; }
    guard kometa_ipc::random_token_hex(plug_tok, 32) else { return false; }

    guard eng.init(data_dir, backend) else { return false; }
    kometa_ipc::ipc_set_text8(eng.plugin_token, eng.plugin_token_len, plug_tok[..]);

    var snap = kometa_ipc::DaemonStateSnapshot { .. };
    eng.export_snapshot(snap);
    let _ = qput(snap);
    daemon_publish_sidecars(eng);
    eng.pub_queue_rev = eng.queue_rev;
    eng.pub_playlist_rev = eng.playlist_rev;
    eng.pub_sources_rev = eng.sources_rev;
    eng.pub_audio_devs_rev = eng.audio_devs_rev;

    var hargs = HubArgs { port: port, .. };
    kometa_ipc::ipc_set_text8(hargs.api_token, hargs.api_token_len, api_tok[..]);
    kometa_ipc::ipc_set_text8(hargs.plugin_token, hargs.plugin_token_len, plug_tok[..]);
    let tid = thread_spawn(hub_worker, hargs);
    var meta = qget<kometa_ipc::HubMetaMsg>();
    guard meta.ready && meta.port > 0 else {
        let _ = thread_wait(tid);
        eng.shutdown();
        return false;
    }
    eng.hub_port = meta.port;
    let _ = storage_write_daemon_json(data_dir, kometa_ipc::proc_pid(), meta.port, api_tok[..]);

    var smtc_ctx = smtc::SmtcContext { .. };
    let _ = smtc_ctx.open("Kometa.FM");
    defer smtc_ctx.close();
    var smtc_trk = SmtcSyncTracker { .. };
    smtc_sync_push(smtc_ctx, smtc_trk, eng);

    var last_ver = eng.state_ver;
    var last_ns = clock_ns();
    loop {
        if net::shutdown_requested() { break; }
        let now_ns = clock_ns();
        let dt_ms = clamp((now_ns - last_ns) / 1_000_000, 4, 50);
        last_ns = now_ns;
        smtc_poll_into_engine(smtc_ctx, eng);
        if daemon_step_once(eng, meta, dt_ms, last_ver, snap) {
            break;
        }
        smtc_sync_push(smtc_ctx, smtc_trk, eng);
        sleep_ms(5);
    }

    let _ = qput(kometa_ipc::HubStopMsg { stop: true });
    let _ = thread_wait(tid);
    smtc_ctx.close();
    kometa_ipc::lockfile_remove(data_dir);
    eng.shutdown();
    return true;
}

// Runs the complete `kometa-d` background daemon (engine + hub + SMTC + lockfile lifecycle) until Quit or signal.
fn daemon_run(
    data_dir: const u8[:],
    port:     u16,
    backend:  kometa_audio::AudioBackend = kometa_audio::AudioBackend.Auto,
) -> bool {
    return daemon_run_with_engine(g_daemon_eng, data_dir, port, backend);
}

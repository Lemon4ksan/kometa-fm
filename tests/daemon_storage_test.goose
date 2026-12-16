// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: daemon storage tests ok
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
import kometa from "..";
import audio from "github.com/Lemon4ksan/goose-audio@v0.1.0";
import kometa_ipc from "../ipc";
import kometa_daemon from "../daemon";

fn test_defaults_and_roundtrip() {
    let dir = str(".lit/cache/daemon_storage_test_", kometa_ipc::proc_pid());
    assert(make_dir(".lit"));
    assert(make_dir(".lit/cache"));
    assert(kometa_daemon::storage_ensure_dirs(dir));

    var cfg = kometa_daemon::DaemonConfig { .. };
    var eq = kometa_dsp::EqualizerRack { .. };
    var q = kometa::PlaylistQueue { .. };
    assert(kometa_daemon::storage_load_all(dir, cfg, eq, q));
    assert(cfg.volume == 1.0 && cfg.pitch_preserve && q.len == 0);

    cfg.volume = 0.72;
    cfg.playback_rate = 1.25;
    cfg.pitch_preserve = false;
    cfg.crossfade_ms = 3200;
    cfg.crossfade_curve = 1;
    cfg.silence_trim = true;
    cfg.silence_trim_db = -48.0;
    cfg.lufs_norm = true;
    cfg.limiter_enabled = false;
    cfg.vis_tap_pre_eq = true;
    cfg.repeat_mode = 2;
    cfg.shuffle = true;
    cfg.eq_mode = 1;
    kometa_ipc::ipc_set_text8(cfg.active_preset, cfg.active_preset_len, "WarmBass");
    kometa_ipc::ipc_set_text8(cfg.active_playlist, cfg.active_playlist_len, "LateNight");
    cfg.current_idx = 1;
    cfg.current_pos_ms = 4567;
    cfg.auto_preamp = true;

    assert(eq.init(48000.0, kometa_dsp::EqMode.Parametric));
    eq.set_preamp(-2.5);
    assert(eq.add_band(kometa_dsp::EqBand {
        enabled: true,
        channel: kometa_dsp::EqChannel.All,
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 250.0,
        q:       1.4,
        gain_db: 3.5,
    }) == 0);

    q.reset();
    assert(q.add("C:\\music\\one.flac", "One", 12000));
    assert(q.add("http://stream.local/live.mp3", "Radio Live", 0));

    assert(kometa_daemon::storage_save_state(dir, cfg));
    assert(kometa_daemon::storage_save_eq(dir, eq));
    assert(kometa_daemon::storage_save_queue(dir, q));

    var cfg2 = kometa_daemon::DaemonConfig { .. };
    var eq2 = kometa_dsp::EqualizerRack { .. };
    var q2 = kometa::PlaylistQueue { .. };
    assert(kometa_daemon::storage_load_all(dir, cfg2, eq2, q2));
    assert(cfg2.volume > 0.71 && cfg2.volume < 0.73);
    assert(cfg2.playback_rate > 1.24 && cfg2.playback_rate < 1.26);
    assert(!cfg2.pitch_preserve && cfg2.crossfade_ms == 3200 && cfg2.crossfade_curve == 1);
    assert(cfg2.silence_trim && cfg2.lufs_norm && !cfg2.limiter_enabled && cfg2.vis_tap_pre_eq);
    assert(cfg2.repeat_mode == 2 && cfg2.shuffle && cfg2.eq_mode == 1 && cfg2.auto_preamp);
    assert(cfg2.current_idx == 1 && cfg2.current_pos_ms == 4567);
    assert(kometa_ipc::ipc_text(cfg2.active_preset, cfg2.active_preset_len) == "WarmBass");
    assert(kometa_ipc::ipc_text(cfg2.active_playlist, cfg2.active_playlist_len) == "LateNight");
    assert(eq2.band_count == 1 && eq2.preamp_db < -2.4 && eq2.preamp_db > -2.6);
    assert(eq2.bands[0].freq_hz > 249.0 && eq2.bands[0].gain_db > 3.4);
    assert(q2.len == 2);
}

fn test_presets_and_traversal_guard() {
    let dir = str(".lit/cache/daemon_storage_test_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir));

    var eq = kometa_dsp::EqualizerRack { .. };
    assert(eq.init(48000.0, kometa_dsp::EqMode.Parametric));
    eq.set_preamp(-4.0);
    assert(eq.add_band(kometa_dsp::EqBand {
        enabled: true,
        channel: kometa_dsp::EqChannel.All,
        kind:    kometa_dsp::BiquadKind.LowShelf,
        freq_hz: 90.0,
        q:       0.707,
        gain_db: 5.0,
    }) == 0);

    assert(kometa_daemon::storage_save_preset(dir, "Bass Heavy", eq));
    var eq_loaded = kometa_dsp::EqualizerRack { .. };
    assert(eq_loaded.init(48000.0, kometa_dsp::EqMode.Parametric));
    assert(kometa_daemon::storage_load_preset(dir, "Bass Heavy", eq_loaded));
    assert(eq_loaded.band_count == 1 && eq_loaded.bands[0].gain_db > 4.9);

    var list = kometa_ipc::DaemonPresetList { .. };
    assert(kometa_daemon::storage_list_presets(dir, list));
    var found = false;
    for i in list.count {
        if kometa_ipc::ipc_text(list.names[i][..], list.lens[i]) == "Bass Heavy" {
            found = true;
        }
    }
    assert(found);

    // Path traversal / invalid names must fail
    assert(!kometa_daemon::storage_is_valid_preset_name(""));
    assert(!kometa_daemon::storage_is_valid_preset_name("."));
    assert(!kometa_daemon::storage_is_valid_preset_name(".."));
    assert(!kometa_daemon::storage_is_valid_preset_name("../evil"));
    assert(!kometa_daemon::storage_is_valid_preset_name("sub/bad"));
    assert(!kometa_daemon::storage_is_valid_preset_name("sub\\bad"));
    assert(!kometa_daemon::storage_save_preset(dir, "../evil", eq));
    assert(!kometa_daemon::storage_load_preset(dir, "../evil", eq));
    assert(!kometa_daemon::storage_delete_preset(dir, "../evil"));
    assert(kometa_daemon::storage_delete_preset(dir, "Bass Heavy"));
    assert(!kometa_daemon::storage_delete_preset(dir, "Bass Heavy"));
    assert(kometa_daemon::storage_list_presets(dir, list) && list.count == 0);
}

fn test_playlists_crud_and_traversal_guard() {
    let dir = str(".lit/cache/daemon_pl_storage_", kometa_ipc::proc_pid());
    assert(kometa_daemon::storage_ensure_dirs(dir));

    var q = kometa::PlaylistQueue { .. };
    assert(q.add("C:\\music\\one.flac", "Track One", 15000));
    assert(q.add("https://stream.local/live.aac", "Live", 0));

    assert(kometa_daemon::storage_save_playlist(dir, "Roadtrip", q));
    assert(kometa_daemon::storage_create_playlist(dir, "Ambient"));
    // Creating an already-existing playlist fails closed rather than clobbering
    assert(!kometa_daemon::storage_create_playlist(dir, "Ambient"));

    var plist = kometa_ipc::DaemonPlaylistList { .. };
    assert(kometa_daemon::storage_list_playlists(dir, plist));
    assert(plist.count == 2);
    assert(kometa_ipc::ipc_text(plist.names[0][..], plist.lens[0]) == "Ambient");
    assert(kometa_ipc::ipc_text(plist.names[1][..], plist.lens[1]) == "Roadtrip");

    var q_loaded = kometa::PlaylistQueue { .. };
    assert(kometa_daemon::storage_load_playlist(dir, "Roadtrip", q_loaded));
    assert(q_loaded.len == 2);
    assert(q_loaded.items[0].uri[..] == "C:/music/one.flac" || q_loaded.items[0].uri[..] == "C:\\music\\one.flac");
    assert(q_loaded.items[0].title[..] == "Track One" && q_loaded.items[0].duration_ms == 15000);
    assert(q_loaded.items[1].is_stream);

    // Loading empty created playlist clears queue cleanly
    assert(kometa_daemon::storage_load_playlist(dir, "Ambient", q_loaded));
    assert(q_loaded.len == 0 && q_loaded.cursor == -1);

    // Path traversal / invalid names must fail on all playlist operations
    assert(!kometa_daemon::storage_save_playlist(dir, "../evil", q));
    assert(!kometa_daemon::storage_create_playlist(dir, "sub/bad"));
    assert(!kometa_daemon::storage_load_playlist(dir, "sub\\bad", q));
    assert(!kometa_daemon::storage_delete_playlist(dir, ".."));
    assert(!kometa_daemon::storage_load_playlist(dir, "Missing", q));

    // Delete works and returns false on second delete
    assert(kometa_daemon::storage_delete_playlist(dir, "Ambient"));
    assert(!kometa_daemon::storage_delete_playlist(dir, "Ambient"));
    assert(kometa_daemon::storage_list_playlists(dir, plist) && plist.count == 1);
    assert(kometa_ipc::ipc_text(plist.names[0][..], plist.lens[0]) == "Roadtrip");
}

fn main() {
    test_defaults_and_roundtrip();
    test_presets_and_traversal_guard();
    test_playlists_crud_and_traversal_guard();
    print("daemon storage tests ok\n");
}

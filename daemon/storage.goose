// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Atomic disk persistence for kometa-d settings, Equalizer APO config/presets, and M3U8 queue.
namespace kometa_daemon;

import std;
import os;
import json;
import kometa from "..";
import kometa_ipc from "../ipc";

const STATE_FILE_NAME:    const u8[:] = "state.cfg";
const EQ_FILE_NAME:       const u8[:] = "eq.txt";
const QUEUE_FILE_NAME:    const u8[:] = "queue.m3u8";
const PRESETS_DIR_NAME:   const u8[:] = "presets";
const PLAYLISTS_DIR_NAME: const u8[:] = "playlists";
const PLUGIN_DATA_DIR:    const u8[:] = "plugin_data";

// Persisted player configuration and resume cursor.
struct DaemonConfig {
    volume:               f64     = 1.0,
    playback_rate:        f64     = 1.0,
    pitch_preserve:       bool    = true,
    crossfade_ms:         u32     = 2500,
    crossfade_curve:      u8      = 0,
    silence_trim:         bool    = false,
    silence_trim_db:      f32     = -55.0,
    lufs_norm:            bool    = false,
    limiter_enabled:      bool    = true,
    vis_tap_pre_eq:       bool    = false,
    repeat_mode:          u8      = 0,
    shuffle:              bool    = false,
    eq_mode:              u8      = 0,
    auto_preamp:          bool    = false,
    active_preset:        u8[64]  = [0; 64],
    active_preset_len:    u8      = 0,
    active_playlist:      u8[48]  = [0; 48],
    active_playlist_len:  u8      = 0,
    output_device_id:     u8[128] = [0; 128],
    output_device_id_len: u8      = 0,
    current_idx:          i64     = -1,
    current_pos_ms:       u64     = 0,
}

fn storage_join<B>(base: const u8[:], leaf: const u8[:], out: B&) {
    out.clear();
    out.append(base);
    if out.len > 0 && out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
        out.push('/');
    }
    out.append(leaf);
}

// Ensures `<data_dir>`, `<data_dir>/presets`, and `<data_dir>/playlists` exist.
fn storage_ensure_dirs(data_dir: const u8[:]) -> bool {
    guard data_dir.len > 0 && data_dir.len <= 960 else { return false; }
    guard make_dir(data_dir) else { return false; }
    var pdir: u8[..1024] = [];
    storage_join(data_dir, PRESETS_DIR_NAME, pdir);
    guard make_dir(pdir[..]) else { return false; }
    var pldir: u8[..1024] = [];
    storage_join(data_dir, PLAYLISTS_DIR_NAME, pldir);
    return make_dir(pldir[..]);
}

// Validates a preset name strictly (no slashes, NUL, leading dots, or `..` traversal).
fn storage_is_valid_preset_name(name: const u8[:]) -> bool {
    guard name.len >= 1 && name.len <= 48 else { return false; }
    guard name != "." && name != ".." else { return false; }
    if name[0] == '.' || name[0] == ' ' { return false; }
    for b, i in name {
        if b < 0x20 || b == '/' || b == '\\' || b == ':' || b == '*' || b == '?' || b == '"'
            || b == '<' || b == '>' || b == '|'
        {
            return false;
        }
        if b == '.' && i + 1 < name.len && name[i + 1] == '.' {
            return false;
        }
    }
    return true;
}

fn storage_preset_path<B>(data_dir: const u8[:], name: const u8[:], out: B&) -> bool {
    guard data_dir.len > 0 && data_dir.len <= 896 && storage_is_valid_preset_name(name) else { return false; }
    var pdir: u8[..1024] = [];
    storage_join(data_dir, PRESETS_DIR_NAME, pdir);
    var fname: u8[..128] = [];
    fname.append(name);
    fname.append(".txt");
    guard pdir.len + 1 + fname.len <= out.cap else { return false; }
    storage_join(pdir[..], fname[..], out);
    return true;
}

fn storage_playlist_path<B>(data_dir: const u8[:], name: const u8[:], out: B&) -> bool {
    guard data_dir.len > 0 && data_dir.len <= 896 && storage_is_valid_preset_name(name) else { return false; }
    var pldir: u8[..1024] = [];
    storage_join(data_dir, PLAYLISTS_DIR_NAME, pldir);
    var fname: u8[..128] = [];
    fname.append(name);
    fname.append(".m3u8");
    guard pldir.len + 1 + fname.len <= out.cap else { return false; }
    storage_join(pldir[..], fname[..], out);
    return true;
}

fn storage_ensure_subdir(data_dir: const u8[:], subdir: const u8[:]) -> bool {
    guard data_dir.len > 0 && subdir.len > 0 && data_dir.len + 1 + subdir.len <= 1024 && make_dir(data_dir) else {
        return false;
    }
    var dir_path: u8[..1024] = [];
    storage_join(data_dir, subdir, dir_path);
    return make_dir(dir_path[..]);
}

inline fn storage_kv_bool(out: u8[>..]&, comma: bool, key: const u8[:], val: bool) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_bool(out, val);
}

inline fn storage_kv_int(out: u8[>..]&, comma: bool, key: const u8[:], val: i64) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_int(out, val);
}

inline fn storage_kv_num(out: u8[>..]&, comma: bool, key: const u8[:], val: f64) {
    if comma { out.push(','); }
    json::format_key(out, key);
    json::format_number(out, val);
}

// Atomically persists `cfg` to `<data_dir>/state.cfg`.
fn storage_save_state(data_dir: const u8[:], cfg: const DaemonConfig&) -> bool {
    guard data_dir.len > 0 && data_dir.len <= 960 else { return false; }
    var path: u8[..1024] = [];
    storage_join(data_dir, STATE_FILE_NAME, path);
    var out: u8[>..] = [];
    out.push('{');
    storage_kv_num(out, false, "volume", cfg.volume);
    storage_kv_num(out, true, "rate", cfg.playback_rate);
    storage_kv_bool(out, true, "pitch", cfg.pitch_preserve);
    storage_kv_int(out, true, "xfade_ms", cfg.crossfade_ms);
    storage_kv_int(out, true, "xfade_curve", cfg.crossfade_curve);
    storage_kv_bool(out, true, "trim", cfg.silence_trim);
    storage_kv_num(out, true, "trim_db", cfg.silence_trim_db);
    storage_kv_bool(out, true, "lufs", cfg.lufs_norm);
    storage_kv_bool(out, true, "limiter", cfg.limiter_enabled);
    storage_kv_bool(out, true, "vis_pre", cfg.vis_tap_pre_eq);
    storage_kv_int(out, true, "repeat", cfg.repeat_mode);
    storage_kv_bool(out, true, "shuffle", cfg.shuffle);
    storage_kv_int(out, true, "eq_mode", cfg.eq_mode);
    storage_kv_bool(out, true, "auto_pre", cfg.auto_preamp);
    out.push(',');
    json::format_key(out, "preset");
    json::format_string(out, kometa_ipc::ipc_text(cfg.active_preset, cfg.active_preset_len));
    if cfg.active_playlist_len > 0 {
        out.push(',');
        json::format_key(out, "playlist");
        json::format_string(out, kometa_ipc::ipc_text(cfg.active_playlist, cfg.active_playlist_len));
    }
    if cfg.output_device_id_len > 0 {
        out.push(',');
        json::format_key(out, "out_dev_id");
        json::format_string(out, kometa_ipc::ipc_text(cfg.output_device_id, cfg.output_device_id_len));
    }
    storage_kv_int(out, true, "idx", cfg.current_idx);
    storage_kv_int(out, true, "pos_ms", cfg.current_pos_ms as! i64);
    out.append("}\n");
    return write_file_atomic(path[..], out[..]);
}

// Loads `cfg` from `<data_dir>/state.cfg`, preserving defaults if file is absent.
fn storage_load_state(data_dir: const u8[:], cfg: DaemonConfig&) -> bool {
    guard data_dir.len > 0 && data_dir.len <= 960 else { return false; }
    var path: u8[..1024] = [];
    storage_join(data_dir, STATE_FILE_NAME, path);
    if !file_exists(path[..]) {
        return true;
    }
    var raw: u8[>..] = [];
    guard read_file(path[..], raw) else { return false; }
    if raw.len == 0 { return true; }

    var loaded = DaemonConfig { .. };
    var r = json::reader(raw[..]);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "volume" { loaded.volume = clamp(json::read_number(r), 0.0, 2.0); }
        else if key == "rate" { loaded.playback_rate = clamp(json::read_number(r), 0.25, 4.0); }
        else if key == "pitch" { loaded.pitch_preserve = json::read_bool(r); }
        else if key == "xfade_ms" { loaded.crossfade_ms = clamp(json::read_int(r), 0, 12000) as! u32; }
        else if key == "xfade_curve" { loaded.crossfade_curve = clamp(json::read_int(r), 0, 1) as! u8; }
        else if key == "trim" { loaded.silence_trim = json::read_bool(r); }
        else if key == "trim_db" { loaded.silence_trim_db = clamp(json::read_number(r), -90.0, -10.0) as! f32; }
        else if key == "lufs" { loaded.lufs_norm = json::read_bool(r); }
        else if key == "limiter" { loaded.limiter_enabled = json::read_bool(r); }
        else if key == "vis_pre" { loaded.vis_tap_pre_eq = json::read_bool(r); }
        else if key == "repeat" { loaded.repeat_mode = clamp(json::read_int(r), 0, 2) as! u8; }
        else if key == "shuffle" { loaded.shuffle = json::read_bool(r); }
        else if key == "eq_mode" { loaded.eq_mode = clamp(json::read_int(r), 0, 3) as! u8; }
        else if key == "auto_pre" { loaded.auto_preamp = json::read_bool(r); }
        else if key == "preset" {
            kometa_ipc::ipc_set_text8(loaded.active_preset, loaded.active_preset_len, json::read_string(r, scratch));
        } else if key == "playlist" {
            let pl_s = json::read_string(r, scratch);
            if storage_is_valid_preset_name(pl_s) {
                kometa_ipc::ipc_set_text8(loaded.active_playlist, loaded.active_playlist_len, pl_s);
            }
        } else if key == "out_dev_id" || key == "output_device_id" {
            let dev_s = json::read_string(r, scratch);
            if dev_s.len <= 128 {
                kometa_ipc::ipc_set_text8(loaded.output_device_id, loaded.output_device_id_len, dev_s);
            }
        } else if key == "idx" { loaded.current_idx = json::read_int(r); }
        else if key == "pos_ms" { loaded.current_pos_ms = max(0, json::read_int(r)) as! u64; }
        else { json::skip(r); }
    };
    guard json::finish(r) else { return false; }
    cfg = loaded;
    return true;
}

// Atomically persists Equalizer APO config text to `<data_dir>/eq.txt`.
fn storage_save_eq(data_dir: const u8[:], eq: const kometa_dsp::EqualizerRack&) -> bool {
    guard data_dir.len > 0 else { return false; }
    var buf: u8[4096] = [0; 4096];
    let n, ok = eq.format_apo_config(buf[..]);
    guard ok else { return false; }
    guard data_dir.len <= 960 else { return false; }
    var path: u8[..1024] = [];
    storage_join(data_dir, EQ_FILE_NAME, path);
    return write_file_atomic(path[..], buf[..n]);
}

// Atomically persists `queue` as `#EXTM3U` to `<data_dir>/queue.m3u8`.
fn storage_save_queue(data_dir: const u8[:], queue: const kometa::PlaylistQueue&) -> bool {
    guard data_dir.len > 0 && data_dir.len <= 960 else { return false; }
    var m3u_buf: u8[..65536] = [];
    guard kometa::playlist_format_m3u(queue, m3u_buf) else { return false; }
    var path: u8[..1024] = [];
    storage_join(data_dir, QUEUE_FILE_NAME, path);
    return write_file_atomic(path[..], m3u_buf[..]);
}

// Atomically saves `eq` as `<data_dir>/presets/<name>.txt`.
fn storage_save_preset(
    data_dir: const u8[:],
    name:     const u8[:],
    eq:       const kometa_dsp::EqualizerRack&,
) -> bool {
    var path: u8[..1024] = [];
    guard storage_preset_path(data_dir, name, path) else { return false; }
    var buf: u8[4096] = [0; 4096];
    let n, ok = eq.format_apo_config(buf[..]);
    guard ok else { return false; }
    return write_file_atomic(path[..], buf[..n]);
}

// Loads `<data_dir>/presets/<name>.txt` into `eq`.
fn storage_load_preset(
    data_dir: const u8[:],
    name:     const u8[:],
    eq:       kometa_dsp::EqualizerRack&,
) -> bool {
    var path: u8[..1024] = [];
    guard storage_preset_path(data_dir, name, path) else { return false; }
    guard file_exists(path[..]) else { return false; }
    var raw: u8[>..] = [];
    guard read_file(path[..], raw) else { return false; }
    return eq.parse_apo_config(raw[..]);
}

// Deletes `<data_dir>/presets/<name>.txt` if it exists and passes name sanitization.
fn storage_delete_preset(data_dir: const u8[:], name: const u8[:]) -> bool {
    var path: u8[..1024] = [];
    guard storage_preset_path(data_dir, name, path) else { return false; }
    guard file_exists(path[..]) else { return false; }
    return delete_file(path[..]);
}

fn storage_extract_stem(line_in: const u8[:], ext: const u8[:]) -> const u8[:], bool {
    var line = line_in;
    if line.len > 0 && line[line.len - 1] == '\r' {
        line = line[..line.len - 1];
    }
    guard line.len > ext.len && line[(line.len - ext.len)..] == ext else {
        return "", false;
    }
    let stem = line[..(line.len - ext.len)];
    guard storage_is_valid_preset_name(stem) else {
        return "", false;
    }
    return stem, true;
}

// Lists valid `.txt` preset stems from `<data_dir>/presets/` into `out`.
fn storage_list_presets(data_dir: const u8[:], out: kometa_ipc::DaemonPresetList&) -> bool {
    out = kometa_ipc::DaemonPresetList { .. };
    guard data_dir.len > 0 && data_dir.len <= 960 else { return true; }
    var pdir: u8[..1024] = [];
    storage_join(data_dir, PRESETS_DIR_NAME, pdir);
    guard is_dir(pdir[..]) else { return true; }
    var listing: u8[>..] = [];
    guard list_dir(pdir[..], listing) else { return false; }

    let list_len = listing.len;
    var pos: i64 = 0;
    while pos < list_len && out.count < 64 {
        var end = pos;
        while end < list_len && listing[end] != '\n' {
            end += 1;
        }
        let stem, ok_stem = storage_extract_stem(listing[pos..end], ".txt");
        if ok_stem {
            var ln: u8 = 0;
            kometa_ipc::ipc_set_text8(out.names[out.count][..], ln, stem);
            out.lens[out.count] = ln;
            out.count += 1;
        }
        pos = end + 1;
    }
    return true;
}

// Atomically saves `queue` as `#EXTM3U` into `<data_dir>/playlists/<name>.m3u8`.
fn storage_save_playlist(
    data_dir: const u8[:],
    name:     const u8[:],
    queue:    const kometa::PlaylistQueue&,
) -> bool {
    var path: u8[..1024] = [];
    guard storage_playlist_path(data_dir, name, path) else { return false; }
    guard storage_ensure_subdir(data_dir, PLAYLISTS_DIR_NAME) else { return false; }
    var m3u_buf: u8[..65536] = [];
    guard kometa::playlist_format_m3u(queue, m3u_buf) else { return false; }
    return write_file_atomic(path[..], m3u_buf[..]);
}

// Creates an empty `#EXTM3U` playlist at `<data_dir>/playlists/<name>.m3u8` if it does not exist.
fn storage_create_playlist(data_dir: const u8[:], name: const u8[:]) -> bool {
    var path: u8[..1024] = [];
    guard storage_playlist_path(data_dir, name, path) else { return false; }
    guard storage_ensure_subdir(data_dir, PLAYLISTS_DIR_NAME) else { return false; }
    guard !file_exists(path[..]) else { return false; }
    return write_file_atomic(path[..], "#EXTM3U\n");
}

// Loads `<data_dir>/playlists/<name>.m3u8` transactionally into `queue`.
fn storage_load_playlist(
    data_dir: const u8[:],
    name:     const u8[:],
    queue:    kometa::PlaylistQueue&,
) -> bool {
    var path: u8[..1024] = [];
    guard storage_playlist_path(data_dir, name, path) else { return false; }
    guard file_exists(path[..]) else { return false; }
    var raw: u8[>..] = [];
    guard read_file(path[..], raw) else { return false; }

    var tmp = kometa::PlaylistQueue { .. };
    if raw.len > 0 {
        let _, ok_p = kometa::playlist_parse_m3u(raw[..], "", tmp);
        guard ok_p else { return false; }
    }
    queue.clear();
    for p in tmp.len {
        let idx = tmp.order[p];
        guard idx >= 0 && idx < tmp.len else { continue; }
        let it .= tmp.items[idx];
        let _ = queue.add(it.uri[..], it.title[..], it.duration_ms);
    }
    return true;
}

// Deletes `<data_dir>/playlists/<name>.m3u8` if it exists and passes name sanitization.
fn storage_delete_playlist(data_dir: const u8[:], name: const u8[:]) -> bool {
    var path: u8[..1024] = [];
    guard storage_playlist_path(data_dir, name, path) else { return false; }
    guard file_exists(path[..]) else { return false; }
    return delete_file(path[..]);
}

fn storage_ascii_cmp(a: const u8[:], b: const u8[:]) -> i64 {
    let n = min(a.len, b.len);
    for i in n {
        if a[i] < b[i] { return -1; }
        if a[i] > b[i] { return 1; }
    }
    if a.len < b.len { return -1; }
    if a.len > b.len { return 1; }
    return 0;
}

// Lists valid `.m3u8` playlist stems from `<data_dir>/playlists/` into `out` sorted lexicographically.
fn storage_list_playlists(data_dir: const u8[:], out: kometa_ipc::DaemonPlaylistList&) -> bool {
    out = kometa_ipc::DaemonPlaylistList { .. };
    guard data_dir.len > 0 && data_dir.len <= 960 else { return true; }
    var pldir: u8[..1024] = [];
    storage_join(data_dir, PLAYLISTS_DIR_NAME, pldir);
    guard is_dir(pldir[..]) else { return true; }
    var listing: u8[>..] = [];
    guard list_dir(pldir[..], listing) else { return false; }

    let list_len = listing.len;
    var pos: i64 = 0;
    while pos < list_len && out.count < kometa_ipc::PLAYLIST_LIST_CAP {
        var end = pos;
        while end < list_len && listing[end] != '\n' {
            end += 1;
        }
        let stem, ok_stem = storage_extract_stem(listing[pos..end], ".m3u8");
        if ok_stem {
            var ln: u8 = 0;
            kometa_ipc::ipc_set_text8(out.names[out.count][..], ln, stem);
            out.lens[out.count] = ln;
            out.count += 1;
        }
        pos = end + 1;
    }

    var i: i64 = 1;
    while i < out.count {
        var j = i;
        while j > 0 {
            let prev = out.names[j - 1][..out.lens[j - 1]];
            let cur = out.names[j][..out.lens[j]];
            if storage_ascii_cmp(prev, cur) <= 0 { break; }
            let tmp_name = out.names[j - 1];
            let tmp_len = out.lens[j - 1];
            out.names[j - 1] = out.names[j];
            out.lens[j - 1] = out.lens[j];
            out.names[j] = tmp_name;
            out.lens[j] = tmp_len;
            j -= 1;
        }
        i += 1;
    }
    return true;
}

// Loads state, EQ config, and M3U8 queue from `data_dir` cleanly (missing files keep defaults).
fn storage_load_all(
    data_dir: const u8[:],
    cfg:      DaemonConfig&,
    eq:       kometa_dsp::EqualizerRack&,
    queue:    kometa::PlaylistQueue&,
) -> bool {
    guard storage_ensure_dirs(data_dir) else { return false; }
    guard storage_load_state(data_dir, cfg) else { return false; }

    let mode = if cfg.eq_mode == 1 {
        kometa_dsp::EqMode.Graphic10
    } else if cfg.eq_mode == 2 {
        kometa_dsp::EqMode.Graphic15
    } else if cfg.eq_mode == 3 {
        kometa_dsp::EqMode.Graphic31
    } else {
        kometa_dsp::EqMode.Parametric
    };
    guard eq.init(48000.0, mode) else { return false; }

    var raw_buf: u8[>..]    = [];
    var eq_path: u8[..1024] = [];
    storage_join(data_dir, EQ_FILE_NAME, eq_path);
    if file_exists(eq_path[..]) {
        if read_file(eq_path[..], raw_buf) && raw_buf.len > 0 {
            let _ = eq.parse_apo_config(raw_buf[..]);
        }
    }

    queue.reset();
    var q_path: u8[..1024] = [];
    storage_join(data_dir, QUEUE_FILE_NAME, q_path);
    if file_exists(q_path[..]) {
        raw_buf.clear();
        if read_file(q_path[..], raw_buf) && raw_buf.len > 0 {
            let _, _ = kometa::playlist_parse_m3u(raw_buf[..], "", queue);
        }
    }
    if cfg.current_idx >= 0 && cfg.current_idx < queue.len {
        let _ = queue.select(cfg.current_idx);
    } else {
        cfg.current_idx = if queue.len > 0 { 0 } else { -1 };
    }
    return true;
}

// Atomically writes `daemon.json` (`pid`, `port`, `token`) with private permissions (`0600` / user-only DACL).
fn storage_write_daemon_json(dir: const u8[:], pid: u64, port: u16, token: const u8[:]) -> bool {
    guard dir.len > 0 && dir.len <= 960 && pid > 0 && port > 0 && token.len >= 16 else { return false; }
    var path: u8[..1024] = [];
    storage_join(dir, kometa_ipc::LOCKFILE_NAME, path);
    var body: u8[>..] = [];
    body.append("{\"pid\":");
    json::format_int(body, pid as! i64);
    body.append(",\"port\":");
    json::format_int(body, port);
    body.append(",\"token\":");
    json::format_string(body, token);
    body.append("}\n");
    return kometa_ipc::write_file_private(path[..], body[..]);
}

// Resolves and ensures `<data_dir>/plugin_data/<plugin_id>` exists, returning its path in `out`.
fn storage_plugin_data_dir<B>(data_dir: const u8[:], plugin_id: const u8[:], out: B&) -> bool {
    out.clear();
    guard data_dir.len > 0 && kometa_ipc::is_valid_plugin_id(plugin_id) else { return false; }
    guard storage_ensure_subdir(data_dir, PLUGIN_DATA_DIR) else { return false; }
    guard data_dir.len + PLUGIN_DATA_DIR.len + plugin_id.len + 4 <= 1024 else { return false; }
    var root: u8[..1024] = [];
    storage_join(data_dir, PLUGIN_DATA_DIR, root);
    guard root.len + 1 + plugin_id.len <= out.cap else { return false; }
    storage_join(root[..], plugin_id, out);
    return make_dir(out[..]);
}

// Resolves `<data_dir>/plugin_data/<plugin_id>/config.json` into `out` without creating directories.
fn storage_plugin_config_path<B>(data_dir: const u8[:], plugin_id: const u8[:], out: B&) -> bool {
    out.clear();
    guard data_dir.len > 0 && kometa_ipc::is_valid_plugin_id(plugin_id) else { return false; }
    guard data_dir.len + PLUGIN_DATA_DIR.len + plugin_id.len + 16 <= 1024 else { return false; }
    var root: u8[..1024] = [];
    storage_join(data_dir, PLUGIN_DATA_DIR, root);
    var pdir: u8[..1024] = [];
    storage_join(root[..], plugin_id, pdir);
    guard pdir.len + 16 <= out.cap else { return false; }
    storage_join(pdir[..], "config.json", out);
    return true;
}

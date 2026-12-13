// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// External source plugin (`kometa_source_v1`) host lifecycle, secret-safe config,
// policy enforcement, and WASAPI capture routing for `kometa-d`.
namespace kometa_daemon;

import std;
import os;
import json;
import kometa_audio from "../audio";
import kometa_ipc from "../ipc";

const EXT_CAP_PCM_CAP:     i64 = 4096;
const EXT_LIVE_CUSHION_FR: i64 = 1920;
const EXT_DRIFT_GAIN:      f64 = 0.0000025;
const EXT_DRIFT_MIN:       f64 = 0.995;
const EXT_DRIFT_MAX:       f64 = 1.005;
const EXT_LOG_REDACT_CAP:  i64 = 1024;

// Per-plugin persisted configuration values loaded from `<data_dir>/plugin_data/<id>/config.json`.
struct PluginSavedConfig {
    plugin_id: u8[32]                            = [0; 32],
    id_len:    u8                                = 0,
    has_val:   bool[16]                          = [false; 16],
    vals:      kometa_ipc::HostConfigSetting[16] = [kometa_ipc::HostConfigSetting { .. }; 16],
}

// Active external source plugin runtime state owned by `PlayerEngine`.
struct ExtSourceRuntime {
    active:          bool                       = false,
    id:              u8[32]                     = [0; 32],
    id_len:          u8                         = 0,
    name:            u8[48]                     = [0; 48],
    name_len:        u8                         = 0,
    artist:          u8[96]                     = [0; 96],
    artist_len:      u8                         = 0,
    album:           u8[96]                     = [0; 96],
    album_len:       u8                         = 0,
    title:           u8[128]                    = [0; 128],
    title_len:       u8                         = 0,
    attrib_label:    u8[32]                     = [0; 32],
    attrib_len:      u8                         = 0,
    attrib_url:      u8[128]                    = [0; 128],
    attrib_url_len:  u8                         = 0,
    url:             u8[192]                    = [0; 192],
    url_len:         u8                         = 0,
    cover_url:       u8[192]                    = [0; 192],
    cover_url_len:   u8                         = 0,
    audio_badge:     u8[32]                     = [0; 32],
    audio_badge_len: u8                         = 0,
    device_name:     u8[64]                     = [0; 64],
    device_name_len: u8                         = 0,
    notice:          u8[128]                    = [0; 128],
    notice_len:      u8                         = 0,
    cap_dev_id:      u8[128]                    = [0; 128],
    cap_dev_len:     u8                         = 0,
    route_mode:      u8                         = 0,
    connected:       bool                       = false,
    logged_in:       bool                       = false,
    is_active:       bool                       = false,
    status:          u8                         = 0,
    shuffle:         bool                       = false,
    repeat:          u8                         = 0,
    volume:          u8                         = 100,
    pos_ms:          u64                        = 0,
    sync_mono_ms:    u64                        = 0,
    speed:           f32                        = 1.0,
    dur_ms:          u64                        = 0,
    actions_mask:    u16                        = 0,
    policy:          kometa_ipc::SourcePolicy   = kometa_ipc::SourcePolicy { .. },
    target_pid:      u64                        = 0,
    proc_handle:     u64                        = 0,
    cap:             kometa_audio::AudioCapture = kometa_audio::AudioCapture { .. },
    slot_handle:     u64                        = 0,
    drift_rate:      f64                        = 1.0,
}

// Top-level plugin registry and external queue owners (kept out of `PlayerEngine` stack frames).
var g_plugins:     kometa_ipc::PluginManifest[>..] = [];
var g_plugin_cfgs: PluginSavedConfig[>..]          = [];
var g_ext_queue:   kometa_ipc::PluginQueueMsg      = kometa_ipc::PluginQueueMsg { .. };
var g_ext_cap_pcm: f32[>..]                        = [];

fn sources_find_manifest_idx(id: const u8[:]) -> i64 {
    for &m, i in g_plugins {
        if kometa_ipc::ipc_text(m.id, m.id_len) == id {
            return i;
        }
    }
    return -1;
}

fn sources_has_ctrl_or_nul(s: const u8[:]) -> bool {
    for b in s {
        if b == 0 || b == '\r' || b == '\n' {
            return true;
        }
    }
    return false;
}

fn sources_parse_i64_str(s: const u8[:]) -> i64, bool {
    guard s.len > 0 else { return 0, false; }
    var idx: i64 = 0;
    var neg = false;
    if s[0] == '-' {
        neg = true;
        idx = 1;
    } else if s[0] == '+' {
        idx = 1;
    }
    guard idx < s.len else { return 0, false; }
    var acc: i64 = 0;
    for b in s[idx..] {
        guard b >= '0' && b <= '9' else { return 0, false; }
        guard acc < 900000000000000000 else { return 0, false; }
        acc = acc * 10 + (b - '0');
    }
    return if neg { -acc } else { acc }, true;
}

fn sources_parse_f64_str(s: const u8[:]) -> f64, bool {
    guard s.len > 0 else { return 0.0, false; }
    var idx: i64 = 0;
    var neg = false;
    if s[0] == '-' {
        neg = true;
        idx = 1;
    } else if s[0] == '+' {
        idx = 1;
    }
    guard idx < s.len else { return 0.0, false; }
    var ipart: f64 = 0.0;
    var frac:  f64 = 0.0;
    var div:   f64 = 1.0;
    var dot = false;
    var digits: i64 = 0;
    for b in s[idx..] {
        if b == '.' {
            guard !dot else { return 0.0, false; }
            dot = true;
        } else {
            guard b >= '0' && b <= '9' else { return 0.0, false; }
            let d = (b - '0') as f64;
            if !dot { ipart = ipart * 10.0 + d; }
            else {
                div *= 10.0;
                frac += d / div;
            }
            digits += 1;
        }
    }
    guard digits > 0 else { return 0.0, false; }
    let v = ipart + frac;
    return if neg { -v } else { v }, true;
}

fn sources_setting_init_from_default(
    f:       const kometa_ipc::PluginSettingsField&,
    out_val: kometa_ipc::HostConfigSetting&,
    has_val: bool&,
) {
    out_val = kometa_ipc::HostConfigSetting { .. };
    has_val = false;
    kometa_ipc::ipc_set_text8(out_val.key, out_val.key_len, kometa_ipc::ipc_text(f.key, f.key_len));
    let def_s = kometa_ipc::ipc_text(f.default_val, f.default_len);
    match f.kind {
        Bool => {
            out_val.kind = kometa_ipc::HostSettingValKind.Bool;
            if def_s == "true" || def_s == "1" {
                out_val.bool_val = true;
                has_val = true;
            } else if def_s == "false" || def_s == "0" {
                out_val.bool_val = false;
                has_val = true;
            }
        },
        Int => {
            out_val.kind = kometa_ipc::HostSettingValKind.Int;
            let iv, ok_i = sources_parse_i64_str(def_s);
            if ok_i {
                out_val.int_val = iv;
                has_val = true;
            }
        },
        Float => {
            out_val.kind = kometa_ipc::HostSettingValKind.Num;
            let fv, ok_f = sources_parse_f64_str(def_s);
            if ok_f {
                out_val.num_val = fv;
                has_val = true;
            }
        },
        _ => {
            out_val.kind = kometa_ipc::HostSettingValKind.Str;
            if def_s.len > 0 && f.kind != kometa_ipc::PluginSettingType.Secret {
                kometa_ipc::ipc_set_text16(out_val.str_val, out_val.str_len, def_s);
                has_val = true;
            }
        },
    }
}

fn sources_read_setting_value(
    r:       json::Reader&,
    scratch: u8[>..]&,
    f:       const kometa_ipc::PluginSettingsField&,
    out_val: kometa_ipc::HostConfigSetting&,
    has_val: bool&,
) -> bool {
    let ch = json::peek(r);
    if ch == 'n' {
        json::skip(r);
        return true;
    }
    match f.kind {
        Secret => {
            guard ch == '"' else {
                json::skip(r);
                return false;
            }
            let s = json::read_string(r, scratch);
            guard !sources_has_ctrl_or_nul(s) else { return false; }
            if s.len == 0 || s == "********" {
                return true;
            }
            guard s.len <= 255 else { return false; }
            out_val.kind = kometa_ipc::HostSettingValKind.Str;
            kometa_ipc::ipc_set_text16(out_val.str_val, out_val.str_len, s);
            has_val = true;
            return true;
        },
        Bool => {
            var bv = false;
            if ch == 't' || ch == 'f' {
                bv = json::read_bool(r);
            } else if ch == '"' {
                let s = json::read_string(r, scratch);
                if s == "true" || s == "1" || s == "on" { bv = true; }
                else if s == "false" || s == "0" || s == "off" { bv = false; }
                else { return false; }
            } else {
                json::skip(r);
                return false;
            }
            out_val.kind = kometa_ipc::HostSettingValKind.Bool;
            out_val.bool_val = bv;
            has_val = true;
            return true;
        },
        Int => {
            var iv: i64 = 0;
            if ch == '-' || (ch >= '0' && ch <= '9') {
                iv = json::read_int(r);
            } else if ch == '"' {
                let parsed, ok_i = sources_parse_i64_str(json::read_string(r, scratch));
                guard ok_i else { return false; }
                iv = parsed;
            } else {
                json::skip(r);
                return false;
            }
            out_val.kind = kometa_ipc::HostSettingValKind.Int;
            out_val.int_val = iv;
            has_val = true;
            return true;
        },
        Float => {
            var fv: f64 = 0.0;
            if ch == '-' || (ch >= '0' && ch <= '9') {
                fv = json::read_number(r);
            } else if ch == '"' {
                let parsed, ok_f = sources_parse_f64_str(json::read_string(r, scratch));
                guard ok_f else { return false; }
                fv = parsed;
            } else {
                json::skip(r);
                return false;
            }
            out_val.kind = kometa_ipc::HostSettingValKind.Num;
            out_val.num_val = fv;
            has_val = true;
            return true;
        },
        Select => {
            guard ch == '"' else {
                json::skip(r);
                return false;
            }
            let s = json::read_string(r, scratch);
            guard s.len <= 255 && !sources_has_ctrl_or_nul(s) else { return false; }
            let oc = clamp(f.option_count as i64, 0, kometa_ipc::SOURCE_MAX_OPTIONS);
            if oc > 0 && s.len > 0 {
                var matched = false;
                for i in oc {
                    if kometa_ipc::ipc_text(f.options[i][..], f.option_lens[i]) == s {
                        matched = true;
                        break;
                    }
                }
                guard matched else { return false; }
            }
            out_val.kind = kometa_ipc::HostSettingValKind.Str;
            kometa_ipc::ipc_set_text16(out_val.str_val, out_val.str_len, s);
            has_val = s.len > 0;
            return true;
        },
        _ => {
            guard ch == '"' else {
                json::skip(r);
                return false;
            }
            let s = json::read_string(r, scratch);
            guard s.len <= 255 && !sources_has_ctrl_or_nul(s) else { return false; }
            out_val.kind = kometa_ipc::HostSettingValKind.Str;
            kometa_ipc::ipc_set_text16(out_val.str_val, out_val.str_len, s);
            has_val = s.len > 0;
            return true;
        },
    }
}

fn sources_apply_config_json_to_saved(
    mf:      const kometa_ipc::PluginManifest&,
    raw:     const u8[:],
    cfg:     PluginSavedConfig&,
    out_err: u8[>..]&,
) -> bool {
    out_err.clear();
    var next = cfg;
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var bad = false;
    var saw_settings = false;
    let sc = clamp(mf.setting_count, 0, kometa_ipc::SOURCE_MAX_SETTINGS);

    fn apply_kv(k: const u8[:]) {
        for i in sc {
            if kometa_ipc::ipc_text(mf.settings[i].key, mf.settings[i].key_len) == k {
                if !sources_read_setting_value(r, scratch, mf.settings[i], next.vals[i], next.has_val[i]) {
                    bad = true;
                    out_err.append("invalid setting value for ");
                    out_err.append(k);
                }
                return;
            }
        }
        json::skip(r);
    }

    json::each_member(r) { key =>
        if key == "settings" && json::peek(r) == '{' {
            saw_settings = true;
            json::each_member(r) { skey =>
                apply_kv(skey);
            };
        } else if !saw_settings && key != "id" && key != "type" && key != "action" {
            apply_kv(key);
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && !bad else {
        if out_err.len == 0 { out_err.append("invalid config JSON"); }
        return false;
    }
    cfg = next;
    return true;
}

fn sources_load_saved_config(data_dir: const u8[:], mf: const kometa_ipc::PluginManifest&, out: PluginSavedConfig&) {
    out = PluginSavedConfig { .. };
    let id = kometa_ipc::ipc_text(mf.id, mf.id_len);
    kometa_ipc::ipc_set_text8(out.plugin_id, out.id_len, id);
    let sc = clamp(mf.setting_count, 0, kometa_ipc::SOURCE_MAX_SETTINGS);
    for i in sc {
        sources_setting_init_from_default(mf.settings[i], out.vals[i], out.has_val[i]);
    }
    var cfg_path: u8[..512] = [];
    guard storage_plugin_config_path(data_dir, id, cfg_path) else { return; }
    guard file_exists(cfg_path[..]) else { return; }
    var raw: u8[>..] = [];
    guard read_file(cfg_path[..], raw) && raw.len > 0 else { return; }
    var err_ign: u8[>..] = [];
    let _ = sources_apply_config_json_to_saved(mf, raw[..], out, err_ign);
}

fn sources_write_saved_config(
    data_dir: const u8[:],
    mf:       const kometa_ipc::PluginManifest&,
    cfg:      const PluginSavedConfig&,
) -> bool {
    let id = kometa_ipc::ipc_text(mf.id, mf.id_len);
    var pdir: u8[..512] = [];
    guard storage_plugin_data_dir(data_dir, id, pdir) else { return false; }
    var cfg_path: u8[..512] = [];
    storage_join(pdir[..], "config.json", cfg_path);

    var out: u8[>..] = [];
    out.push('{');
    kometa_ipc::json_kv_str(out, false, "id", id);
    out.append(",\"settings\":{");
    let sc = clamp(mf.setting_count, 0, kometa_ipc::SOURCE_MAX_SETTINGS);
    var emitted: i64 = 0;
    for i in sc {
        if !cfg.has_val[i] { continue; }
        let v .= cfg.vals[i];
        if emitted > 0 { out.push(','); }
        json::format_key(out, kometa_ipc::ipc_text(v.key, v.key_len));
        match v.kind {
            Str => { json::format_string(out, kometa_ipc::ipc_text(v.str_val, v.str_len)); },
            Bool => { json::format_bool(out, v.bool_val); },
            Int => { json::format_int(out, v.int_val); },
            Num => { json::format_number(out, v.num_val); },
        }
        emitted += 1;
    }
    out.append("}}\n");
    return kometa_ipc::write_file_private(cfg_path[..], out[..]);
}

// Discovers all source plugins and loads private saved configs into `g_plugins` / `g_plugin_cfgs`.
fn sources_discover_all(data_dir: const u8[:]) {
    if g_ext_cap_pcm.len < EXT_CAP_PCM_CAP {
        g_ext_cap_pcm.resize(EXT_CAP_PCM_CAP, 0.0);
    }
    g_plugins.clear();
    g_plugin_cfgs.clear();
    let _ = kometa_ipc::discover_source_plugins(data_dir, g_plugins);
    for &mf in g_plugins {
        var scfg = PluginSavedConfig { .. };
        sources_load_saved_config(data_dir, mf, scfg);
        g_plugin_cfgs.push(scfg);
    }
}

fn sources_saved_capture_device(idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < g_plugins.len && idx < g_plugin_cfgs.len else { return ""; }
    let mf .= g_plugins[idx];
    let cfg .= g_plugin_cfgs[idx];
    let sc = clamp(mf.setting_count, 0, kometa_ipc::SOURCE_MAX_SETTINGS);
    for i in sc {
        let f .= mf.settings[i];
        if (f.kind == kometa_ipc::PluginSettingType.CaptureDevice
            || kometa_ipc::ipc_text(f.key, f.key_len) == "capture_device_id") && cfg.has_val[i]
        {
            return kometa_ipc::ipc_text(cfg.vals[i].str_val, cfg.vals[i].str_len);
        }
    }
    return "";
}

fn sources_build_host_config_msg(
    data_dir: const u8[:],
    out_dev:  const u8[:],
    idx:      i64,
    out_msg:  kometa_ipc::HostConfigMsg&,
) -> bool {
    out_msg = kometa_ipc::HostConfigMsg { .. };
    guard idx >= 0 && idx < g_plugins.len && idx < g_plugin_cfgs.len else { return false; }
    let mf .= g_plugins[idx];
    let cfg .= g_plugin_cfgs[idx];
    let id = kometa_ipc::ipc_text(mf.id, mf.id_len);
    kometa_ipc::ipc_set_text8(out_msg.id, out_msg.id_len, id);
    var pdir: u8[..512] = [];
    if storage_plugin_data_dir(data_dir, id, pdir) {
        kometa_ipc::ipc_set_text16(out_msg.data_dir, out_msg.data_dir_len, pdir[..]);
    }
    kometa_ipc::ipc_set_text8(out_msg.output_device_id, out_msg.output_device_id_len, out_dev);
    let sc = clamp(mf.setting_count, 0, kometa_ipc::SOURCE_MAX_SETTINGS);
    for i in sc {
        if !cfg.has_val[i] { continue; }
        if out_msg.setting_count < 16 {
            out_msg.settings[out_msg.setting_count] = cfg.vals[i];
            out_msg.setting_count += 1;
        }
    }
    return true;
}

// Encodes discovered source plugins + policy + schema + masked saved settings for `GET /api/v1/sources`.
// Secret values are ALWAYS masked as `"********"` when set or `""` when unset.
fn sources_encode_list_json(
    active_id: const u8[:],
    out:       kometa_ipc::DaemonSourcesListJson&,
    rev:       u64 = 0,
) -> bool {
    out = kometa_ipc::DaemonSourcesListJson { rev: rev, .. };
    var buf: u8[>..] = [];
    buf.push('{');
    kometa_ipc::json_kv_int(buf, false, "rev", rev as! i64);
    kometa_ipc::json_kv_str(buf, true, "active", active_id);
    buf.append(",\"sources\":[");
    for &m, idx in g_plugins {
        if idx > 0 { buf.push(','); }
        let id = kometa_ipc::ipc_text(m.id, m.id_len);
        let st_s = match m.status {
            Ready => "ready",
            MissingBinary => "missing_binary",
            UnsupportedPlatform => "unsupported_platform",
            InvalidManifest => "invalid_manifest",
            InvalidPath => "invalid_path",
        };
        buf.push('{');
        kometa_ipc::json_kv_str(buf, false, "id", id);
        kometa_ipc::json_kv_str(buf, true, "name", kometa_ipc::ipc_text(m.name, m.name_len));
        kometa_ipc::json_kv_str(buf, true, "version", kometa_ipc::ipc_text(m.version, m.version_len));
        kometa_ipc::json_kv_str(buf, true, "abi", kometa_ipc::ipc_text(m.abi, m.abi_len));
        kometa_ipc::json_kv_str(buf, true, "status", st_s);
        kometa_ipc::json_kv_bool(buf, true, "active", active_id.len > 0 && id == active_id);
        kometa_ipc::json_kv_str(buf, true, "diag", kometa_ipc::ipc_text(m.diag, m.diag_len));
        kometa_ipc::json_kv_str(buf, true, "attribution_label", kometa_ipc::ipc_text(m.attribution_label, m.attribution_label_len));
        kometa_ipc::json_kv_str(buf, true, "attribution_url", kometa_ipc::ipc_text(m.attribution_url, m.attribution_url_len));
        kometa_ipc::json_kv_int(buf, true, "capabilities", m.caps_mask);
        buf.append(",\"policy\":{");
        kometa_ipc::json_kv_bool(buf, false, "allow_dvr", m.policy.allow_dvr);
        kometa_ipc::json_kv_bool(buf, true, "allow_record", m.policy.allow_record);
        kometa_ipc::json_kv_bool(buf, true, "allow_restream", m.policy.allow_restream);
        kometa_ipc::json_kv_bool(buf, true, "allow_crossfade", m.policy.allow_crossfade);
        kometa_ipc::json_kv_bool(buf, true, "require_attribution", m.policy.require_attribution);
        buf.append("},\"settings_schema\":[");
        let sc = clamp(m.setting_count, 0, kometa_ipc::SOURCE_MAX_SETTINGS);
        for j in sc {
            if j > 0 { buf.push(','); }
            let f .= m.settings[j];
            buf.push('{');
            kometa_ipc::json_kv_str(buf, false, "key", kometa_ipc::ipc_text(f.key, f.key_len));
            kometa_ipc::json_kv_str(buf, true, "label", kometa_ipc::ipc_text(f.label, f.label_len));
            kometa_ipc::json_kv_str(buf, true, "type", kometa_ipc::setting_type_name(f.kind));
            kometa_ipc::json_kv_bool(buf, true, "required", f.required);
            let def_v = if f.kind == kometa_ipc::PluginSettingType.Secret {
                ""
            } else {
                kometa_ipc::ipc_text(f.default_val, f.default_len)
            };
            kometa_ipc::json_kv_str(buf, true, "default", def_v);
            kometa_ipc::json_kv_str(buf, true, "placeholder", kometa_ipc::ipc_text(f.placeholder, f.placeholder_len));
            kometa_ipc::json_kv_str(buf, true, "description", kometa_ipc::ipc_text(f.description, f.description_len));
            buf.append(",\"options\":[");
            let oc = clamp(f.option_count as i64, 0, kometa_ipc::SOURCE_MAX_OPTIONS);
            for k in oc {
                if k > 0 { buf.push(','); }
                json::format_string(buf, kometa_ipc::ipc_text(f.options[k][..], f.option_lens[k]));
            }
            buf.append("]}");
        }
        buf.append("],\"saved_settings_masked\":{");
        if idx < g_plugin_cfgs.len {
            let scfg .= g_plugin_cfgs[idx];
            var emitted: i64 = 0;
            for j in sc {
                let f .= m.settings[j];
                let kname = kometa_ipc::ipc_text(f.key, f.key_len);
                if kname.len == 0 { continue; }
                if emitted > 0 { buf.push(','); }
                json::format_key(buf, kname);
                if f.kind == kometa_ipc::PluginSettingType.Secret {
                    let is_set = scfg.has_val[j] && scfg.vals[j].str_len > 0;
                    json::format_string(buf, if is_set { "********" } else { "" });
                } else if scfg.has_val[j] {
                    let sv .= scfg.vals[j];
                    match sv.kind {
                        Str => { json::format_string(buf, kometa_ipc::ipc_text(sv.str_val, sv.str_len)); },
                        Bool => { json::format_bool(buf, sv.bool_val); },
                        Int => { json::format_int(buf, sv.int_val); },
                        Num => { json::format_number(buf, sv.num_val); },
                    }
                } else {
                    json::format_string(buf, "");
                }
                emitted += 1;
            }
        }
        buf.append("}}");
    }
    buf.append("]}");
    guard buf.len <= out.data.len else { return false; }
    kometa_ipc::ipc_set_text16(out.data, out.len, buf[..]);
    return true;
}

fn sources_queue_outbound_json(plugin_id: const u8[:], json_payload: const u8[:], is_close: bool = false) -> bool {
    guard json_payload.len <= 4096 else { return false; }
    var msg = kometa_ipc::PluginHostOutboundMsg { is_close: is_close, .. };
    kometa_ipc::ipc_set_text8(msg.id, msg.id_len, plugin_id);
    kometa_ipc::ipc_set_text16(msg.data, msg.len, json_payload);
    return qput(msg);
}

fn sources_send_host_cmd(eng: const ExtSourceRuntime&, cmd: kometa_ipc::HostCommandMsg) -> bool {
    guard eng.active && eng.id_len > 0 else { return false; }
    var js: u8[>..] = [];
    guard kometa_ipc::host_command_to_json(cmd, js) else { return false; }
    return sources_queue_outbound_json(kometa_ipc::ipc_text(eng.id, eng.id_len), js[..], false);
}

fn sources_send_host_config(
    data_dir:  const u8[:],
    out_dev:   const u8[:],
    plugin_id: const u8[:],
) -> bool {
    let idx = sources_find_manifest_idx(plugin_id);
    guard idx >= 0 else { return false; }
    var hcfg = kometa_ipc::HostConfigMsg { .. };
    guard sources_build_host_config_msg(data_dir, out_dev, idx, hcfg) else { return false; }
    var js: u8[>..] = [];
    guard kometa_ipc::host_config_to_json(hcfg, js) else { return false; }
    return sources_queue_outbound_json(plugin_id, js[..], false);
}

fn sources_effective_pos_ms(ext: const ExtSourceRuntime&) -> u64 {
    guard ext.active else { return 0; }
    if ext.status != kometa_ipc::PLUGIN_STATUS_PLAYING || ext.sync_mono_ms == 0 {
        return ext.pos_ms;
    }
    let now_mono = max(0, clock_ns() / 1_000_000) as! u64;
    if now_mono <= ext.sync_mono_ms { return ext.pos_ms; }
    let dt = (now_mono - ext.sync_mono_ms) as f64;
    let spd = if ext.speed > 0.05 && ext.speed <= 4.0 { ext.speed as f64 } else { 1.0 };
    let est = ext.pos_ms + ((dt * spd + 0.5) as! u64);
    if ext.dur_ms > 0 && est > ext.dur_ms { return ext.dur_ms; }
    return est;
}

fn sources_parse_ui_action(raw: const u8[:], out: kometa_ipc::HostUiActionMsg&) -> bool {
    out = kometa_ipc::HostUiActionMsg { .. };
    guard raw.len > 0 else { return false; }
    if raw[0] == '{' {
        var r = json::reader(raw);
        var scratch: u8[>..] = [];
        json::each_member(r) { key =>
            if key == "id" || key == "node_id" {
                kometa_ipc::ipc_set_text8(out.id, out.id_len, json::read_string(r, scratch));
            } else if key == "action" || key == "ui_action" {
                kometa_ipc::ipc_set_text8(out.action, out.action_len, json::read_string(r, scratch));
            } else if key == "value" {
                let ch = json::peek(r);
                if ch == '"' {
                    kometa_ipc::ipc_set_text16(out.value, out.value_len, json::read_string(r, scratch));
                } else if ch == 't' || ch == 'f' {
                    let b = json::read_bool(r);
                    kometa_ipc::ipc_set_text16(out.value, out.value_len, if b { "true" } else { "false" });
                } else if ch == '-' || (ch >= '0' && ch <= '9') {
                    let num_s = str(json::read_number(r));
                    kometa_ipc::ipc_set_text16(out.value, out.value_len, num_s[..]);
                } else {
                    json::skip(r);
                }
            } else {
                json::skip(r);
            }
        };
        return json::finish(r) && out.id_len > 0;
    }

    var sep: u8 = ':';
    for b in raw {
        if b == '\n' {
            sep = '\n';
            break;
        }
    }
    var p1: i64 = -1;
    var p2: i64 = -1;
    for b, i in raw {
        if b == sep {
            if p1 < 0 { p1 = i; }
            else if p2 < 0 { p2 = i; break; }
        }
    }
    if p1 < 0 {
        kometa_ipc::ipc_set_text8(out.id, out.id_len, raw);
        kometa_ipc::ipc_set_text8(out.action, out.action_len, "click");
        return out.id_len > 0;
    }
    kometa_ipc::ipc_set_text8(out.id, out.id_len, raw[..p1]);
    if p2 < 0 {
        kometa_ipc::ipc_set_text8(out.action, out.action_len, raw[(p1 + 1)..]);
    } else {
        kometa_ipc::ipc_set_text8(out.action, out.action_len, raw[(p1 + 1)..p2]);
        kometa_ipc::ipc_set_text16(out.value, out.value_len, raw[(p2 + 1)..]);
    }
    return out.id_len > 0;
}

fn sources_encode_audio_devices_json(
    selected_out_id: const u8[:],
    resolved_out_id: const u8[:],
    fallback_used:   bool,
    out:             kometa_ipc::DaemonAudioDevicesJson&,
    rev:             u64 = 0,
) -> bool {
    out = kometa_ipc::DaemonAudioDevicesJson { rev: rev, .. };
    var render_devs: kometa_audio::AudioDeviceEntry[32] = [kometa_audio::AudioDeviceEntry { .. }; 32];
    var cap_devs:    kometa_audio::AudioDeviceEntry[32] = [kometa_audio::AudioDeviceEntry { .. }; 32];
    let rn = clamp(kometa_audio::audio_enum_devices(kometa_audio::AudioDeviceFlow.Render, render_devs[..]), 0, 32);
    let cn = clamp(kometa_audio::audio_enum_devices(kometa_audio::AudioDeviceFlow.Capture, cap_devs[..]), 0, 32);

    var buf: u8[>..] = [];
    buf.push('{');
    kometa_ipc::json_kv_int(buf, false, "rev", rev as! i64);
    kometa_ipc::json_kv_str(buf, true, "selected_output_id", selected_out_id);
    kometa_ipc::json_kv_str(buf, true, "resolved_output_id", resolved_out_id);
    kometa_ipc::json_kv_bool(buf, true, "fallback_used", fallback_used);

    fn append_dev_list(key: const u8[:], devs: const kometa_audio::AudioDeviceEntry[:], count: i64, flow_s: const u8[:]) {
        buf.push(',');
        json::format_key(buf, key);
        buf.push('[');
        var item:    u8[>..] = [];
        var emitted: i64     = 0;
        for i in count {
            item.clear();
            if emitted > 0 { item.push(','); }
            item.push('{');
            kometa_ipc::json_kv_str(item, false, "id", devs[i].id_str());
            kometa_ipc::json_kv_str(item, true, "name", devs[i].name_str());
            kometa_ipc::json_kv_str(item, true, "flow", flow_s);
            kometa_ipc::json_kv_bool(item, true, "is_default", devs[i].is_default);
            item.push('}');
            if buf.len + item.len + 32 > out.data.len {
                break;
            }
            buf.append(item[..]);
            emitted += 1;
        }
        buf.push(']');
    }

    append_dev_list("output_devices", render_devs[..], rn, "render");
    append_dev_list("capture_devices", cap_devs[..], cn, "capture");
    buf.push('}');
    guard buf.len <= out.data.len else { return false; }
    kometa_ipc::ipc_set_text16(out.data, out.len, buf[..]);
    return true;
}

// Redacts saved `Secret` values and bearer/plugin tokens from child plugin log bytes into `out`.
fn sources_redact_log(
    plugin_idx:   i64,
    raw:          const u8[:],
    plugin_token: const u8[:],
    out:          u8[>..]&,
) {
    out.clear();
    let lim = min(raw.len, EXT_LOG_REDACT_CAP);
    out.append(raw[..lim]);

    fn scrub_needle(needle: const u8[:]) {
        let nlen = needle.len;
        guard nlen >= 4 else { return; }
        var repl: u8[..(EXT_LOG_REDACT_CAP + 256)] = [];
        var pos:  i64                              = 0;
        let olen = out.len;
        var matched = false;
        loop {
            if pos + nlen > olen { break; }
            if out[pos..(pos + nlen)] == needle {
                matched = true;
                if repl.len + 10 <= repl.cap {
                    repl.append("[REDACTED]");
                }
                pos += nlen;
            } else {
                if repl.len < repl.cap {
                    repl.push(out[pos]);
                }
                pos += 1;
            }
        }
        if !matched { return; }
        let rem_take = min(olen - pos, repl.cap - repl.len);
        for k in rem_take {
            repl.push(out[pos + k]);
        }
        out.clear();
        out.append(repl[..]);
    }

    scrub_needle(plugin_token);
    if plugin_idx >= 0 && plugin_idx < g_plugins.len && plugin_idx < g_plugin_cfgs.len {
        let mf .= g_plugins[plugin_idx];
        let cfg .= g_plugin_cfgs[plugin_idx];
        let sc = clamp(mf.setting_count, 0, kometa_ipc::SOURCE_MAX_SETTINGS);
        for i in sc {
            if mf.settings[i].kind == kometa_ipc::PluginSettingType.Secret && cfg.has_val[i] {
                scrub_needle(kometa_ipc::ipc_text(cfg.vals[i].str_val, cfg.vals[i].str_len));
            }
        }
    }
}

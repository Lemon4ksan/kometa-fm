// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Sources & Audio Devices drawer (`[P]`) for `kometa-tui` over `ui_kit.goose`.
namespace kometa_tui;

import std;
import json;
import loon from "../vendor/loon";
import kometa_ipc from "../ipc";

fn tui_sources_find_idx(cat: const TuiSourcesCatalog&, id: const u8[:]) -> i64 {
    guard id.len > 0 else { return -1; }
    let n = clamp(cat.count, 0, TUI_SOURCES_CAP);
    for i in n {
        if kometa_ipc::ipc_text(cat.items[i].id, cat.items[i].id_len) == id {
            return i;
        }
    }
    return -1;
}

fn tui_sources_setting_type_parse(s: const u8[:]) -> kometa_ipc::PluginSettingType {
    if s == "path" { return kometa_ipc::PluginSettingType.Path; }
    if s == "secret" { return kometa_ipc::PluginSettingType.Secret; }
    if s == "bool" { return kometa_ipc::PluginSettingType.Bool; }
    if s == "int" { return kometa_ipc::PluginSettingType.Int; }
    if s == "float" { return kometa_ipc::PluginSettingType.Float; }
    if s == "select" { return kometa_ipc::PluginSettingType.Select; }
    if s == "capture_device" { return kometa_ipc::PluginSettingType.CaptureDevice; }
    if s == "output_device" { return kometa_ipc::PluginSettingType.OutputDevice; }
    return kometa_ipc::PluginSettingType.String;
}

fn tui_sources_is_text_setting(kind: kometa_ipc::PluginSettingType) -> bool {
    return match kind {
        String, Path, Secret, Int, Float => true,
        _ => false,
    };
}

fn tui_sources_parse_policy(r: json::Reader&, out: kometa_ipc::SourcePolicy&) {
    json::each_member(r) { key =>
        if key == "allow_dvr" {
            out.allow_dvr = json::read_bool(r);
        } else if key == "allow_record" {
            out.allow_record = json::read_bool(r);
        } else if key == "allow_restream" {
            out.allow_restream = json::read_bool(r);
        } else if key == "allow_crossfade" {
            out.allow_crossfade = json::read_bool(r);
        } else if key == "require_attribution" {
            out.require_attribution = json::read_bool(r);
        } else {
            json::skip(r);
        }
    };
}

fn tui_sources_decode_item(r: json::Reader&, scratch: u8[>..]&) -> TuiSourceItem {
    var item = TuiSourceItem { .. };
    json::each_member(r) { key =>
        if key == "id" {
            kometa_ipc::ipc_set_text8(item.id[..], item.id_len, json::read_string(r, scratch));
        } else if key == "name" {
            kometa_ipc::ipc_set_text8(item.name[..], item.name_len, json::read_string(r, scratch));
        } else if key == "version" {
            kometa_ipc::ipc_set_text8(item.version[..], item.version_len, json::read_string(r, scratch));
        } else if key == "status" {
            let st = json::read_string(r, scratch);
            kometa_ipc::ipc_set_text8(item.status[..], item.status_len, st);
            item.ready = (st == "ready");
        } else if key == "diag" {
            kometa_ipc::ipc_set_text8(item.diag[..], item.diag_len, json::read_string(r, scratch));
        } else if key == "attribution_label" {
            kometa_ipc::ipc_set_text8(item.attrib_label[..], item.attrib_label_len, json::read_string(r, scratch));
        } else if key == "attribution_url" {
            kometa_ipc::ipc_set_text8(item.attrib_url[..], item.attrib_url_len, json::read_string(r, scratch));
        } else if key == "active" {
            item.active = json::read_bool(r);
        } else if key == "capabilities" {
            let pk = json::peek(r);
            if pk >= '0' && pk <= '9' {
                item.caps_mask = max(0, json::read_int(r)) as! u32;
            } else {
                json::skip(r);
            }
        } else if key == "policy" {
            tui_sources_parse_policy(r, item.policy);
        } else {
            json::skip(r);
        }
    };
    return item;
}

// Decodes `/api/v1/sources` JSON into `out`, preserving raw JSON for per-source settings forms.
//
// Example:
//   tui_sources_decode_json("{\"rev\":1,\"active\":\"soloist\",\"sources\":[...]}", cat) -> true
fn tui_sources_decode_json(raw: const u8[:], out: TuiSourcesCatalog&) -> bool {
    out = TuiSourcesCatalog { .. };
    guard raw.len > 0 && raw.len <= 16384 else { return false; }
    var committed = false;
    defer if !committed { out = TuiSourcesCatalog { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "rev" {
            out.rev = max(0, json::read_int(r)) as! u64;
        } else if key == "active" {
            kometa_ipc::ipc_set_text8(out.active_id[..], out.active_id_len, json::read_string(r, scratch));
        } else if key == "sources" {
            json::each_element(r) {
                let item = tui_sources_decode_item(r, scratch);
                if item.id_len > 0 && out.count < TUI_SOURCES_CAP {
                    out.items[out.count] = item;
                    out.count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) else { return false; }

    out.raw_json[..raw.len].copy_from(raw);
    out.raw_len = raw.len as! u16;
    out.loaded = true;
    committed = true;
    if out.count > 0 {
        let act_id = kometa_ipc::ipc_text(out.active_id[..], out.active_id_len);
        let init_id = if act_id.len > 0 {
            act_id
        } else {
            kometa_ipc::ipc_text(out.items[0].id[..], out.items[0].id_len)
        };
        let _ = tui_sources_load_form_for(out, init_id);
    }
    return true;
}

fn tui_sources_find_setting_idx(cat: const TuiSourcesCatalog&, key: const u8[:]) -> i64 {
    let n = clamp(cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    for i in n {
        if kometa_ipc::ipc_text(cat.settings[i].key, cat.settings[i].key_len) == key {
            return i;
        }
    }
    return -1;
}

fn tui_sources_parse_schema_field(r: json::Reader&, scratch: u8[>..]&) -> TuiSourceSettingVal {
    var sv = TuiSourceSettingVal { .. };
    json::each_member(r) { key =>
        if key == "key" {
            kometa_ipc::ipc_set_text8(sv.key[..], sv.key_len, json::read_string(r, scratch));
        } else if key == "label" {
            kometa_ipc::ipc_set_text8(sv.label[..], sv.label_len, json::read_string(r, scratch));
        } else if key == "type" {
            sv.kind = tui_sources_setting_type_parse(json::read_string(r, scratch));
        } else if key == "required" {
            sv.required = json::read_bool(r);
        } else if key == "placeholder" {
            kometa_ipc::ipc_set_text8(sv.placeholder[..], sv.placeholder_len, json::read_string(r, scratch));
        } else if key == "default" {
            let pk = json::peek(r);
            if pk == '"' {
                let dstr = json::read_string(r, scratch);
                if sv.kind != kometa_ipc::PluginSettingType.Secret && dstr.len > 0 {
                    kometa_ipc::ipc_set_text16(sv.value[..], sv.value_len, dstr);
                    sv.caret = sv.value_len as i64;
                    sv.bool_val = (dstr == "true" || dstr == "1");
                }
            } else if pk == 't' || pk == 'f' {
                sv.bool_val = json::read_bool(r);
                kometa_ipc::ipc_set_text16(sv.value[..], sv.value_len, if sv.bool_val { "true" } else { "false" });
            } else {
                json::skip(r);
            }
        } else if key == "options" {
            json::each_element(r) {
                let opt = json::read_string(r, scratch);
                let oc = sv.option_count as i64;
                if opt.len > 0 && oc < 16 {
                    kometa_ipc::ipc_set_text8(sv.options[oc][..], sv.option_lens[oc], opt);
                    sv.option_count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };
    if sv.kind == kometa_ipc::PluginSettingType.Secret {
        sv.value_len = 0;
        sv.caret = 0;
    } else if sv.kind == kometa_ipc::PluginSettingType.Select && sv.option_count > 0 {
        let cur_v = kometa_ipc::ipc_text(sv.value[..], sv.value_len);
        for oi in (sv.option_count as i64) {
            if kometa_ipc::ipc_text(sv.options[oi][..], sv.option_lens[oi]) == cur_v {
                sv.selected_idx = oi;
                break;
            }
        }
    }
    return sv;
}

fn tui_sources_apply_saved_map(r: json::Reader&, cat: TuiSourcesCatalog&, scratch: u8[>..]&) {
    json::each_member(r) { skey =>
        let si = tui_sources_find_setting_idx(cat, skey);
        if si < 0 {
            json::skip(r);
        } else {
            let sv .= cat.settings[si];
            let pk = json::peek(r);
            if sv.kind == kometa_ipc::PluginSettingType.Secret {
                if pk == '"' {
                    let s_masked = json::read_string(r, scratch);
                    if s_masked.len > 0 { sv.has_saved = true; }
                } else {
                    json::skip(r);
                }
                sv.value_len = 0;
                sv.caret = 0;
                sv.dirty = false;
            } else if pk == 't' || pk == 'f' {
                sv.bool_val = json::read_bool(r);
                kometa_ipc::ipc_set_text16(sv.value[..], sv.value_len, if sv.bool_val { "true" } else { "false" });
                sv.caret = sv.value_len as i64;
                sv.has_saved = true;
            } else if pk == '"' {
                let s_val = json::read_string(r, scratch);
                kometa_ipc::ipc_set_text16(sv.value[..], sv.value_len, s_val);
                sv.caret = sv.value_len as i64;
                sv.bool_val = (s_val == "true" || s_val == "1");
                sv.has_saved = s_val.len > 0;
                for oi in (sv.option_count as i64) {
                    if kometa_ipc::ipc_text(sv.options[oi][..], sv.option_lens[oi]) == s_val {
                        sv.selected_idx = oi;
                        break;
                    }
                }
            } else if pk == '-' || (pk >= '0' && pk <= '9') {
                let fv = json::read_number(r);
                var tmp: u8[>..] = [];
                if (fv as! i64 as f64) == fv {
                    format_int(tmp, fv as! i64, 10, 0, ' ');
                } else {
                    format_flt(tmp, fv, 3);
                }
                kometa_ipc::ipc_set_text16(sv.value[..], sv.value_len, tmp[..]);
                sv.caret = sv.value_len as i64;
                sv.has_saved = true;
            } else {
                json::skip(r);
            }
        }
    };
}

// Loads `settings_schema` and `saved_settings_masked` for `source_id` from cached `cat.raw_json`.
fn tui_sources_load_form_for(cat: TuiSourcesCatalog&, source_id: const u8[:]) -> bool {
    cat.setting_count = 0;
    cat.form_id_len = 0;
    guard cat.raw_len > 0 && source_id.len > 0 else { return false; }

    var r = json::reader(cat.raw_json[..cat.raw_len]);
    var scratch: u8[>..] = [];
    var matched = false;
    json::each_member(r) { key =>
        if key == "sources" {
            json::each_element(r) {
                var cur_id:   u8[..32]                = [];
                var tmp_cnt:  i64                     = 0;
                var tmp_sets: TuiSourceSettingVal[16] = [TuiSourceSettingVal { .. }; 16];
                var has_saved = false;
                json::each_member(r) { sk =>
                    if sk == "id" {
                        let idv = json::read_string(r, scratch);
                        cur_id.clear();
                        cur_id.append(idv[..min(idv.len, 32)]);
                    } else if sk == "settings_schema" {
                        json::each_element(r) {
                            let fld = tui_sources_parse_schema_field(r, scratch);
                            if fld.key_len > 0 && tmp_cnt < TUI_SOURCE_SETTINGS_CAP {
                                tmp_sets[tmp_cnt] = fld;
                                tmp_cnt += 1;
                            }
                        };
                    } else if sk == "saved_settings_masked" || sk == "saved_settings" || sk == "settings" {
                        if cur_id[..] == source_id && tmp_cnt > 0 {
                            cat.setting_count = tmp_cnt;
                            for i in tmp_cnt { cat.settings[i] = tmp_sets[i]; }
                            tui_sources_apply_saved_map(r, cat, scratch);
                            has_saved = true;
                        } else {
                            json::skip(r);
                        }
                    } else {
                        json::skip(r);
                    }
                };
                if cur_id[..] == source_id {
                    kometa_ipc::ipc_set_text8(cat.form_source_id[..], cat.form_id_len, source_id);
                    if !has_saved {
                        cat.setting_count = tmp_cnt;
                        for i in tmp_cnt { cat.settings[i] = tmp_sets[i]; }
                    }
                    matched = true;
                }
            };
        } else {
            json::skip(r);
        }
    };
    return json::finish(r) && matched;
}

fn tui_devices_read_item(r: json::Reader&, scratch: u8[>..]&) -> TuiAudioDeviceItem, u8 {
    var dev = TuiAudioDeviceItem { .. };
    var flow: u8 = 0; // 0=unknown/render, 1=capture
    json::each_member(r) { key =>
        if key == "id" {
            kometa_ipc::ipc_set_text8(dev.id[..], dev.id_len, json::read_string(r, scratch));
        } else if key == "name" {
            kometa_ipc::ipc_set_text8(dev.name[..], dev.name_len, json::read_string(r, scratch));
        } else if key == "is_default" || key == "default" {
            dev.is_default = json::read_bool(r);
        } else if key == "flow" {
            let fs = json::read_string(r, scratch);
            if fs == "capture" || fs == "input" { flow = 1; }
        } else {
            json::skip(r);
        }
    };
    return dev, flow;
}

// Decodes `/api/v1/devices` (or `/api/v1/audio/devices`) JSON into `out`.
//
// Example:
//   tui_devices_decode_json("{\"backend\":\"WASAPI\",\"output_devices\":[...],\"capture_devices\":[...]}", cat) -> true
fn tui_devices_decode_json(raw: const u8[:], out: TuiAudioDevicesCatalog&) -> bool {
    out = TuiAudioDevicesCatalog { .. };
    guard raw.len > 0 else { return false; }
    var committed = false;
    defer if !committed { out = TuiAudioDevicesCatalog { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    json::each_member(r) { key =>
        if key == "rev" {
            out.rev = max(0, json::read_int(r)) as! u64;
        } else if key == "backend" || key == "backend_name" {
            kometa_ipc::ipc_set_text8(out.backend_name[..], out.backend_name_len, json::read_string(r, scratch));
        } else if key == "backend_idx" {
            out.backend_idx = clamp(json::read_int(r), 0, 255) as! u8;
        } else if key == "active_output_id" || key == "active_out_id" || key == "output_device_id" || key == "active_output" {
            kometa_ipc::ipc_set_text8(out.active_out_id[..], out.active_out_len, json::read_string(r, scratch));
        } else if key == "active_capture_id" || key == "active_cap_id" || key == "capture_device_id" {
            kometa_ipc::ipc_set_text8(out.active_cap_id[..], out.active_cap_len, json::read_string(r, scratch));
        } else if key == "output_devices" || key == "render_devices" || key == "outputs" {
            json::each_element(r) {
                let d, _ = tui_devices_read_item(r, scratch);
                if (d.id_len > 0 || d.name_len > 0) && out.out_count < TUI_AUDIO_DEVS_CAP {
                    out.out_devs[out.out_count] = d;
                    out.out_count += 1;
                }
            };
        } else if key == "capture_devices" || key == "inputs" {
            json::each_element(r) {
                let d, _ = tui_devices_read_item(r, scratch);
                if (d.id_len > 0 || d.name_len > 0) && out.cap_count < TUI_AUDIO_DEVS_CAP {
                    out.cap_devs[out.cap_count] = d;
                    out.cap_count += 1;
                }
            };
        } else if key == "devices" {
            json::each_element(r) {
                let d, fl = tui_devices_read_item(r, scratch);
                if d.id_len > 0 || d.name_len > 0 {
                    if fl == 1 && out.cap_count < TUI_AUDIO_DEVS_CAP {
                        out.cap_devs[out.cap_count] = d;
                        out.cap_count += 1;
                    } else if fl == 0 && out.out_count < TUI_AUDIO_DEVS_CAP {
                        out.out_devs[out.out_count] = d;
                        out.out_count += 1;
                    }
                }
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) else { return false; }
    out.loaded = true;
    committed = true;
    return true;
}

fn tui_sources_selected_id(m: const TuiModel&) -> const u8[:] {
    let n = clamp(m.sources_cat.count, 0, TUI_SOURCES_CAP);
    guard n > 0 else { return ""; }
    let idx = clamp(m.sources_sel, 0, n - 1);
    return kometa_ipc::ipc_text(m.sources_cat.items[idx].id[..], m.sources_cat.items[idx].id_len);
}

fn tui_sources_sync_selection(m: TuiModel&) {
    let n = clamp(m.sources_cat.count, 0, TUI_SOURCES_CAP);
    if n > 0 {
        m.sources_sel = clamp(m.sources_sel, 0, n - 1);
        let sel_id = tui_sources_selected_id(m);
        let cur_form = kometa_ipc::ipc_text(m.sources_cat.form_source_id[..], m.sources_cat.form_id_len);
        if sel_id.len > 0 && sel_id != cur_form {
            let _ = tui_sources_load_form_for(m.sources_cat, sel_id);
            m.sources_setting_sel = 0;
            m.sources_setting_off = 0;
            m.sources_cfg_editing = false;
        }
    } else {
        m.sources_sel = 0;
        m.sources_cat.setting_count = 0;
        m.sources_cat.form_id_len = 0;
    }

    let oc = clamp(m.audio_devs.out_count, 0, TUI_AUDIO_DEVS_CAP);
    m.sources_dev_sel = if oc > 0 { clamp(m.sources_dev_sel, 0, oc - 1) } else { 0 };
    let active_out = kometa_ipc::ipc_text(m.audio_devs.active_out_id[..], m.audio_devs.active_out_len);
    if active_out.len > 0 {
        for i in oc {
            if kometa_ipc::ipc_text(m.audio_devs.out_devs[i].id[..], m.audio_devs.out_devs[i].id_len) == active_out {
                m.sources_dev_sel = i;
                break;
            }
        }
    }

    let cc = clamp(m.audio_devs.cap_count, 0, TUI_AUDIO_DEVS_CAP);
    m.sources_cap_sel = if cc > 0 { clamp(m.sources_cap_sel, 0, cc - 1) } else { 0 };
    let active_cap = kometa_ipc::ipc_text(m.audio_devs.active_cap_id[..], m.audio_devs.active_cap_len);
    if active_cap.len > 0 {
        for i in cc {
            if kometa_ipc::ipc_text(m.audio_devs.cap_devs[i].id[..], m.audio_devs.cap_devs[i].id_len) == active_cap {
                m.sources_cap_sel = i;
                break;
            }
        }
    }
}

fn tui_sources_refresh_remote(m: TuiModel&) {
    guard !m.offline_mode && m.port > 0 else { return; }
    if m.api_token_len == 0 {
        let _ = tui_sync_daemon_token(m, kometa_ipc::ipc_text(m.data_dir[..], m.data_dir_len));
    }
    var src_raw: u8[>..] = [];
    if tui_http_get_sources(m.port, src_raw) {
        let prev_sel = tui_sources_selected_id(m);
        var next_cat = TuiSourcesCatalog { .. };
        if tui_sources_decode_json(src_raw[..], next_cat) {
            m.sources_cat = next_cat;
            let idx = tui_sources_find_idx(m.sources_cat, prev_sel);
            if idx >= 0 { m.sources_sel = idx; }
        }
    }
    var dev_raw: u8[>..] = [];
    if tui_http_get_devices(m.port, dev_raw) {
        var next_devs = TuiAudioDevicesCatalog { .. };
        if tui_devices_decode_json(dev_raw[..], next_devs) {
            m.audio_devs = next_devs;
        }
    }
    tui_sources_sync_selection(m);
}

// Opens the `[P] Sources & Audio` drawer and refreshes sources/devices when online.
fn tui_open_sources_drawer(m: TuiModel&, focus: SourcesDrawerFocus = SourcesDrawerFocus.SourcesList) {
    m.show_sources_drawer = true;
    m.sources_focus = focus;
    m.sources_cfg_editing = false;
    m.show_help = false;
    m.show_welcome = false;
    m.show_vis_picker = false;
    m.show_dsp_modal = false;
    tui_sources_refresh_remote(m);
    if m.sources_cat.count > 0 {
        let act_id = kometa_ipc::ipc_text(m.sources_cat.active_id[..], m.sources_cat.active_id_len);
        let aidx = tui_sources_find_idx(m.sources_cat, act_id);
        if aidx >= 0 { m.sources_sel = aidx; }
    }
    tui_sources_sync_selection(m);
}

fn tui_sources_parse_i64(s: const u8[:]) -> i64, bool {
    guard s.len > 0 else { return 0, false; }
    var neg = false;
    var i: i64 = 0;
    if s[0] == '-' {
        neg = true;
        i = 1;
    } else if s[0] == '+' {
        i = 1;
    }
    guard i < s.len else { return 0, false; }
    var v: i64 = 0;
    while i < s.len {
        let b = s[i];
        guard b >= '0' && b <= '9' else { return 0, false; }
        guard v <= 900000000000000000 else { return 0, false; }
        v = v * 10 + (b - '0');
        i += 1;
    }
    return if neg { -v } else { v }, true;
}

// Serializes the active source's `settings_schema` form into `{"id":...,"settings":{...}}`.
// Untouched secret fields (`value_len == 0`) are omitted so existing daemon secrets stay intact.
fn tui_sources_build_config_json(m: const TuiModel&, out_json: u8[>..]&) -> bool {
    out_json.clear();
    let src_id = tui_sources_selected_id(m);
    guard src_id.len > 0 else { return false; }

    out_json.append("{\"id\":");
    json::format_string(out_json, src_id);
    out_json.append(",\"settings\":{");
    var first = true;
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    for i in sc {
        let sv .= m.sources_cat.settings[i];
        let skey = kometa_ipc::ipc_text(sv.key[..], sv.key_len);
        guard skey.len > 0 else { continue; }
        if sv.kind == kometa_ipc::PluginSettingType.Secret && sv.value_len == 0 {
            continue;
        }
        if !first { out_json.push(','); }
        first = false;
        json::format_string(out_json, skey);
        out_json.push(':');

        let sval = kometa_ipc::ipc_text(sv.value[..], sv.value_len);
        match sv.kind {
            Bool => {
                json::format_bool(out_json, sv.bool_val);
            },
            Int => {
                let iv, ok_i = tui_sources_parse_i64(sval);
                if ok_i {
                    format_int(out_json, iv, 10, 0, ' ');
                } else {
                    json::format_string(out_json, sval);
                }
            },
            Float => {
                let fv, ok_f = ui_parse_f64(sval);
                if ok_f {
                    format_flt(out_json, fv, 4);
                } else {
                    json::format_string(out_json, sval);
                }
            },
            Select => {
                let oc = sv.option_count as i64;
                let opt_v = if oc > 0 {
                    let oi = clamp(sv.selected_idx, 0, oc - 1);
                    kometa_ipc::ipc_text(sv.options[oi][..], sv.option_lens[oi])
                } else {
                    sval
                };
                json::format_string(out_json, opt_v);
            },
            CaptureDevice => {
                let cap_v = if sval.len > 0 {
                    sval
                } else {
                    kometa_ipc::ipc_text(m.audio_devs.active_cap_id[..], m.audio_devs.active_cap_len)
                };
                json::format_string(out_json, cap_v);
            },
            OutputDevice => {
                let out_v = if sval.len > 0 {
                    sval
                } else {
                    kometa_ipc::ipc_text(m.audio_devs.active_out_id[..], m.audio_devs.active_out_len)
                };
                json::format_string(out_json, out_v);
            },
            _ => {
                json::format_string(out_json, sval);
            },
        }
    }
    out_json.append("}}");
    return true;
}

fn tui_sources_submit_config(m: TuiModel&) -> bool {
    let src_id = tui_sources_selected_id(m);
    guard src_id.len > 0 else { return false; }
    var body: u8[>..] = [];
    guard tui_sources_build_config_json(m, body) else { return false; }
    let take = min(body.len, 1024);
    m.last_config_json[..take].copy_from(body[..take]);
    m.last_config_len = take as! u16;

    if !m.offline_mode && m.port > 0 {
        if m.api_token_len == 0 {
            let _ = tui_sync_daemon_token(m, kometa_ipc::ipc_text(m.data_dir[..], m.data_dir_len));
        }
        let tok = kometa_ipc::ipc_text(m.api_token[..], m.api_token_len);
        guard tui_http_post_source_config(m.port, src_id, body[..], tok) else {
            model_set_status(m, "Failed to save source config");
            return false;
        }
        tui_sources_refresh_remote(m);
    }
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    for i in sc {
        let sv .= m.sources_cat.settings[i];
        if sv.kind == kometa_ipc::PluginSettingType.Secret && sv.value_len > 0 {
            sv.has_saved = true;
            sv.value_len = 0;
            sv.caret = 0;
        }
        sv.dirty = false;
    }
    m.sources_cfg_editing = false;
    model_set_status(m, str("Saved config: ", src_id));
    return true;
}

fn tui_sources_activate_selected(m: TuiModel&) {
    let src_id = tui_sources_selected_id(m);
    guard src_id.len > 0 else { return; }
    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SourceActivate, .. };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, src_id);
    tui_emit(m, cmd);
    if m.offline_mode {
        kometa_ipc::ipc_set_text8(m.sources_cat.active_id[..], m.sources_cat.active_id_len, src_id);
        let n = clamp(m.sources_cat.count, 0, TUI_SOURCES_CAP);
        for i in n {
            m.sources_cat.items[i].active = (i == m.sources_sel);
        }
    }
    model_set_status(m, str("Source activate: ", src_id));
}

fn tui_sources_stop_active(m: TuiModel&) {
    let act_id = kometa_ipc::ipc_text(m.sources_cat.active_id[..], m.sources_cat.active_id_len);
    let target = if act_id.len > 0 { act_id } else { tui_sources_selected_id(m) };
    if !m.offline_mode && m.port > 0 {
        if m.api_token_len == 0 {
            let _ = tui_sync_daemon_token(m, kometa_ipc::ipc_text(m.data_dir[..], m.data_dir_len));
        }
        let tok = kometa_ipc::ipc_text(m.api_token[..], m.api_token_len);
        let _ = tui_http_post_source_stop(m.port, target, tok);
    } else {
        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SourceDeactivate, .. };
        if target.len > 0 { kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, target); }
        tui_emit(m, cmd);
        m.sources_cat.active_id_len = 0;
        let n = clamp(m.sources_cat.count, 0, TUI_SOURCES_CAP);
        for i in n { m.sources_cat.items[i].active = false; }
    }
    model_set_status(m, "Stopped external source");
}

fn tui_sources_step_output_device(m: TuiModel&, delta: i64) {
    let oc = clamp(m.audio_devs.out_count, 0, TUI_AUDIO_DEVS_CAP);
    guard oc > 0 else {
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RefreshAudioDevices, .. });
        return;
    }
    let next_i = ((m.sources_dev_sel + delta) % oc + oc) % oc;
    m.sources_dev_sel = next_i;
    let dev .= m.audio_devs.out_devs[next_i];
    let did = kometa_ipc::ipc_text(dev.id[..], dev.id_len);
    let dnm = kometa_ipc::ipc_text(dev.name[..], dev.name_len);
    kometa_ipc::ipc_set_text8(m.audio_devs.active_out_id[..], m.audio_devs.active_out_len, did);
    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetOutputDevice, .. };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, did);
    tui_emit(m, cmd);
    model_set_status(m, str("Output: ", if dnm.len > 0 { dnm } else { did }));
}

fn tui_sources_step_capture_device(m: TuiModel&, delta: i64) {
    let cc = clamp(m.audio_devs.cap_count, 0, TUI_AUDIO_DEVS_CAP);
    guard cc > 0 else { return; }
    let next_i = ((m.sources_cap_sel + delta) % cc + cc) % cc;
    m.sources_cap_sel = next_i;
    let dev .= m.audio_devs.cap_devs[next_i];
    let did = kometa_ipc::ipc_text(dev.id[..], dev.id_len);
    let dnm = kometa_ipc::ipc_text(dev.name[..], dev.name_len);
    kometa_ipc::ipc_set_text8(m.audio_devs.active_cap_id[..], m.audio_devs.active_cap_len, did);
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    for i in sc {
        if m.sources_cat.settings[i].kind == kometa_ipc::PluginSettingType.CaptureDevice {
            kometa_ipc::ipc_set_text16(m.sources_cat.settings[i].value[..], m.sources_cat.settings[i].value_len, did);
            m.sources_cat.settings[i].dirty = true;
        }
    }
    model_set_status(m, str("Capture: ", if dnm.len > 0 { dnm } else { did }));
}

fn tui_sources_dispatch_ui_action(m: TuiModel&, act: const UiActionPayload&) -> bool {
    guard act.triggered else { return false; }
    let hmsg = act.to_host_msg();
    var body: u8[>..] = [];
    guard kometa_ipc::host_ui_action_to_json(hmsg, body) else { return false; }
    let take = min(body.len, 512);
    m.last_ui_action_json[..take].copy_from(body[..take]);
    m.last_ui_action_len = take as! u16;

    let ui_id = kometa_ipc::ipc_text(m.plugin_ui.id[..], m.plugin_ui.id_len);
    let src_id = if ui_id.len > 0 { ui_id } else { tui_sources_selected_id(m) };
    if !m.offline_mode && m.port > 0 && src_id.len > 0 {
        if m.api_token_len == 0 {
            let _ = tui_sync_daemon_token(m, kometa_ipc::ipc_text(m.data_dir[..], m.data_dir_len));
        }
        let tok = kometa_ipc::ipc_text(m.api_token[..], m.api_token_len);
        if tui_http_post_source_action(m.port, src_id, body[..], tok) {
            return true;
        }
    }
    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SourceUiAction, .. };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, body[..]);
    tui_emit(m, cmd);
    return true;
}

fn tui_sources_device_label(devs: const TuiAudioDeviceItem[:], count: i64, sel: i64, fallback_id: const u8[:]) -> const u8[:] {
    let n = clamp(count, 0, TUI_AUDIO_DEVS_CAP);
    if n > 0 {
        let idx = clamp(sel, 0, n - 1);
        let nm = kometa_ipc::ipc_text(devs[idx].name[..], devs[idx].name_len);
        if nm.len > 0 { return nm; }
        let did = kometa_ipc::ipc_text(devs[idx].id[..], devs[idx].id_len);
        if did.len > 0 { return did; }
    }
    return if fallback_id.len > 0 { fallback_id } else { "Default" };
}

fn tui_sources_has_capture_setting(m: const TuiModel&) -> bool {
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    for i in sc {
        if m.sources_cat.settings[i].kind == kometa_ipc::PluginSettingType.CaptureDevice {
            return true;
        }
    }
    return false;
}

fn tui_sources_draw_left_pane(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    guard area.width >= 16 && area.height >= 8 else { return; }
    var y = area.y;
    let max_y = area.y + area.height;

    let dev_foc = m.sources_focus == SourcesDrawerFocus.DevicesList;
    ui_divider(
        frame, loon::Rect { area.x, y, area.width, 1 }, "Audio Devices",
        if dev_foc { UiDividerTone.Focused } else { UiDividerTone.Surface },
    );
    y += 1;

    let has_cap_cfg = tui_sources_has_capture_setting(m);
    let out_sel_idx = if has_cap_cfg { 0 } else { m.sources_drawer_tab };
    let out_lbl = tui_sources_device_label(
        m.audio_devs.out_devs[..], m.audio_devs.out_count, m.sources_dev_sel,
        kometa_ipc::ipc_text(m.audio_devs.active_out_id[..], m.audio_devs.active_out_len),
    );
    let _ = ui_select(
        frame, loon::Rect { area.x, y, area.width, 1 }, "src_out_dev", "Output",
        out_lbl, g_ui_hits, dev_foc && out_sel_idx == 0, false, "accent", 0,
    );
    y += 1;

    if !has_cap_cfg && y < max_y {
        let cap_lbl = tui_sources_device_label(
            m.audio_devs.cap_devs[..], m.audio_devs.cap_count, m.sources_cap_sel,
            kometa_ipc::ipc_text(m.audio_devs.active_cap_id[..], m.audio_devs.active_cap_len),
        );
        let _ = ui_select(
            frame, loon::Rect { area.x, y, area.width, 1 }, "src_cap_dev", "Capture",
            cap_lbl, g_ui_hits, dev_foc && m.sources_drawer_tab == 1, false, "accent", 1,
        );
        y += 1;
    }

    if y < max_y {
        let bk = if m.audio_devs.backend_name_len > 0 {
            kometa_ipc::ipc_text(m.audio_devs.backend_name[..], m.audio_devs.backend_name_len)
        } else {
            "Auto"
        };
        ui_kv_row(frame, loon::Rect { area.x, y, area.width, 1 }, "Backend", bk, 9, "dim", true);
        y += 1;
    }

    let src_foc = m.sources_focus == SourcesDrawerFocus.SourcesList;
    if y < max_y {
        ui_divider(
            frame, loon::Rect { area.x, y, area.width, 1 }, "Installed Sources",
            if src_foc { UiDividerTone.Focused } else { UiDividerTone.Surface },
        );
        y += 1;
    }

    let reserve_bot: i32 = if area.height >= 16 { 4 } else { 2 };
    let list_h_i32 = max(1, max_y - y - reserve_bot);
    let list_h: i64 = list_h_i32;
    let src_n = clamp(m.sources_cat.count, 0, TUI_SOURCES_CAP);
    if src_n == 0 {
        loon::text(frame, loon::Rect { area.x, y, area.width, 1 }, area.x, y, "(no source plugins)", g_ui_styles.surface_dim);
        y += 1;
    } else {
        let off = clamp(m.sources_sel - list_h / 2, 0, max(0, src_n - list_h));
        for vr in min(list_h, src_n - off) {
            let idx = off + vr;
            let it .= m.sources_cat.items[idx];
            let is_sel = idx == m.sources_sel;
            let nm = if it.name_len > 0 {
                kometa_ipc::ipc_text(it.name[..], it.name_len)
            } else {
                kometa_ipc::ipc_text(it.id[..], it.id_len)
            };
            let st_txt = if it.active {
                "ACTIVE"
            } else if it.status_len > 0 {
                kometa_ipc::ipc_text(it.status[..], it.status_len)
            } else {
                "ready"
            };
            let prefix = if is_sel && src_foc {
                if it.active { ">*" } else { "> " }
            } else if it.active {
                " *"
            } else {
                "  "
            };
            var row_s: u8[..128] = [];
            row_s.append(prefix);
            row_s.append(nm[..min(nm.len, 32)]);
            row_s.append(" [");
            row_s.append(st_txt[..min(st_txt.len, 16)]);
            row_s.push(']');
            var fit: u8[..128] = [];
            tui_utf8_truncate_dots(row_s[..], area.width, fit);
            let rr = loon::Rect { area.x, y, area.width, 1 };
            let r_st = if is_sel && src_foc {
                g_ui_styles.sel_row
            } else if it.active {
                g_ui_styles.surface_ok
            } else {
                g_ui_styles.surface
            };
            loon::fill(frame, rr, r_st);
            loon::text(frame, rr, rr.x, rr.y, fit[..], r_st);
            var hit_id: u8[..32] = [];
            hit_id.append("src_item:");
            format_uint(hit_id, idx as u64, 10, 0, ' ');
            let _ = g_ui_hits.add(rr, hit_id[..], UiHitRole.MenuRow, 0, idx as! i32, true);
            y += 1;
        }
    }

    var bot_y = max(y, max_y - reserve_bot);
    if bot_y < max_y && src_n > 0 {
        let cur .= m.sources_cat.items[clamp(m.sources_sel, 0, src_n - 1)];
        var p_buf: u8[..96] = [];
        p_buf.append(if cur.policy.allow_dvr { "DVR:ON " } else { "DVR:OFF " });
        p_buf.append(if cur.policy.allow_record { "REC:ON " } else { "REC:OFF " });
        p_buf.append(if cur.policy.allow_crossfade { "XF:ON" } else { "XF:OFF" });
        let attr = if cur.attrib_label_len > 0 { kometa_ipc::ipc_text(cur.attrib_label[..], cur.attrib_label_len) } else { "" };
        if bot_y + 1 < max_y && attr.len > 0 {
            ui_kv_row(frame, loon::Rect { area.x, bot_y, area.width, 1 }, "Attrib", attr, 8, "ok", true);
            bot_y += 1;
        }
        if bot_y + 1 < max_y {
            ui_kv_row(frame, loon::Rect { area.x, bot_y, area.width, 1 }, "Policy", p_buf[..], 8, "warn", true);
            bot_y += 1;
        }
    }
    if max_y > y {
        let ay = max_y - 1;
        let sel_active = src_n > 0 && m.sources_cat.items[clamp(m.sources_sel, 0, src_n - 1)].active;
        var ax = area.x;
        let b1 = ui_button(
            frame, loon::Rect { ax, ay, max(0, area.x + area.width - ax), 1 },
            "src_activate", "Activate", g_ui_hits, false, false, src_n == 0 || sel_active, "ok",
        );
        ax = b1.x + b1.width + 1;
        if ax + 6 <= area.x + area.width {
            let b2 = ui_button(
                frame, loon::Rect { ax, ay, max(0, area.x + area.width - ax), 1 },
                "src_stop", "Stop", g_ui_hits, false, false, !(m.snap.ext_active || sel_active), "warn",
            );
            ax = b2.x + b2.width + 1;
        }
        if ax + 9 <= area.x + area.width {
            let _ = ui_button(
                frame, loon::Rect { ax, ay, max(0, area.x + area.width - ax), 1 },
                "src_refresh", "Refresh", g_ui_hits, false, false, false, "accent",
            );
        }
    }
}

fn tui_sources_find_dev_name(devs: const TuiAudioDeviceItem[:], count: i64, id: const u8[:]) -> const u8[:] {
    guard id.len > 0 else { return "Default"; }
    let n = clamp(count, 0, TUI_AUDIO_DEVS_CAP);
    for i in n {
        if kometa_ipc::ipc_text(devs[i].id[..], devs[i].id_len) == id {
            let nm = kometa_ipc::ipc_text(devs[i].name[..], devs[i].name_len);
            if nm.len > 0 { return nm; }
        }
    }
    return id;
}

fn tui_sources_draw_right_pane(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    guard area.width >= 16 && area.height >= 6 else { return; }
    let has_ui = m.plugin_ui.len > 0;
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);

    var cfg_h = area.height;
    var ui_h: i32 = 0;
    if has_ui {
        cfg_h = if sc > 0 { clamp(sc as i32 + 3, 5, max(5, (area.height * 55) / 100)) } else { 4 };
        ui_h = max(0, area.height - cfg_h);
    }

    let cfg_r = loon::Rect { area.x, area.y, area.width, cfg_h };
    let sel_id = tui_sources_selected_id(m);
    var hdr: u8[..80] = [];
    hdr.append("Settings");
    if sel_id.len > 0 {
        hdr.append(": ");
        hdr.append(sel_id[..min(sel_id.len, 32)]);
    }
    let set_foc = m.sources_focus == SourcesDrawerFocus.SettingsPane;
    ui_divider(
        frame, loon::Rect { cfg_r.x, cfg_r.y, cfg_r.width, 1 }, hdr[..],
        if set_foc { UiDividerTone.Focused } else { UiDividerTone.Surface },
    );
    let form_y0 = cfg_r.y + 1;
    let form_rows = max(1, cfg_r.height - 2);
    if sc == 0 {
        loon::text(frame, loon::Rect { cfg_r.x, form_y0, cfg_r.width, 1 }, cfg_r.x, form_y0, "No configurable fields.", g_ui_styles.surface_dim);
    } else {
        m.sources_setting_sel = clamp(m.sources_setting_sel, 0, sc - 1);
        if m.sources_setting_sel < m.sources_setting_off { m.sources_setting_off = m.sources_setting_sel; }
        if m.sources_setting_sel >= m.sources_setting_off + form_rows {
            m.sources_setting_off = m.sources_setting_sel - form_rows + 1;
        }
        m.sources_setting_off = clamp(m.sources_setting_off, 0, max(0, sc - form_rows));

        for vr in min(form_rows as i64, sc - m.sources_setting_off) {
            let idx = m.sources_setting_off + vr;
            let sv .= m.sources_cat.settings[idx];
            let ry = form_y0 + (vr as i32);
            let row_r = loon::Rect { cfg_r.x, ry, cfg_r.width, 1 };
            let is_foc = set_foc && idx == m.sources_setting_sel;
            let lbl = if sv.label_len > 0 {
                kometa_ipc::ipc_text(sv.label[..], sv.label_len)
            } else {
                kometa_ipc::ipc_text(sv.key[..], sv.key_len)
            };
            let ph = kometa_ipc::ipc_text(sv.placeholder[..], sv.placeholder_len);
            let sval = kometa_ipc::ipc_text(sv.value[..], sv.value_len);
            var cid: u8[..24] = [];
            cid.append("src_cfg:");
            format_uint(cid, idx as u64, 10, 0, ' ');

            match sv.kind {
                Secret => {
                    let sph = if sv.has_saved { "**** (saved)" } else { ph };
                    let _ = ui_secret_input_value(
                        frame, row_r, cid[..], sval, sv.caret, is_foc, g_ui_hits,
                        sph, lbl, sv.has_saved, false, idx as! i32,
                    );
                },
                Bool => {
                    let _ = ui_toggle(
                        frame, row_r, cid[..], lbl, sv.bool_val, g_ui_hits,
                        is_foc, false, idx as! i32, 0,
                    );
                },
                Select => {
                    let oc = sv.option_count as i64;
                    let cur_opt = if oc > 0 {
                        let oi = clamp(sv.selected_idx, 0, oc - 1);
                        kometa_ipc::ipc_text(sv.options[oi][..], sv.option_lens[oi])
                    } else {
                        sval
                    };
                    let _ = ui_select(
                        frame, row_r, cid[..], lbl, cur_opt, g_ui_hits,
                        is_foc, false, "accent", idx as! i32,
                    );
                },
                CaptureDevice => {
                    let cap_id = if sval.len > 0 {
                        sval
                    } else {
                        kometa_ipc::ipc_text(m.audio_devs.active_cap_id[..], m.audio_devs.active_cap_len)
                    };
                    let cname = tui_sources_find_dev_name(m.audio_devs.cap_devs[..], m.audio_devs.cap_count, cap_id);
                    let _ = ui_select(
                        frame, row_r, cid[..], lbl, cname, g_ui_hits,
                        is_foc, false, "accent", idx as! i32,
                    );
                },
                OutputDevice => {
                    let out_id = if sval.len > 0 {
                        sval
                    } else {
                        kometa_ipc::ipc_text(m.audio_devs.active_out_id[..], m.audio_devs.active_out_len)
                    };
                    let oname = tui_sources_find_dev_name(m.audio_devs.out_devs[..], m.audio_devs.out_count, out_id);
                    let _ = ui_select(
                        frame, row_r, cid[..], lbl, oname, g_ui_hits,
                        is_foc, false, "accent", idx as! i32,
                    );
                },
                _ => {
                    let _ = ui_text_input_value(
                        frame, row_r, cid[..], sval, sv.caret, is_foc, g_ui_hits,
                        ph, lbl, false, idx as! i32,
                    );
                },
            }
        }
    }

    if cfg_r.height >= 2 {
        let by = cfg_r.y + cfg_r.height - 1;
        let _ = ui_button(
            frame, loon::Rect { cfg_r.x, by, cfg_r.width, 1 }, "src_save_cfg",
            "Save & Apply", g_ui_hits, false, false, sc == 0, "ok",
        );
    }

    if ui_h >= 3 {
        let ui_r = loon::Rect { area.x, area.y + cfg_h, area.width, ui_h };
        let ui_foc = m.sources_focus == SourcesDrawerFocus.PluginUiPane;
        ui_divider(
            frame, loon::Rect { ui_r.x, ui_r.y, ui_r.width, 1 }, "Plugin Live UI",
            if ui_foc { UiDividerTone.Focused } else { UiDividerTone.Surface },
        );
        let body_r = loon::Rect { ui_r.x, ui_r.y + 1, ui_r.width, ui_r.height - 1 };
        let ui_raw = kometa_ipc::ipc_text(m.plugin_ui.data[..], m.plugin_ui.len);
        m.plugin_ui_state.pane_focused = ui_foc;
        if !ui_render_ui_json(frame, body_r, ui_raw, m.plugin_ui_state, g_ui_hits, g_cover_cache, g_cover_surface, true) {
            loon::text(frame, body_r, body_r.x, body_r.y, "Plugin UI unavailable", g_ui_styles.surface_dim);
        }
    }
}

// Renders the Sources & Audio Devices modal drawer into `area`.
fn tui_draw_sources_drawer(frame: loon::Frame&, area: loon::Rect, m: TuiModel&) {
    let want_w = min(area.width - 4, 102);
    let want_h = min(area.height - 2, 27);
    guard want_w >= 44 && want_h >= 12 else { return; }

    let lay = ui_modal(
        frame, area, " Sources & Audio Devices ", want_w, want_h, g_ui_hits,
        " s Stop Source | r Refresh | Ctrl+S Save Config ", "src_close",
    );
    m.sources_modal_rect = lay.outer;
    let box = lay.inner;
    guard box.width >= 32 && box.height >= 8 else { return; }

    let left_w = clamp((box.width * 42) / 100, 22, max(22, box.width - 20));
    let right_w = max(16, box.width - left_w - 3);
    let left_r = loon::Rect { box.x, box.y, left_w, box.height };
    let div_x = box.x + left_w + 1;
    let right_r = loon::Rect { div_x + 2, box.y, right_w, box.height };

    tui_sources_draw_left_pane(frame, left_r, m);
    for dy in box.height {
        loon::text(frame, box, div_x, box.y + dy, "│", g_ui_styles.surface_dim);
    }
    tui_sources_draw_right_pane(frame, right_r, m);
}

fn tui_sources_cycle_setting_select(m: TuiModel&, si: i64, delta: i64) {
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    guard si >= 0 && si < sc else { return; }
    let sv .= m.sources_cat.settings[si];
    if sv.kind == kometa_ipc::PluginSettingType.Select {
        let oc = sv.option_count as i64;
        guard oc > 0 else { return; }
        sv.selected_idx = ((sv.selected_idx + delta) % oc + oc) % oc;
        let opt = kometa_ipc::ipc_text(sv.options[sv.selected_idx][..], sv.option_lens[sv.selected_idx]);
        kometa_ipc::ipc_set_text16(sv.value[..], sv.value_len, opt);
        sv.dirty = true;
    } else if sv.kind == kometa_ipc::PluginSettingType.CaptureDevice {
        tui_sources_step_capture_device(m, delta);
    } else if sv.kind == kometa_ipc::PluginSettingType.OutputDevice {
        let oc = clamp(m.audio_devs.out_count, 0, TUI_AUDIO_DEVS_CAP);
        guard oc > 0 else { return; }
        tui_sources_step_output_device(m, delta);
        let did = kometa_ipc::ipc_text(m.audio_devs.active_out_id[..], m.audio_devs.active_out_len);
        kometa_ipc::ipc_set_text16(sv.value[..], sv.value_len, did);
        sv.dirty = true;
    }
}

fn tui_sources_plugin_ui_input_focused(m: const TuiModel&) -> bool {
    guard m.show_sources_drawer && m.sources_focus == SourcesDrawerFocus.PluginUiPane && m.plugin_ui.len > 0 else {
        return false;
    }
    let fid = m.plugin_ui_state.focused_id();
    guard fid.len > 0 else { return false; }
    var tree = kometa_ipc::UiTree { .. };
    var pid: u8[..64] = [];
    var rev: u64      = 0;
    guard ui_parse_json_tree(kometa_ipc::ipc_text(m.plugin_ui.data[..], m.plugin_ui.len), tree, pid, rev) else {
        return false;
    }
    let idx = ui_find_node_by_id(tree, fid);
    return idx >= 0 && tree.nodes[idx].kind == kometa_ipc::UiNodeKind.Input && !tree.nodes[idx].disabled;
}

// Returns `true` when a Sources Drawer text/secret field or declarative `Input` node is actively capturing typing.
fn tui_sources_is_typing(m: const TuiModel&) -> bool {
    guard m.show_sources_drawer else { return false; }
    if m.sources_cfg_editing { return true; }
    return tui_sources_plugin_ui_input_focused(m);
}

fn tui_sources_advance_pane(m: TuiModel&, reverse: bool) {
    m.sources_cfg_editing = false;
    let has_ui = m.plugin_ui.len > 0;
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    if !reverse {
        m.sources_focus = match m.sources_focus {
            DevicesList => SourcesDrawerFocus.SourcesList,
            SourcesList => if sc > 0 { SourcesDrawerFocus.SettingsPane } else if has_ui { SourcesDrawerFocus.PluginUiPane } else { SourcesDrawerFocus.DevicesList },
            SettingsPane => if has_ui { SourcesDrawerFocus.PluginUiPane } else { SourcesDrawerFocus.DevicesList },
            PluginUiPane => SourcesDrawerFocus.DevicesList,
        };
    } else {
        m.sources_focus = match m.sources_focus {
            DevicesList => if has_ui { SourcesDrawerFocus.PluginUiPane } else if sc > 0 { SourcesDrawerFocus.SettingsPane } else { SourcesDrawerFocus.SourcesList },
            SourcesList => SourcesDrawerFocus.DevicesList,
            SettingsPane => SourcesDrawerFocus.SourcesList,
            PluginUiPane => if sc > 0 { SourcesDrawerFocus.SettingsPane } else { SourcesDrawerFocus.SourcesList },
        };
    }
}

fn tui_sources_handle_key(
    m:       TuiModel&,
    event:   loon_terminal::Event,
    payload: const u8[:],
    key:     loon_terminal::Key,
) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);

    if m.sources_cfg_editing && m.sources_focus == SourcesDrawerFocus.SettingsPane && sc > 0 {
        let si = clamp(m.sources_setting_sel, 0, sc - 1);
        let sv .= m.sources_cat.settings[si];
        if key.code == loon_terminal::KeyCode.Escape {
            m.sources_cfg_editing = false;
            return loon_terminal::LoopAction.Draw;
        }
        if key.code == loon_terminal::KeyCode.Tab {
            m.sources_cfg_editing = false;
            let d: i64 = if key.modifiers.shift { -1 } else { 1 };
            if si + d >= 0 && si + d < sc {
                m.sources_setting_sel = si + d;
            } else {
                tui_sources_advance_pane(m, key.modifiers.shift);
            }
            return loon_terminal::LoopAction.Draw;
        }
        if key.code == loon_terminal::KeyCode.Enter {
            m.sources_cfg_editing = false;
            return loon_terminal::LoopAction.Draw;
        }
        if ui_buf_edit_handle(sv.value, sv.value_len, sv.caret, event, payload) {
            sv.dirty = true;
            return loon_terminal::LoopAction.Draw;
        }
        return loon_terminal::LoopAction.Wait;
    }

    if key.code == loon_terminal::KeyCode.Escape {
        m.show_sources_drawer = false;
        m.sources_cfg_editing = false;
        return loon_terminal::LoopAction.Draw;
    }
    if m.sources_focus == SourcesDrawerFocus.PluginUiPane && m.plugin_ui.len > 0 {
        var tree = kometa_ipc::UiTree { .. };
        var pid: u8[..64] = [];
        var rev: u64      = 0;
        if ui_parse_json_tree(kometa_ipc::ipc_text(m.plugin_ui.data[..], m.plugin_ui.len), tree, pid, rev) {
            let act, handled = ui_tree_handle_event(tree, m.plugin_ui_state, g_ui_hits, event, payload);
            if act.triggered {
                if act.action_id_str() == "close" {
                    m.show_sources_drawer = false;
                } else {
                    let _ = tui_sources_dispatch_ui_action(m, act);
                }
                return loon_terminal::LoopAction.Draw;
            }
            if handled { return loon_terminal::LoopAction.Draw; }
        }
    }
    if key.code == loon_terminal::KeyCode.Tab {
        tui_sources_advance_pane(m, key.modifiers.shift);
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'P' && !tui_sources_is_typing(m) {
        m.show_sources_drawer = false;
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 's' && !tui_sources_is_typing(m) {
        tui_sources_stop_active(m);
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'r' && !tui_sources_is_typing(m) {
        tui_sources_refresh_remote(m);
        return loon_terminal::LoopAction.Draw;
    }
    if key.modifiers.control && ch == 's' && sc > 0 {
        let _ = tui_sources_submit_config(m);
        return loon_terminal::LoopAction.Draw;
    }

    match m.sources_focus {
        DevicesList => {
            let has_cap_cfg = tui_sources_has_capture_setting(m);
            if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down {
                if !has_cap_cfg {
                    m.sources_drawer_tab = if m.sources_drawer_tab == 0 { 1 } else { 0 };
                }
                return loon_terminal::LoopAction.Draw;
            }
            if key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right || key.code == loon_terminal::KeyCode.Enter {
                let d: i64 = if key.code == loon_terminal::KeyCode.Left { -1 } else { 1 };
                if has_cap_cfg || m.sources_drawer_tab == 0 {
                    tui_sources_step_output_device(m, d);
                } else {
                    tui_sources_step_capture_device(m, d);
                }
                return loon_terminal::LoopAction.Draw;
            }
        },
        SourcesList => {
            let n = clamp(m.sources_cat.count, 0, TUI_SOURCES_CAP);
            if n > 0 && (key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down) {
                let d: i64 = if key.code == loon_terminal::KeyCode.Up { -1 } else { 1 };
                m.sources_sel = clamp(m.sources_sel + d, 0, n - 1);
                tui_sources_sync_selection(m);
                return loon_terminal::LoopAction.Draw;
            }
            if key.code == loon_terminal::KeyCode.Enter {
                tui_sources_activate_selected(m);
                return loon_terminal::LoopAction.Draw;
            }
        },
        SettingsPane => {
            guard sc > 0 else { return loon_terminal::LoopAction.Wait; }
            if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down {
                let d: i64 = if key.code == loon_terminal::KeyCode.Up { -1 } else { 1 };
                m.sources_setting_sel = clamp(m.sources_setting_sel + d, 0, sc - 1);
                return loon_terminal::LoopAction.Draw;
            }
            let si = clamp(m.sources_setting_sel, 0, sc - 1);
            let sv .= m.sources_cat.settings[si];
            if sv.kind == kometa_ipc::PluginSettingType.Bool && (key.code == loon_terminal::KeyCode.Enter || ch == ' ') {
                sv.bool_val = !sv.bool_val;
                sv.dirty = true;
                return loon_terminal::LoopAction.Draw;
            }
            if (sv.kind == kometa_ipc::PluginSettingType.Select || sv.kind == kometa_ipc::PluginSettingType.CaptureDevice || sv.kind == kometa_ipc::PluginSettingType.OutputDevice)
                && (key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right || key.code == loon_terminal::KeyCode.Enter)
            {
                let d: i64 = if key.code == loon_terminal::KeyCode.Left { -1 } else { 1 };
                tui_sources_cycle_setting_select(m, si, d);
                return loon_terminal::LoopAction.Draw;
            }
            if tui_sources_is_text_setting(sv.kind) && key.code == loon_terminal::KeyCode.Enter {
                m.sources_cfg_editing = true;
                return loon_terminal::LoopAction.Draw;
            }
        },
        PluginUiPane => {},
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_sources_handle_paste(m: TuiModel&, event: loon_terminal::Event, payload: const u8[:]) -> loon_terminal::LoopAction {
    let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
    if m.sources_cfg_editing && m.sources_focus == SourcesDrawerFocus.SettingsPane && sc > 0 {
        let si = clamp(m.sources_setting_sel, 0, sc - 1);
        let sv .= m.sources_cat.settings[si];
        if ui_buf_edit_handle(sv.value, sv.value_len, sv.caret, event, payload) {
            sv.dirty = true;
            return loon_terminal::LoopAction.Draw;
        }
        return loon_terminal::LoopAction.Wait;
    }
    if m.sources_focus == SourcesDrawerFocus.PluginUiPane && m.plugin_ui.len > 0 {
        var tree = kometa_ipc::UiTree { .. };
        var pid: u8[..64] = [];
        var rev: u64      = 0;
        if ui_parse_json_tree(kometa_ipc::ipc_text(m.plugin_ui.data[..], m.plugin_ui.len), tree, pid, rev) {
            let _, handled = ui_tree_handle_event(tree, m.plugin_ui_state, g_ui_hits, event, payload);
            if handled { return loon_terminal::LoopAction.Draw; }
        }
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_sources_handle_mouse(
    m:      TuiModel&,
    event:  loon_terminal::Event,
    mx:     i32,
    my:     i32,
    is_dbl: bool,
) -> loon_terminal::LoopAction {
    if !tui_in_rect(m.sources_modal_rect, mx, my) {
        m.show_sources_drawer = false;
        m.sources_cfg_editing = false;
        return loon_terminal::LoopAction.Draw;
    }
    let hit_i = g_ui_hits.hit_test(mx, my);
    if hit_i >= 0 {
        let box .= g_ui_hits.boxes[hit_i];
        let hid = box.id_str();
        if hid == "src_close" {
            m.show_sources_drawer = false;
            m.sources_cfg_editing = false;
            return loon_terminal::LoopAction.Draw;
        }
        if hid == "src_out_dev" {
            m.sources_focus = SourcesDrawerFocus.DevicesList;
            m.sources_drawer_tab = 0;
            m.sources_cfg_editing = false;
            tui_sources_step_output_device(m, 1);
            return loon_terminal::LoopAction.Draw;
        }
        if hid == "src_cap_dev" {
            m.sources_focus = SourcesDrawerFocus.DevicesList;
            m.sources_drawer_tab = 1;
            m.sources_cfg_editing = false;
            tui_sources_step_capture_device(m, 1);
            return loon_terminal::LoopAction.Draw;
        }
        if hid == "src_activate" {
            m.sources_cfg_editing = false;
            tui_sources_activate_selected(m);
            return loon_terminal::LoopAction.Draw;
        }
        if hid == "src_stop" {
            m.sources_cfg_editing = false;
            tui_sources_stop_active(m);
            return loon_terminal::LoopAction.Draw;
        }
        if hid == "src_refresh" {
            m.sources_cfg_editing = false;
            tui_sources_refresh_remote(m);
            return loon_terminal::LoopAction.Draw;
        }
        if hid == "src_save_cfg" {
            let _ = tui_sources_submit_config(m);
            return loon_terminal::LoopAction.Draw;
        }
        if hid.len >= 9 && hid[..9] == "src_item:" {
            m.sources_focus = SourcesDrawerFocus.SourcesList;
            m.sources_cfg_editing = false;
            let n = clamp(m.sources_cat.count, 0, TUI_SOURCES_CAP);
            if n > 0 {
                m.sources_sel = clamp(box.index as i64, 0, n - 1);
                tui_sources_sync_selection(m);
                if is_dbl { tui_sources_activate_selected(m); }
            }
            return loon_terminal::LoopAction.Draw;
        }
        if hid.len >= 8 && hid[..8] == "src_cfg:" {
            m.sources_focus = SourcesDrawerFocus.SettingsPane;
            let sc = clamp(m.sources_cat.setting_count, 0, TUI_SOURCE_SETTINGS_CAP);
            if sc > 0 {
                let si = clamp(box.tag as i64, 0, sc - 1);
                m.sources_setting_sel = si;
                let sv .= m.sources_cat.settings[si];
                if sv.kind == kometa_ipc::PluginSettingType.Bool {
                    sv.bool_val = !sv.bool_val;
                    sv.dirty = true;
                    m.sources_cfg_editing = false;
                } else if sv.kind == kometa_ipc::PluginSettingType.Select
                    || sv.kind == kometa_ipc::PluginSettingType.CaptureDevice
                    || sv.kind == kometa_ipc::PluginSettingType.OutputDevice
                {
                    tui_sources_cycle_setting_select(m, si, 1);
                    m.sources_cfg_editing = false;
                } else {
                    m.sources_cfg_editing = true;
                    let col = max(0, (mx - box.rect.x) as i64);
                    let cur_s = kometa_ipc::ipc_text(sv.value[..], sv.value_len);
                    sv.caret = ui_utf8_byte_at_col(cur_s, col);
                }
            }
            return loon_terminal::LoopAction.Draw;
        }
    }

    if m.plugin_ui.len > 0 {
        var tree = kometa_ipc::UiTree { .. };
        var pid: u8[..64] = [];
        var rev: u64      = 0;
        if ui_parse_json_tree(kometa_ipc::ipc_text(m.plugin_ui.data[..], m.plugin_ui.len), tree, pid, rev) {
            let act, handled = ui_tree_handle_event(tree, m.plugin_ui_state, g_ui_hits, event, "");
            if handled {
                m.sources_focus = SourcesDrawerFocus.PluginUiPane;
                m.sources_cfg_editing = false;
                if act.triggered {
                    if act.action_id_str() == "close" {
                        m.show_sources_drawer = false;
                    } else {
                        let _ = tui_sources_dispatch_ui_action(m, act);
                    }
                }
                return loon_terminal::LoopAction.Draw;
            }
        }
    }
    return loon_terminal::LoopAction.Wait;
}

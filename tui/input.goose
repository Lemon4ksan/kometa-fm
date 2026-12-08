// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Keyboard and mouse input controller for `kometa-tui` across EQ, Visualizer, and Queue views.
namespace kometa_tui;

import std;
import os;
import loon from "../vendor/loon";
import kometa_dsp from "..";
import kometa_ipc from "../ipc";

fn tui_hotkey(key: loon_terminal::Key) -> i64 {
    if key.scalar > 0 && key.scalar < 128 { return key.scalar; }
    let b = key.base_scalar;
    guard b > 0 else { return key.scalar; }
    if key.modifiers.shift && b >= 'a' && b <= 'z' {
        return b - 32;
    }
    return b;
}

fn tui_is_ws(b: u8) -> bool {
    return b == ' ' || b == '\t' || b == '\r' || b == '\n';
}

fn tui_hex_val(b: u8) -> i64 {
    if b >= '0' && b <= '9' { return b - '0'; }
    if b >= 'A' && b <= 'F' { return b - 'A' + 10; }
    if b >= 'a' && b <= 'f' { return b - 'a' + 10; }
    return -1;
}

fn tui_append_pct_decoded(src: const u8[:], out: u8[>..]&) {
    var i: i64 = 0;
    while i < src.len {
        if src[i] == '%' && i + 2 < src.len {
            let hi = tui_hex_val(src[i + 1]);
            let lo = tui_hex_val(src[i + 2]);
            if hi >= 0 && lo >= 0 {
                let byte = ((hi << 4) | lo) as! u8;
                if byte != 0 {
                    out.push(byte);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(src[i]);
        i += 1;
    }
}

// Normalizes pasted/drag-and-dropped paths or URLs (strips quotes, whitespace, and `file:///`).
fn tui_clean_dropped_uri(raw: const u8[:], out: u8[>..]&) {
    out.clear();
    var s: i64 = 0;
    var e = raw.len;
    while s < e && tui_is_ws(raw[s]) { s += 1; }
    while e > s && tui_is_ws(raw[e - 1]) { e -= 1; }
    if e - s >= 2 && ((raw[s] == '"' && raw[e - 1] == '"') || (raw[s] == '\'' && raw[e - 1] == '\'')) {
        s += 1;
        e -= 1;
        while s < e && tui_is_ws(raw[s]) { s += 1; }
        while e > s && tui_is_ws(raw[e - 1]) { e -= 1; }
    }
    guard s < e else { return; }
    var sl = raw[s..e];
    var is_file_uri = false;
    if starts_with(sl, "file://localhost/") {
        let rest = sl[17..];
        sl = if rest.len >= 2 && rest[1] == ':' { rest } else { sl[16..] };
        is_file_uri = true;
    } else if starts_with(sl, "file:///") {
        let rest = sl[8..];
        sl = if rest.len >= 2 && rest[1] == ':' { rest } else { sl[7..] };
        is_file_uri = true;
    }
    if is_file_uri {
        tui_append_pct_decoded(sl, out);
    } else {
        out.append(sl);
    }
    // Recover Windows drive letter (e.g. `C:`) if an external console split it before `\Users\...`.
    if out.len >= 2 && out[0] == '\\' && out[1] != '\\' && !file_exists(out[..]) {
        for d in 'C'..('Z' + 1) {
            var cand: u8[>..] = [];
            cand.push(d as u8);
            cand.push(':');
            cand.append(out[..]);
            if file_exists(cand[..]) {
                out.clear();
                out.append(cand[..]);
                break;
            }
        }
    }
}

fn tui_handle_drop_payload(m: TuiModel&, payload: const u8[:]) -> bool {
    var count: i64     = 0;
    var i:     i64     = 0;
    var tok:   u8[>..] = [];
    while i < payload.len {
        while i < payload.len && tui_is_ws(payload[i]) { i += 1; }
        if i >= payload.len { break; }
        var seg_start = i;
        var seg_end = i;
        if payload[i] == '"' || payload[i] == '\'' {
            let q = payload[i];
            i += 1;
            seg_start = i;
            while i < payload.len && payload[i] != q { i += 1; }
            seg_end = i;
            if i < payload.len && payload[i] == q { i += 1; }
        } else {
            while i < payload.len && payload[i] != '\r' && payload[i] != '\n' { i += 1; }
            seg_end = i;
        }
        tui_clean_dropped_uri(payload[seg_start..seg_end], tok);
        if tok.len > 0 && tok.len <= 256 {
            var cmd = kometa_ipc::DaemonCmd {
                kind: if count == 0 {
                    kometa_ipc::DaemonCmdKind.QueueOpenUri
                } else {
                    kometa_ipc::DaemonCmdKind.QueueAddUri
                },
                ..
            };
            kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, tok[..]);
            tui_emit(m, cmd);
            count += 1;
        }
    }
    guard count > 0 else { return false; }
    if count == 1 {
        model_set_status(m, "Opened dropped track");
    } else {
        model_set_status(m, str("Opened + queued ", count));
    }
    return true;
}

fn tui_emit(m: TuiModel&, cmd: kometa_ipc::DaemonCmd) {
    model_record_cmd(m, cmd);
    if !m.offline_mode && m.port > 0 {
        let _ = tui_ws_send_req(cmd);
    }
}

fn tui_eq_mode_to_u8(mode: kometa_dsp::EqMode) -> u8 {
    return match mode {
        Parametric => 0,
        Graphic10 => 1,
        Graphic15 => 2,
        Graphic31 => 3,
    };
}

fn tui_sync_auto_preamp_local(m: TuiModel&) {
    if m.snap.eq_auto_preamp {
        let rec = m.local_eq.recommended_preamp_db();
        m.local_eq.set_preamp(rec);
    }
    m.snap.eq_preamp_db = m.local_eq.preamp_db;
}

fn tui_sync_snap_bands_from_local(m: TuiModel&) {
    m.snap.eq_mode = tui_eq_mode_to_u8(m.local_eq.mode);
    let bc = clamp(m.local_eq.band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    m.snap.eq_band_count = bc;
    m.snap.eq_preamp_db = m.local_eq.preamp_db;
    m.snap.eq_bypass = m.local_eq.bypass;
    for i in bc {
        let b = m.local_eq.bands[i];
        let ch: u8 = if b.channel == kometa_dsp::EqChannel.Left {
            1
        } else if b.channel == kometa_dsp::EqChannel.Right {
            2
        } else {
            0
        };
        m.snap.eq_bands[i] = kometa_ipc::EqBandDto {
            enabled: b.enabled,
            channel: ch,
            kind:    tui_biquad_to_u8(b.kind),
            freq_hz: b.freq_hz,
            q:       b.q,
            gain_db: b.gain_db,
        };
    }
    m.snap.eq_peak_gain_db = m.peak_gain_db;
    if bc > 0 {
        m.selected_band = clamp(m.selected_band, 0, bc - 1);
    } else {
        m.selected_band = 0;
    }
    m.eq_table.row = m.selected_band;
}

fn tui_apply_local_band(m: TuiModel&, idx: i64, band_dto: kometa_ipc::EqBandDto) {
    guard idx >= 0 && idx < m.snap.eq_band_count else { return; }
    m.snap.eq_bands[idx] = band_dto;
    m.snap.eq_preset_len = 0;
    let ch = if band_dto.channel == 1 {
        kometa_dsp::EqChannel.Left
    } else if band_dto.channel == 2 {
        kometa_dsp::EqChannel.Right
    } else {
        kometa_dsp::EqChannel.All
    };
    let _ = m.local_eq.set_band(idx, kometa_dsp::EqBand {
        enabled: band_dto.enabled,
        channel: ch,
        kind:    tui_u8_to_biquad(band_dto.kind),
        freq_hz: band_dto.freq_hz,
        q:       band_dto.q,
        gain_db: band_dto.gain_db,
    });
    tui_sync_auto_preamp_local(m);
    model_recompute_curve(m);
    m.snap.eq_peak_gain_db = m.peak_gain_db;
}

fn tui_emit_band(m: TuiModel&, idx: i64, dto: kometa_ipc::EqBandDto) {
    tui_apply_local_band(m, idx, dto);
    if m.snap.eq_mode != 0 {
        tui_emit(m, kometa_ipc::DaemonCmd {
            kind:    kometa_ipc::DaemonCmdKind.EqSetGraphicBand,
            arg_i64: idx,
            arg_f64: dto.gain_db,
            ..
        });
        return;
    }
    tui_emit(m, kometa_ipc::DaemonCmd {
        kind:      kometa_ipc::DaemonCmdKind.EqSetBand,
        arg_i64:   idx,
        arg_bool:  dto.enabled,
        arg_u8_b:  dto.channel,
        arg_u8_c:  dto.kind,
        arg_f64:   dto.freq_hz,
        arg_f32:   dto.q as f32,
        arg_f64_b: dto.gain_db,
        ..
    });
}

fn tui_preset_exists(list: const kometa_ipc::DaemonPresetList&, name: const u8[:]) -> bool {
    let n = clamp(list.count, 0, 64);
    for i in n {
        if kometa_ipc::ipc_text(list.names[i][..], list.lens[i]) == name { return true; }
    }
    return false;
}

fn tui_load_builtin_preset(m: TuiModel&, idx: i64) {
    guard idx >= 0 && idx < 5 else { return; }
    let names: const u8[:][5] = ["Flat", "Warm", "Vocal", "BassBoost", "Radio"];
    let kinds: kometa_dsp::EqPresetKind[5] = [
        kometa_dsp::EqPresetKind.Flat, kometa_dsp::EqPresetKind.Warm,
        kometa_dsp::EqPresetKind.Vocal, kometa_dsp::EqPresetKind.BassBoost,
        kometa_dsp::EqPresetKind.Radio,
    ];
    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqLoadPreset, .. };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, names[idx]);
    kometa_ipc::ipc_set_text8(m.snap.eq_preset, m.snap.eq_preset_len, names[idx]);
    m.local_eq.load_preset(kinds[idx]);
    tui_sync_auto_preamp_local(m);
    model_recompute_curve(m);
    tui_sync_snap_bands_from_local(m);
    tui_emit(m, cmd);
    model_set_status(m, str("Preset: ", names[idx]));
}

fn tui_handle_eq_preset_key(m: TuiModel&, key: loon_terminal::Key) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    let total = 5 + clamp(m.presets.count, 0, 64);
    if key.code == loon_terminal::KeyCode.Escape || ch == 'p' || ch == 'P' {
        m.show_presets = false;
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down {
        let delta: i64 = if key.code == loon_terminal::KeyCode.Up { -1 } else { 1 };
        loon::list_move(m.preset_list, total, delta);
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Enter && m.preset_list.selected >= 0 && m.preset_list.selected < total {
        let idx = m.preset_list.selected;
        if idx < 5 {
            tui_load_builtin_preset(m, idx);
        } else {
            var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqLoadPreset, .. };
            let pi = idx - 5;
            let nm = kometa_ipc::ipc_text(m.presets.names[pi][..], m.presets.lens[pi]);
            kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, nm);
            kometa_ipc::ipc_set_text8(m.snap.eq_preset, m.snap.eq_preset_len, nm);
            tui_emit(m, cmd);
        }
        m.show_presets = false;
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 's' {
        var seq:   i64     = 1;
        var pname: u8[>..] = [];
        loop {
            pname.clear();
            pname.append(str("UserPreset", seq));
            if !tui_preset_exists(m.presets, pname[..]) || seq >= 128 { break; }
            seq += 1;
        }
        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSavePreset, .. };
        kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, pname[..]);
        if !m.offline_mode && m.port > 0 {
            model_record_cmd(m, cmd);
            let _ = tui_http_post_cmd(m.port, cmd);
            let _ = tui_http_get_presets(m.port, m.presets);
        } else {
            tui_emit(m, cmd);
            let cur = clamp(m.presets.count, 0, 64);
            if cur < 64 {
                kometa_ipc::ipc_set_text8(m.presets.names[cur][..], m.presets.lens[cur], pname[..]);
                m.presets.count = cur + 1;
            }
        }
        model_set_status(m, str("Saved ", pname[..]));
        return loon_terminal::LoopAction.Draw;
    }
    if (ch == 'x' || key.code == loon_terminal::KeyCode.Delete) && m.preset_list.selected >= 5 {
        let pi = m.preset_list.selected - 5;
        guard pi < clamp(m.presets.count, 0, 64) else { return loon_terminal::LoopAction.Wait; }
        let nm = kometa_ipc::ipc_text(m.presets.names[pi][..], m.presets.lens[pi]);
        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqDeletePreset, .. };
        kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, nm);
        if !m.offline_mode && m.port > 0 {
            model_record_cmd(m, cmd);
            let _ = tui_http_post_cmd(m.port, cmd);
            let _ = tui_http_get_presets(m.port, m.presets);
        } else {
            tui_emit(m, cmd);
            let cur = clamp(m.presets.count, 0, 64);
            for j in pi..(cur - 1) {
                m.presets.names[j] = m.presets.names[j + 1];
                m.presets.lens[j] = m.presets.lens[j + 1];
            }
            if cur > 0 { m.presets.count = cur - 1; }
        }
        let next_total = 5 + clamp(m.presets.count, 0, 64);
        m.preset_list.selected = clamp(m.preset_list.selected, 0, max(0, next_total - 1));
        model_set_status(m, "Deleted preset");
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_cycle_eq_mode(m: TuiModel&) {
    let next_m: u8 = ((m.snap.eq_mode + 1) % 4);
    m.snap.eq_mode = next_m;
    m.local_eq.set_mode(tui_u8_to_eq_mode(next_m));
    tui_sync_auto_preamp_local(m);
    model_recompute_curve(m);
    tui_sync_snap_bands_from_local(m);
    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetMode, arg_u8: next_m, .. });
}

fn tui_ascii_lower(c: u8) -> u8 {
    return if c >= 'A' && c <= 'Z' { c + 32 } else { c };
}

fn tui_parse_num(raw: const u8[:], allow_k: bool) -> f64, bool {
    var lo: i64 = 0;
    var hi = raw.len;
    while lo < hi && tui_is_ws(raw[lo]) { lo += 1; }
    while hi > lo && tui_is_ws(raw[hi - 1]) { hi -= 1; }
    guard lo < hi else { return 0.0, false; }

    if hi - lo >= 2 && tui_ascii_lower(raw[hi - 2]) == 'h' && tui_ascii_lower(raw[hi - 1]) == 'z' {
        hi -= 2;
    } else if hi - lo >= 2 && tui_ascii_lower(raw[hi - 2]) == 'd' && tui_ascii_lower(raw[hi - 1]) == 'b' {
        hi -= 2;
    }
    while hi > lo && tui_is_ws(raw[hi - 1]) { hi -= 1; }
    guard lo < hi else { return 0.0, false; }

    var mul: f64 = 1.0;
    if allow_k && tui_ascii_lower(raw[hi - 1]) == 'k' {
        mul = 1000.0;
        hi -= 1;
        while hi > lo && tui_is_ws(raw[hi - 1]) { hi -= 1; }
    }
    guard lo < hi else { return 0.0, false; }

    var sign: f64 = 1.0;
    if raw[lo] == '-' {
        sign = -1.0;
        lo += 1;
    } else if raw[lo] == '+' {
        lo += 1;
    }
    guard lo < hi else { return 0.0, false; }

    var int_part:  f64  = 0.0;
    var frac_part: f64  = 0.0;
    var frac_div:  f64  = 1.0;
    var saw_digit: bool = false;
    var saw_dot:   bool = false;
    for i in lo..hi {
        let ch = raw[i];
        if ch >= '0' && ch <= '9' {
            saw_digit = true;
            let d: f64 = ch - '0';
            if !saw_dot {
                int_part = int_part * 10.0 + d;
            } else if frac_div < 1e12 {
                frac_div *= 10.0;
                frac_part += d / frac_div;
            }
        } else if (ch == '.' || ch == ',') && !saw_dot {
            saw_dot = true;
        } else {
            return 0.0, false;
        }
    }
    guard saw_digit else { return 0.0, false; }
    let v = sign * (int_part + frac_part) * mul;
    guard kometa_dsp::dsp_is_finite(v) else { return 0.0, false; }
    return v, true;
}

fn tui_begin_num_edit(m: TuiModel&, target: NumEditTarget, band_idx: i64) {
    guard target != NumEditTarget.None else { return; }
    var buf: u8[>..] = [];
    if target == NumEditTarget.EqPreamp {
        tui_fmt_fixed1(m.snap.eq_preamp_db, buf);
    } else {
        guard band_idx >= 0 && band_idx < m.snap.eq_band_count else { return; }
        let b = m.snap.eq_bands[band_idx];
        match target {
            ParamFreq => { tui_fmt_fixed1(b.freq_hz, buf); },
            ParamQ => { tui_fmt_fixed2(b.q, buf); },
            ParamGain, GraphicGain => { tui_fmt_fixed1(b.gain_db, buf); },
            _ => {},
        }
    }
    m.num_edit = target;
    m.num_band = band_idx;
    m.num_pristine = true;
    loon::editor_set(g_num_editor, buf[..], loon::EditorOptions { max_bytes: 16, focused: true, .. });
}

fn tui_commit_num_edit(m: TuiModel&) -> bool {
    let target = m.num_edit;
    let bidx = m.num_band;
    m.num_edit = NumEditTarget.None;
    m.num_pristine = false;
    guard target != NumEditTarget.None else { return false; }

    let val, ok = tui_parse_num(g_num_editor.value[..], target == NumEditTarget.ParamFreq);
    guard ok else {
        model_set_status(m, "Invalid number");
        return false;
    }

    if target == NumEditTarget.EqPreamp {
        let next_pre = clamp(val, -24.0, 24.0);
        m.snap.eq_auto_preamp = false;
        m.snap.eq_preset_len = 0;
        m.local_eq.set_preamp(next_pre);
        m.snap.eq_preamp_db = m.local_eq.preamp_db;
        model_recompute_curve(m);
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetPreamp, arg_f64: next_pre, .. });
        return true;
    }

    guard bidx >= 0 && bidx < m.snap.eq_band_count else { return false; }
    var b = m.snap.eq_bands[bidx];
    if target == NumEditTarget.ParamFreq {
        let sr = if m.local_eq.sample_rate >= 8000.0 { m.local_eq.sample_rate } else { 48000.0 };
        b.freq_hz = clamp(val, 20.0, min(20000.0, 0.495 * sr));
    } else if target == NumEditTarget.ParamQ {
        b.q = clamp(val, 0.05, 40.0);
    } else {
        b.gain_db = clamp(val, -24.0, 24.0);
        b.enabled = true;
    }
    tui_emit_band(m, bidx, b);
    return true;
}

fn tui_handle_num_key(
    m:       TuiModel&,
    event:   loon_terminal::Event,
    payload: const u8[:],
    key:     loon_terminal::Key,
) -> loon_terminal::LoopAction {
    if key.code == loon_terminal::KeyCode.Escape {
        m.num_edit = NumEditTarget.None;
        m.num_pristine = false;
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Enter {
        let _ = tui_commit_num_edit(m);
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Tab {
        let prev_t = m.num_edit;
        let prev_b = m.num_band;
        if tui_commit_num_edit(m) {
            if prev_t == NumEditTarget.ParamFreq {
                tui_begin_num_edit(m, NumEditTarget.ParamQ, prev_b);
            } else if prev_t == NumEditTarget.ParamQ {
                tui_begin_num_edit(m, NumEditTarget.ParamGain, prev_b);
            } else if prev_t == NumEditTarget.ParamGain {
                tui_begin_num_edit(m, NumEditTarget.ParamFreq, prev_b);
            } else if prev_t == NumEditTarget.GraphicGain && m.snap.eq_band_count > 0 {
                let nb = (prev_b + 1) % m.snap.eq_band_count;
                m.selected_band = nb;
                tui_begin_num_edit(m, NumEditTarget.GraphicGain, nb);
            }
        }
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Character {
        if key.modifiers.control || key.modifiers.alt || key.modifiers.super_key {
            return loon_terminal::LoopAction.Wait;
        }
        let c = key.scalar;
        let allow_k = (m.num_edit == NumEditTarget.ParamFreq) && (c == 'k' || c == 'K');
        let ok_ch = (c >= '0' && c <= '9') || c == '.' || c == ',' || c == '-' || c == '+' || allow_k;
        guard ok_ch else { return loon_terminal::LoopAction.Wait; }
        if m.num_pristine {
            g_num_editor.value.clear();
            g_num_editor.caret = 0;
            m.num_pristine = false;
        }
    } else if key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right
        || key.code == loon_terminal::KeyCode.Home || key.code == loon_terminal::KeyCode.End
        || key.code == loon_terminal::KeyCode.Backspace || key.code == loon_terminal::KeyCode.Delete
    {
        m.num_pristine = false;
    } else {
        return loon_terminal::LoopAction.Wait;
    }
    let _ = loon::editor_handle(g_num_editor, event, payload, loon::EditorOptions { max_bytes: 16, focused: true, .. });
    return loon_terminal::LoopAction.Draw;
}

fn tui_handle_eq_key(m: TuiModel&, event: loon_terminal::Event, payload: const u8[:], key: loon_terminal::Key) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    if m.show_presets { return tui_handle_eq_preset_key(m, key); }
    if m.num_edit != NumEditTarget.None { return tui_handle_num_key(m, event, payload, key); }
    if m.show_apo_drawer {
        if key.code == loon_terminal::KeyCode.Escape {
            m.show_apo_drawer = false;
            return loon_terminal::LoopAction.Draw;
        }
        if key.modifiers.control && ch == 's' {
            let txt = g_apo_editor.value[..];
            if txt.len > 0 && m.local_eq.parse_apo_config(txt) {
                m.snap.eq_preset_len = 0;
                tui_sync_auto_preamp_local(m);
                model_recompute_curve(m);
                tui_sync_snap_bands_from_local(m);
                if !m.offline_mode && m.port > 0 {
                    if tui_http_post_apo(m.port, txt) {
                        model_set_status(m, "APO applied");
                        m.show_apo_drawer = false;
                    } else {
                        model_set_status(m, "APO upload failed (>4KB or daemon error)");
                    }
                } else {
                    model_set_status(m, "APO applied");
                    m.show_apo_drawer = false;
                }
            } else {
                model_set_status(m, "Invalid APO syntax");
            }
            return loon_terminal::LoopAction.Draw;
        }
        let _ = loon::editor_handle(g_apo_editor, event, payload, loon::EditorOptions { multiline: true, focused: true, .. });
        return loon_terminal::LoopAction.Draw;
    }

    if ch == 'b' {
        m.snap.eq_bypass = !m.snap.eq_bypass;
        m.local_eq.set_bypass(m.snap.eq_bypass);
        model_recompute_curve(m);
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetBypass, arg_u8: 0, arg_bool: m.snap.eq_bypass, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'm' {
        tui_cycle_eq_mode(m);
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'p' || ch == 'P' {
        tui_reset_vis_drag(m);
        m.show_presets = true;
        if !m.offline_mode && m.port > 0 { let _ = tui_http_get_presets(m.port, m.presets); }
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'A' {
        tui_reset_vis_drag(m);
        m.show_apo_drawer = true;
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'E' {
        tui_reset_vis_drag(m);
        var loaded = false;
        if !m.offline_mode && m.port > 0 {
            loaded = tui_http_get_apo(m.port, g_apo_editor.value);
        }
        if !loaded {
            var buf: u8[2048] = [0; 2048];
            let n, ok_f = m.local_eq.format_apo_config(buf[..]);
            if ok_f && n > 0 {
                g_apo_editor.value.clear();
                g_apo_editor.value.append(buf[..n]);
                loaded = true;
            }
        }
        g_apo_editor.caret = g_apo_editor.value.len;
        m.show_apo_drawer = true;
        model_set_status(m, if loaded { "APO loaded (Ctrl+S Apply)" } else { "APO buffer empty" });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'a' {
        m.snap.eq_auto_preamp = !m.snap.eq_auto_preamp;
        if m.snap.eq_auto_preamp {
            tui_sync_auto_preamp_local(m);
            model_recompute_curve(m);
        }
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetAutoPreamp, arg_bool: m.snap.eq_auto_preamp, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'u' || ch == 'U' {
        let dp = if ch == 'u' { -0.5 } else { 0.5 };
        let next_pre = clamp(m.local_eq.preamp_db + dp, -24.0, 24.0);
        m.snap.eq_auto_preamp = false;
        m.snap.eq_preset_len = 0;
        m.local_eq.set_preamp(next_pre);
        m.snap.eq_preamp_db = m.local_eq.preamp_db;
        model_recompute_curve(m);
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetPreamp, arg_f64: next_pre, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'R' {
        m.local_eq.flatten();
        m.snap.eq_auto_preamp = false;
        m.snap.eq_preset_len = 0;
        model_recompute_curve(m);
        tui_sync_snap_bands_from_local(m);
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqResetFlat, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'h' {
        m.show_phase = !m.show_phase;
        return loon_terminal::LoopAction.Draw;
    }

    let bc = m.snap.eq_band_count;
    if m.snap.eq_mode == 0 && (ch == 'i' || key.code == loon_terminal::KeyCode.Insert) && bc < kometa_dsp::EQ_MAX_BANDS {
        let nb = kometa_dsp::EqBand { enabled: true, channel: kometa_dsp::EqChannel.All, kind: kometa_dsp::BiquadKind.Peaking, freq_hz: 1000.0, q: 1.41, gain_db: 0.0 };
        let idx = m.local_eq.add_band(nb);
        if idx >= 0 {
            m.snap.eq_preset_len = 0;
            tui_sync_auto_preamp_local(m);
            model_recompute_curve(m);
            tui_sync_snap_bands_from_local(m);
            m.selected_band = idx;
            m.eq_table.row = idx;
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetBand, arg_i64: -1, arg_bool: true, arg_u8_b: 0, arg_u8_c: 5, arg_f64: 1000.0, arg_f32: 1.41, arg_f64_b: 0.0, .. });
        }
        return loon_terminal::LoopAction.Draw;
    }
    guard bc > 0 else { return loon_terminal::LoopAction.Wait; }

    if key.code == loon_terminal::KeyCode.Enter {
        if m.snap.eq_mode == 0 {
            tui_begin_num_edit(m, NumEditTarget.ParamFreq, m.selected_band);
        } else {
            tui_begin_num_edit(m, NumEditTarget.GraphicGain, m.selected_band);
        }
        return loon_terminal::LoopAction.Draw;
    }

    if (m.snap.eq_mode == 0 && (key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down))
        || (m.snap.eq_mode != 0 && (key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right))
    {
        let d: i64 = if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Left { -1 } else { 1 };
        m.selected_band = clamp(m.selected_band + d, 0, bc - 1);
        m.eq_table.row = m.selected_band;
        return loon_terminal::LoopAction.Draw;
    }

    var b = m.snap.eq_bands[m.selected_band];
    let gain_up = (m.snap.eq_mode != 0 && key.code == loon_terminal::KeyCode.Up)
        || key.code == loon_terminal::KeyCode.PageUp || ch == 'k';
    let gain_dn = (m.snap.eq_mode != 0 && key.code == loon_terminal::KeyCode.Down)
        || key.code == loon_terminal::KeyCode.PageDown || ch == 'j';
    if gain_up || gain_dn {
        let dg = if gain_dn { -1.0 } else { 1.0 };
        b.gain_db = clamp(b.gain_db + dg, -24.0, 24.0);
        b.enabled = true;
        tui_emit_band(m, m.selected_band, b);
        return loon_terminal::LoopAction.Draw;
    }
    if m.snap.eq_mode == 0 {
        if key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right {
            let mul = if key.code == loon_terminal::KeyCode.Left { 0.94 } else { 1.06 };
            b.freq_hz = clamp(b.freq_hz * mul, 20.0, 20000.0);
            tui_emit_band(m, m.selected_band, b);
            return loon_terminal::LoopAction.Draw;
        }
        if ch == '[' || ch == ']' {
            let dq = if ch == '[' { -0.1 } else { 0.1 };
            b.q = clamp(b.q + dq, 0.2, 16.0);
            tui_emit_band(m, m.selected_band, b);
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'f' {
            b.kind = ((b.kind + 1) % 8);
            tui_emit_band(m, m.selected_band, b);
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'C' {
            b.channel = ((b.channel + 1) % 3);
            tui_emit_band(m, m.selected_band, b);
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'e' {
            b.enabled = !b.enabled;
            tui_emit_band(m, m.selected_band, b);
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'x' || key.code == loon_terminal::KeyCode.Delete {
            let idx = m.selected_band;
            if m.local_eq.remove_band(idx) {
                model_recompute_curve(m);
                tui_sync_snap_bands_from_local(m);
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetBand, arg_i64: idx, arg_i64_b: 1, .. });
            }
            return loon_terminal::LoopAction.Draw;
        }
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_reset_vis_drag(m: TuiModel&) {
    m.vis_layout.drag_div_idx = -1;
    m.vis_layout.last_click_div = -1;
}

fn tui_open_vis_picker(m: TuiModel&, tab: u8) {
    tui_theme_ensure_init();
    tui_reset_vis_drag(m);
    m.show_vis_picker = true;
    m.vis_picker_tab = clamp(tab as i64, 0, 2) as! u8;
    let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
    if m.vis_picker_tab == 1 {
        m.vis_picker_sel = vis_preset_to_i64(m.vis_layout.preset);
    } else if m.vis_picker_tab == 2 {
        m.vis_picker_sel = clamp(m.active_theme, 0, max(0, g_theme_reg.count - 1));
    } else {
        let cur_n = m.vis_layout.nodes[al];
        let w_cnt = clamp(g_wasm_reg.count, 0, VIS_PLUGIN_MAX_FILES);
        let m_cnt = clamp(g_milk_reg.count, 0, MILK_MAX_PRESETS);
        if cur_n.widget == VisWidgetKind.WasmPlugin && cur_n.plugin_idx >= 0 && cur_n.plugin_idx < w_cnt {
            m.vis_picker_sel = VIS_WIDGET_COUNT + cur_n.plugin_idx;
        } else if cur_n.widget == VisWidgetKind.MilkDropSlot && cur_n.milk_idx >= 0 && cur_n.milk_idx < m_cnt {
            m.vis_picker_sel = VIS_WIDGET_COUNT + w_cnt + cur_n.milk_idx;
        } else {
            m.vis_picker_sel = vis_widget_to_i64(cur_n.widget);
        }
    }
}

fn tui_apply_vis_picker_sel(m: TuiModel&) {
    let total = tui_vis_picker_count(m.vis_picker_tab);
    let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
    let sel = clamp(m.vis_picker_sel, 0, max(0, total - 1));
    if m.vis_picker_tab == 0 {
        let w_cnt = clamp(g_wasm_reg.count, 0, VIS_PLUGIN_MAX_FILES);
        if sel < VIS_WIDGET_COUNT {
            m.vis_layout.nodes[al].widget = vis_widget_from_i64(sel);
            m.vis_layout.dirty_save = true;
            model_set_status(m, str("Widget: ", vis_widget_title(m.vis_layout.nodes[al].widget)));
        } else if sel < VIS_WIDGET_COUNT + w_cnt {
            let pidx = sel - VIS_WIDGET_COUNT;
            m.vis_layout.nodes[al].widget = VisWidgetKind.WasmPlugin;
            m.vis_layout.nodes[al].plugin_idx = pidx as! i16;
            m.vis_layout.dirty_save = true;
            model_set_status(m, str("WASM: ", vis_plugin_entry_name(g_wasm_reg.entries[pidx])));
        } else {
            let midx = sel - VIS_WIDGET_COUNT - w_cnt;
            m.vis_layout.nodes[al].widget = VisWidgetKind.MilkDropSlot;
            m.vis_layout.nodes[al].milk_idx = midx as! i16;
            m.vis_layout.dirty_save = true;
            model_set_status(m, str("MilkDrop: ", milk_preset_entry_name(g_milk_reg.entries[midx])));
        }
    } else if m.vis_picker_tab == 1 {
        let p = vis_preset_from_i64(sel);
        vis_layout_apply_preset(m.vis_layout, p);
        model_set_status(m, str("Layout: ", vis_preset_name(p)));
    } else {
        tui_set_active_theme(m, sel);
        model_set_status(m, str("Theme: ", tui_theme_get_name(sel)));
    }
    m.show_vis_picker = false;
}

fn tui_handle_vis_picker_mouse(m: TuiModel&, mx: i32, my: i32, is_dbl: bool) -> loon_terminal::LoopAction {
    if m.vis_picker_rect.width <= 0 || !tui_in_rect(m.vis_picker_rect, mx, my) {
        m.show_vis_picker = false;
        return loon_terminal::LoopAction.Draw;
    }
    let box = loon::Rect {
        m.vis_picker_rect.x + 1,
        m.vis_picker_rect.y + 1,
        max(0, m.vis_picker_rect.width - 2),
        max(0, m.vis_picker_rect.height - 2),
    };
    if my == box.y {
        let rx = mx - box.x;
        let next_tab: u8 = if rx < 8 { 0 } else if rx < 17 { 1 } else { 2 };
        tui_open_vis_picker(m, next_tab);
        return loon_terminal::LoopAction.Draw;
    }
    if box.height >= 2 {
        let has_foot = box.height >= 5;
        let list_h: i64 = max(1, box.height - (if has_foot { 2 } else { 1 }));
        let total = tui_vis_picker_count(m.vis_picker_tab);
        let sel = clamp(m.vis_picker_sel, 0, max(0, total - 1));
        let offset = clamp(sel - list_h / 2, 0, max(0, total - list_h));
        let row = (my - (box.y + 1)) as i64;
        if row >= 0 && row < list_h {
            let idx = offset + row;
            if idx >= 0 && idx < total {
                m.vis_picker_sel = idx;
                if is_dbl { tui_apply_vis_picker_sel(m); }
            }
        }
    }
    return loon_terminal::LoopAction.Draw;
}

fn tui_handle_vis_picker_key(m: TuiModel&, key: loon_terminal::Key) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    if key.code == loon_terminal::KeyCode.Escape || ch == 'w' {
        m.show_vis_picker = false;
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Tab || key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right {
        let dir: i64 = if key.code == loon_terminal::KeyCode.Left || (key.code == loon_terminal::KeyCode.Tab && key.modifiers.shift) { -1 } else { 1 };
        let next_tab = ((m.vis_picker_tab + dir) % 3 + 3) % 3;
        tui_open_vis_picker(m, next_tab as! u8);
        return loon_terminal::LoopAction.Draw;
    }
    let total = tui_vis_picker_count(m.vis_picker_tab);
    if key.code == loon_terminal::KeyCode.Up || ch == 'k' {
        m.vis_picker_sel = if total > 0 { ((m.vis_picker_sel - 1) % total + total) % total } else { 0 };
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Down || ch == 'j' {
        m.vis_picker_sel = if total > 0 { (m.vis_picker_sel + 1) % total } else { 0 };
        return loon_terminal::LoopAction.Draw;
    }
    let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
    let sel = clamp(m.vis_picker_sel, 0, max(0, total - 1));
    if key.code == loon_terminal::KeyCode.Enter {
        tui_apply_vis_picker_sel(m);
        return loon_terminal::LoopAction.Draw;
    }
    if m.vis_picker_tab == 2 && ch == 'a' {
        m.vis_layout.nodes[al].palette_ovr = sel as! i16;
        m.vis_layout.dirty_save = true;
        model_set_status(m, str("Pane palette: ", tui_theme_get_name(sel)));
        return loon_terminal::LoopAction.Draw;
    }
    if m.vis_picker_tab == 2 && ch == 'r' {
        m.vis_layout.nodes[al].palette_ovr = -1;
        m.vis_layout.dirty_save = true;
        model_set_status(m, "Pane palette reset");
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_vis_key(m: TuiModel&, key: loon_terminal::Key) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    if ch == 'e' {
        m.show_spec_eq = !m.show_spec_eq;
        model_set_status(m, if m.show_spec_eq { "Spectrum EQ overlay: ON" } else { "Spectrum EQ overlay: OFF" });
        return loon_terminal::LoopAction.Draw;
    }
    if !m.zen_cassette {
        if key.modifiers.alt {
            let dx: i32 = if key.code == loon_terminal::KeyCode.Left { -1 } else if key.code == loon_terminal::KeyCode.Right { 1 } else { 0 };
            let dy: i32 = if key.code == loon_terminal::KeyCode.Up { -1 } else if key.code == loon_terminal::KeyCode.Down { 1 } else { 0 };
            if dx != 0 || dy != 0 {
                let ok = if key.modifiers.shift {
                    vis_layout_resize_active(m.vis_layout, dx, dy)
                } else {
                    vis_layout_focus_dir(m.vis_layout, dx, dy)
                };
                if ok { return loon_terminal::LoopAction.Draw; }
                return loon_terminal::LoopAction.Wait;
            }
        }
        if key.code == loon_terminal::KeyCode.Tab {
            if vis_layout_focus_cycle(m.vis_layout, if key.modifiers.shift { -1 } else { 1 }) {
                return loon_terminal::LoopAction.Draw;
            }
            return loon_terminal::LoopAction.Wait;
        }
        if ch == 'f' || key.code == loon_terminal::KeyCode.Enter {
            if vis_layout_toggle_solo(m.vis_layout) { return loon_terminal::LoopAction.Draw; }
        }
        if ch == 'p' || ch == 'P' {
            if vis_layout_cycle_preset(m.vis_layout, if ch == 'P' { -1 } else { 1 }) {
                model_set_status(m, str("Layout: ", vis_preset_name(m.vis_layout.preset)));
                return loon_terminal::LoopAction.Draw;
            }
        }
        if ch == '|' {
            if vis_layout_split(m.vis_layout, loon::Axis.Horizontal) { return loon_terminal::LoopAction.Draw; }
        }
        if ch == '_' {
            if vis_layout_split(m.vis_layout, loon::Axis.Vertical) { return loon_terminal::LoopAction.Draw; }
        }
        if ch == 'x' {
            if vis_layout_close(m.vis_layout) { return loon_terminal::LoopAction.Draw; }
        }
        if ch == 'm' {
            if vis_layout_cycle_widget(m.vis_layout, 1) { return loon_terminal::LoopAction.Draw; }
        }
        if ch == 's' {
            if vis_layout_swap_next(m.vis_layout) { return loon_terminal::LoopAction.Draw; }
        }
        if ch == '[' || ch == ']' {
            let dir: i32 = if ch == '[' { -1 } else { 1 };
            if vis_layout_resize_active(m.vis_layout, dir, 0) || vis_layout_resize_active(m.vis_layout, 0, dir) {
                return loon_terminal::LoopAction.Draw;
            }
        }
        if ch == '0' {
            if vis_layout_reset_active_split(m.vis_layout) { return loon_terminal::LoopAction.Draw; }
        }
        if ch == 'S' {
            let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
            if m.vis_layout.nodes[al].kind == VisNodeKind.Leaf {
                let w = m.vis_layout.nodes[al].widget;
                let mod_n: u8 = if w == VisWidgetKind.WasmPlugin || w == VisWidgetKind.MilkDropSlot { 5 } else { 4 };
                m.vis_layout.nodes[al].surface_mode = (m.vis_layout.nodes[al].surface_mode + 1) % mod_n;
                m.vis_layout.dirty_save = true;
                model_set_status(m, str("Pane style #", m.vis_layout.nodes[al].surface_mode));
                return loon_terminal::LoopAction.Draw;
            }
        }
        if ch == 'Z' {
            let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
            if m.vis_layout.nodes[al].kind == VisNodeKind.Leaf {
                m.vis_layout.nodes[al].zoom_gain = (m.vis_layout.nodes[al].zoom_gain + 1) % 4;
                m.vis_layout.dirty_save = true;
                model_set_status(m, str("Pane zoom #", m.vis_layout.nodes[al].zoom_gain));
                return loon_terminal::LoopAction.Draw;
            }
        }
        if ch == '(' || ch == ')' || key.code == loon_terminal::KeyCode.PageUp || key.code == loon_terminal::KeyCode.PageDown {
            let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
            let delta: i64 = if ch == '(' || key.code == loon_terminal::KeyCode.PageUp { -1 } else { 1 };
            if m.vis_layout.nodes[al].kind == VisNodeKind.Leaf && m.vis_layout.nodes[al].widget == VisWidgetKind.WasmPlugin {
                if g_wasm_reg.count > 0 {
                    let cnt = g_wasm_reg.count;
                    let cur = m.vis_layout.nodes[al].plugin_idx as i64;
                    let next = ((cur + delta) % cnt + cnt) % cnt;
                    m.vis_layout.nodes[al].plugin_idx = next as! i16;
                    m.vis_layout.dirty_save = true;
                    model_set_status(m, str("WASM: ", vis_plugin_entry_name(g_wasm_reg.entries[next])));
                } else {
                    model_set_status(m, "No .wasm plugins in plugins/");
                }
                return loon_terminal::LoopAction.Draw;
            }
            if m.vis_layout.nodes[al].kind == VisNodeKind.Leaf && m.vis_layout.nodes[al].widget == VisWidgetKind.MilkDropSlot {
                if g_milk_reg.count > 0 {
                    let cnt = g_milk_reg.count;
                    let cur = m.vis_layout.nodes[al].milk_idx as i64;
                    let next = ((cur + delta) % cnt + cnt) % cnt;
                    m.vis_layout.nodes[al].milk_idx = next as! i16;
                    m.vis_layout.dirty_save = true;
                    model_set_status(m, str("MilkDrop: ", milk_preset_entry_name(g_milk_reg.entries[next])));
                } else {
                    model_set_status(m, "No .milk presets in milk/");
                }
                return loon_terminal::LoopAction.Draw;
            }
        }
    }
    if (key.code == loon_terminal::KeyCode.Left || key.code == loon_terminal::KeyCode.Right) && !key.modifiers.alt {
        let ms: i64 = if key.code == loon_terminal::KeyCode.Left { -5000 } else { 5000 };
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SeekRelMs, arg_i64: ms, .. });
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_queue_key(m: TuiModel&, event: loon_terminal::Event, payload: const u8[:], key: loon_terminal::Key) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    if key.code == loon_terminal::KeyCode.Tab {
        m.q_focus = match m.q_focus {
            QueueList => QueueSubFocus.FileBrowser,
            FileBrowser => QueueSubFocus.UrlInput,
            UrlInput => QueueSubFocus.DspGen,
            DspGen => QueueSubFocus.QueueList,
        };
        return loon_terminal::LoopAction.Draw;
    }

    if m.q_focus == QueueSubFocus.UrlInput {
        if key.code == loon_terminal::KeyCode.Escape {
            m.q_focus = QueueSubFocus.QueueList;
            return loon_terminal::LoopAction.Draw;
        }
        if key.code == loon_terminal::KeyCode.Enter {
            var txt: u8[>..] = [];
            tui_clean_dropped_uri(g_url_editor.value[..], txt);
            if txt.len > 0 && txt.len <= 256 {
                var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
                kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, txt[..]);
                tui_emit(m, cmd);
                model_set_status(m, "Queued stream URL");
            }
            return loon_terminal::LoopAction.Draw;
        }
        let _ = loon::editor_handle(g_url_editor, event, payload, loon::EditorOptions { focused: true, .. });
        return loon_terminal::LoopAction.Draw;
    }

    if m.q_focus == QueueSubFocus.FileBrowser {
        if (ch == 'a' || ch == 'B') && g_picker.state.selected >= 0 && g_picker.state.selected < g_picker.entries.len {
            let e = g_picker.entries[g_picker.state.selected];
            if !e.directory {
                let p = str(g_picker.path, "/", g_picker.names[e.start..e.end]);
                if p.len <= 256 {
                    if ch == 'B' {
                        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. };
                        kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, p[..]);
                        m.snap.cued_active = true;
                        kometa_ipc::ipc_set_text8(m.snap.cued_title, m.snap.cued_title_len, g_picker.names[e.start..e.end]);
                        tui_emit(m, cmd);
                        model_set_status(m, "Cued Deck B");
                    } else {
                        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
                        kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, p[..]);
                        tui_emit(m, cmd);
                        model_set_status(m, "Added to queue");
                    }
                } else {
                    model_set_status(m, "Path too long (>256)");
                }
                return loon_terminal::LoopAction.Draw;
            }
        }
        var picked: u8[>..] = [];
        let res = loon::picker_handle(g_picker, key, picked);
        if res == loon::PickerResult.SelectedFile && picked.len > 0 {
            if picked.len <= 256 {
                var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
                kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, picked[..]);
                tui_emit(m, cmd);
                model_set_status(m, "Opened file");
            } else {
                model_set_status(m, "Path too long (>256)");
            }
        }
        return loon_terminal::LoopAction.Draw;
    }

    if m.q_focus == QueueSubFocus.QueueList && m.snap.queue_window_len > 0 {
        if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down {
            let d: i64 = if key.code == loon_terminal::KeyCode.Up { -1 } else { 1 };
            m.q_table.row = clamp(m.q_table.row + d, 0, m.snap.queue_window_len - 1);
            return loon_terminal::LoopAction.Draw;
        }
        let abs_idx = m.snap.queue_window_start + m.q_table.row;
        if key.code == loon_terminal::KeyCode.Enter {
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueJumpIndex, arg_i64: abs_idx, .. });
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'J' || ch == 'K' {
            let max_q = max(0, m.snap.queue_count - 1);
            let dst_idx = clamp(if ch == 'K' { abs_idx - 1 } else { abs_idx + 1 }, 0, max_q);
            if dst_idx != abs_idx {
                m.q_table.row = clamp(m.q_table.row + (dst_idx - abs_idx), 0, m.snap.queue_window_len - 1);
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueMove, arg_i64: abs_idx, arg_i64_b: dst_idx, .. });
            }
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'x' || key.code == loon_terminal::KeyCode.Delete {
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueRemoveAt, arg_i64: abs_idx, .. });
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'X' {
            m.q_table.row = 0;
            m.q_table.offset = 0;
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueClear, .. });
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'B' {
            let qv .= m.snap.queue_items[m.q_table.row];
            let uri = kometa_ipc::ipc_text(qv.uri, qv.uri_len);
            if uri.len > 0 {
                var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. };
                kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, uri);
                m.snap.cued_active = true;
                let ttl = if qv.title_len > 0 { kometa_ipc::ipc_text(qv.title, qv.title_len) } else { uri };
                kometa_ipc::ipc_set_text8(m.snap.cued_title, m.snap.cued_title_len, ttl);
                tui_emit(m, cmd);
                model_set_status(m, "Cued Deck B");
            }
            return loon_terminal::LoopAction.Draw;
        }
    }

    if m.q_focus == QueueSubFocus.DspGen && ch == 'B' && m.snap.cued_active {
        m.snap.cued_active = false;
        m.snap.cued_title_len = 0;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. });
        model_set_status(m, "Cleared Deck B cue");
        return loon_terminal::LoopAction.Draw;
    }

    if ch == 's' {
        m.snap.shuffle = !m.snap.shuffle;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetShuffle, arg_bool: m.snap.shuffle, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'r' {
        m.snap.repeat_mode = ((m.snap.repeat_mode + 1) % 3);
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRepeat, arg_u8: m.snap.repeat_mode, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'w' {
        m.snap.pitch_preserve = !m.snap.pitch_preserve;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetPitchPreserve, arg_bool: m.snap.pitch_preserve, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'c' {
        m.snap.crossfade_curve = if m.snap.crossfade_curve == 0 { 1 } else { 0 };
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfadeCurve, arg_u8: m.snap.crossfade_curve, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == '{' || ch == '}' {
        let step: i64 = if ch == '{' { -500 } else { 500 };
        let next_ms = clamp(m.snap.crossfade_ms + step, 0, 12000);
        m.snap.crossfade_ms = next_ms as! u32;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfade, arg_i64: next_ms, arg_u8: 255, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'l' {
        m.snap.lufs_norm = !m.snap.lufs_norm;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetLufsNorm, arg_bool: m.snap.lufs_norm, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'k' {
        m.snap.limiter_enabled = !m.snap.limiter_enabled;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetLimiter, arg_bool: m.snap.limiter_enabled, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 't' {
        m.snap.silence_trim = !m.snap.silence_trim;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetSilenceTrim, arg_bool: m.snap.silence_trim, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'G' {
        m.selected_gen = (m.selected_gen + 1) % 4;
        if m.snap.gen_active {
            tui_emit(m, kometa_ipc::DaemonCmd {
                kind:      kometa_ipc::DaemonCmdKind.GeneratorStart,
                arg_u8:    m.selected_gen as! u8,
                arg_f64:   1000.0,
                arg_f64_b: -12.0,
                ..
            });
        }
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'g' {
        if m.snap.gen_active {
            m.snap.gen_active = false;
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.GeneratorStop, .. });
        } else {
            m.snap.gen_active = true;
            tui_emit(m, kometa_ipc::DaemonCmd {
                kind:      kometa_ipc::DaemonCmdKind.GeneratorStart,
                arg_u8:    m.selected_gen as! u8,
                arg_f64:   1000.0,
                arg_f64_b: -12.0,
                ..
            });
        }
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_in_rect(r: loon::Rect, x: i32, y: i32) -> bool {
    return r.width > 0 && r.height > 0 && x >= r.x && x < r.x + r.width && y >= r.y && y < r.y + r.height;
}

fn tui_fader_band_at_x(m: const TuiModel&, mx: i32) -> i64 {
    let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    guard bc > 0 else { return -1; }
    let col_w: i32 = if bc <= 16 { clamp(m.eq_body_rect.width / (bc as! i32), 6, 9) } else { 6 };
    let vis_cols = max(1, (m.eq_body_rect.width / col_w) as i64);
    let shown = min(vis_cols, bc);
    let x_pad = if bc <= 16 { max(0, (m.eq_body_rect.width - (shown as! i32) * col_w) / 2) } else { 0 };
    let rel = mx - (m.eq_body_rect.x + x_pad);
    guard rel >= 0 else { return -1; }
    let vi = (rel / col_w) as i64;
    let idx = m.fader_scroll + vi;
    return if idx >= 0 && idx < bc { idx } else { -1 };
}

// Processes a terminal key or mouse event against `m`.
fn tui_handle_event(m: TuiModel&, event: loon_terminal::Event, payload: const u8[:]) -> loon_terminal::LoopAction {
    match event {
        Paste => {
            if m.screen == TuiScreen.EqAnalysis && m.show_apo_drawer {
                if loon::editor_handle(g_apo_editor, event, payload, loon::EditorOptions { multiline: true, focused: true, .. }) {
                    return loon_terminal::LoopAction.Draw;
                }
            } else if m.screen == TuiScreen.EqAnalysis && m.num_edit != NumEditTarget.None {
                if m.num_pristine {
                    g_num_editor.value.clear();
                    g_num_editor.caret = 0;
                    m.num_pristine = false;
                }
                if loon::editor_handle(g_num_editor, event, payload, loon::EditorOptions { max_bytes: 16, focused: true, .. }) {
                    return loon_terminal::LoopAction.Draw;
                }
            } else if !m.zen_cassette && !m.show_presets && !m.show_help && m.screen == TuiScreen.QueueSources && m.q_focus == QueueSubFocus.UrlInput {
                if loon::editor_handle(g_url_editor, event, payload, loon::EditorOptions { focused: true, .. }) {
                    return loon_terminal::LoopAction.Draw;
                }
            } else if !m.show_presets && !m.show_help {
                m.show_welcome = false;
                if tui_handle_drop_payload(m, payload) {
                    return loon_terminal::LoopAction.Draw;
                }
            }
            return loon_terminal::LoopAction.Wait;
        },
        Key kv => {
            let key = kv.key;
            if key.action == loon_terminal::KeyAction.Release { return loon_terminal::LoopAction.Wait; }
            let ch = tui_hotkey(key);
            if key.modifiers.control && !key.modifiers.alt && !key.modifiers.super_key && (ch == 'q' || ch == 'Q') {
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Quit, .. });
                return loon_terminal::LoopAction.Quit;
            }
            if m.show_welcome {
                m.show_welcome = false;
                if key.code == loon_terminal::KeyCode.Escape || key.code == loon_terminal::KeyCode.Enter || (key.code == loon_terminal::KeyCode.Character && ch == ' ') {
                    return loon_terminal::LoopAction.Draw;
                }
            }
            let typing = m.show_presets || m.show_apo_drawer
                || (m.screen == TuiScreen.EqAnalysis && m.num_edit != NumEditTarget.None)
                || (m.screen == TuiScreen.QueueSources && m.q_focus == QueueSubFocus.UrlInput);

            if !typing {
                if (ch == 'q' || ch == 'Q') && !key.modifiers.control && !key.modifiers.alt && !key.modifiers.super_key {
                    return loon_terminal::LoopAction.Quit;
                }
                if m.show_help {
                    if ch == '?' || key.code == loon_terminal::KeyCode.Escape {
                        m.show_help = false;
                        return loon_terminal::LoopAction.Draw;
                    }
                    return loon_terminal::LoopAction.Wait;
                }
                if ch == '?' {
                    tui_reset_vis_drag(m);
                    m.show_help = true;
                    return loon_terminal::LoopAction.Draw;
                }
                if m.show_vis_picker {
                    return tui_handle_vis_picker_key(m, key);
                }
                if ch == 'T' {
                    tui_open_vis_picker(m, 2);
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 't' && (m.screen != TuiScreen.QueueSources || m.zen_cassette) {
                    tui_set_active_theme(m, m.active_theme + 1);
                    model_set_status(m, str("Theme: ", tui_theme_get_name(m.active_theme)));
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'w' && (m.screen != TuiScreen.QueueSources || m.zen_cassette) {
                    tui_open_vis_picker(m, 0);
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'z' {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = !m.zen_cassette;
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '1' {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = false;
                    m.screen = TuiScreen.EqAnalysis;
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '2' {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = false;
                    m.screen = TuiScreen.Visualizer;
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '3' {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = false;
                    m.screen = TuiScreen.QueueSources;
                    return loon_terminal::LoopAction.Draw;
                }
                if key.code == loon_terminal::KeyCode.Character && ch == ' ' {
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Toggle, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '>' || ch == '.' {
                    m.snap.playback_rate = clamp(m.snap.playback_rate + 0.05, 0.25, 4.0);
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRate, arg_f64: m.snap.playback_rate, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '<' || ch == ',' {
                    m.snap.playback_rate = clamp(m.snap.playback_rate - 0.05, 0.25, 4.0);
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRate, arg_f64: m.snap.playback_rate, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '+' || ch == '=' {
                    m.snap.volume = clamp(m.snap.volume + 0.05, 0.0, 2.0);
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: 0.05, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '-' {
                    m.snap.volume = clamp(m.snap.volume - 0.05, 0.0, 2.0);
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: -0.05, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'v' {
                    m.snap.vis_tap_pre_eq = !m.snap.vis_tap_pre_eq;
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVisTapPreEq, arg_bool: m.snap.vis_tap_pre_eq, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'V' {
                    m.vu_analog = !m.vu_analog;
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'M' {
                    m.vis_layout.show_meter_rail = !m.vis_layout.show_meter_rail;
                    m.vis_layout.dirty_save = true;
                    model_set_status(m, if m.vis_layout.show_meter_rail { "Meters rail: ON" } else { "Meters rail: OFF" });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'n' {
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Next, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'N' {
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Prev, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'o' {
                    m.snap.recording = !m.snap.recording;
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, .. });
                    model_set_status(m, if m.snap.recording { "REC ON" } else { "REC saved WAV" });
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'O' {
                    if m.offline_mode { m.snap.clip_count += 1; }
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 15, .. });
                    model_set_status(m, "Saved 15s DVR clip");
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'W' {
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckSwap, .. });
                    model_set_status(m, if m.snap.cued_active { "Swap A <-> B" } else { "Swap A/B sent" });
                    return loon_terminal::LoopAction.Draw;
                }
                if m.zen_cassette {
                    return tui_handle_vis_key(m, key);
                }
            }

            return match m.screen {
                EqAnalysis => tui_handle_eq_key(m, event, payload, key),
                Visualizer => tui_handle_vis_key(m, key),
                QueueSources => tui_handle_queue_key(m, event, payload, key),
            };
        },
        Mouse mv => {
            let mx = mv.mouse.x;
            let my = mv.mouse.y;
            if m.show_welcome && mv.mouse.action == loon_terminal::MouseAction.Press {
                m.show_welcome = false;
                return loon_terminal::LoopAction.Draw;
            }
            if mv.mouse.action == loon_terminal::MouseAction.Release || mv.mouse.action == loon_terminal::MouseAction.Move {
                if !m.show_vis_picker && m.vis_layout.drag_div_idx >= 0 && vis_layout_handle_mouse(m.vis_layout, mv.mouse, m.tick_count) {
                    return loon_terminal::LoopAction.Draw;
                }
                return loon_terminal::LoopAction.Wait;
            }
            if mv.mouse.action == loon_terminal::MouseAction.Scroll {
                if mv.mouse.button == loon_terminal::MouseButton.WheelUp || mv.mouse.button == loon_terminal::MouseButton.WheelDown {
                    let up = mv.mouse.button == loon_terminal::MouseButton.WheelUp;
                    if m.show_vis_picker {
                        let total = tui_vis_picker_count(m.vis_picker_tab);
                        if total > 0 {
                            let d: i64 = if up { -1 } else { 1 };
                            m.vis_picker_sel = ((m.vis_picker_sel + d) % total + total) % total;
                        }
                        return loon_terminal::LoopAction.Draw;
                    }
                    if !m.zen_cassette && !m.show_help && !m.show_presets && !m.show_apo_drawer && m.screen == TuiScreen.EqAnalysis && m.snap.eq_band_count > 0 {
                        if tui_in_rect(m.eq_plot_rect, mx, my) || tui_in_rect(m.eq_body_rect, mx, my) {
                            if m.snap.eq_mode != 0 && tui_in_rect(m.eq_body_rect, mx, my) {
                                let hovered = tui_fader_band_at_x(m, mx);
                                if hovered >= 0 { m.selected_band = hovered; }
                            }
                            var b = m.snap.eq_bands[m.selected_band];
                            let dg = if up { 0.5 } else { -0.5 };
                            b.gain_db = clamp(b.gain_db + dg, -24.0, 24.0);
                            b.enabled = true;
                            tui_emit_band(m, m.selected_band, b);
                            return loon_terminal::LoopAction.Draw;
                        }
                    }
                    if !m.zen_cassette && !m.show_help && m.screen == TuiScreen.Visualizer {
                        let has_mod = mv.mouse.modifiers.shift || mv.mouse.modifiers.control || mv.mouse.modifiers.alt;
                        if !has_mod {
                            for i in VIS_MAX_NODES {
                                if m.vis_layout.nodes[i].kind == VisNodeKind.Leaf && loon::contains(m.vis_layout.leaf_rects[i], mx, my) {
                                    if vis_widget_has_zoom(m.vis_layout.nodes[i].widget) {
                                        let cur_z = clamp(m.vis_layout.nodes[i].zoom_gain as i64, 0, 3);
                                        let next_z = clamp(cur_z + (if up { 1 } else { -1 }), 0, 3) as! u8;
                                        m.vis_layout.nodes[i].zoom_gain = next_z;
                                        m.vis_layout.active_leaf = i as! i8;
                                        m.vis_layout.dirty_save = true;
                                        let z_lbl = if next_z == 1 {
                                            "Zoom: 1.5x"
                                        } else if next_z == 2 {
                                            "Zoom: 2.0x"
                                        } else if next_z == 3 {
                                            "Zoom: 3.0x"
                                        } else {
                                            "Zoom: 1.0x"
                                        };
                                        model_set_status(m, z_lbl);
                                        return loon_terminal::LoopAction.Draw;
                                    }
                                    break;
                                }
                            }
                        }
                    }
                    let d = if up { 0.03 } else { -0.03 };
                    m.snap.volume = clamp(m.snap.volume + d, 0.0, 2.0);
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: d, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                return loon_terminal::LoopAction.Wait;
            }
            if mv.mouse.action == loon_terminal::MouseAction.Press && mv.mouse.button == loon_terminal::MouseButton.Left {
                let is_dbl = (m.tick_count - m.last_click_tick <= 14)
                    && abs(mx - m.last_click_x) <= 1
                    && my == m.last_click_y;
                if is_dbl {
                    m.last_click_x = -1;
                    m.last_click_y = -1;
                } else {
                    m.last_click_tick = m.tick_count;
                    m.last_click_x = mx;
                    m.last_click_y = my;
                }
                var cancelled_num = false;
                if m.num_edit != NumEditTarget.None {
                    if tui_in_rect(m.num_rect, mx, my) {
                        return loon_terminal::LoopAction.Wait;
                    }
                    m.num_edit = NumEditTarget.None;
                    m.num_pristine = false;
                    cancelled_num = true;
                }
                if my == 2 {
                    if m.last_area_w >= 72 && mx >= m.last_area_w - 10 {
                        tui_reset_vis_drag(m);
                        m.show_vis_picker = false;
                        m.show_help = !m.show_help;
                        return loon_terminal::LoopAction.Draw;
                    }
                    if m.last_area_w >= 72 && mx >= m.last_area_w - 20 {
                        tui_reset_vis_drag(m);
                        m.show_vis_picker = false;
                        m.show_help = false;
                        m.zen_cassette = !m.zen_cassette;
                        return loon_terminal::LoopAction.Draw;
                    }
                    if mx < 12 { tui_reset_vis_drag(m); m.show_vis_picker = false; m.show_help = false; m.zen_cassette = false; m.screen = TuiScreen.EqAnalysis; return loon_terminal::LoopAction.Draw; }
                    if mx < 26 { tui_reset_vis_drag(m); m.show_vis_picker = false; m.show_help = false; m.zen_cassette = false; m.screen = TuiScreen.Visualizer; return loon_terminal::LoopAction.Draw; }
                    if mx < 46 { tui_reset_vis_drag(m); m.show_vis_picker = false; m.show_help = false; m.zen_cassette = false; m.screen = TuiScreen.QueueSources; return loon_terminal::LoopAction.Draw; }
                }
                if m.show_vis_picker {
                    return tui_handle_vis_picker_mouse(m, mx, my, is_dbl);
                }
                if my == 1 && m.snap.duration_ms > 0 {
                    var tmp_ctl: u8[>..] = [];
                    let g_w, _ = tui_header_gauge_width(m, m.last_area_w, tmp_ctl);
                    if g_w >= 8 && mx >= 0 && mx < g_w {
                        let frac = clamp(mx / (1.0 * (g_w - 1)), 0.0, 1.0);
                        let target_ms = (frac * (m.snap.duration_ms * 1.0) + 0.5) as! i64;
                        m.snap.position_ms = target_ms as! u64;
                        m.vis.position_ms = m.snap.position_ms;
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SeekAbsMs, arg_i64: target_ms, .. });
                        return loon_terminal::LoopAction.Draw;
                    }
                }
                if !m.zen_cassette && !m.show_help && tui_in_rect(m.meter_mode_rect, mx, my) {
                    m.vu_analog = !m.vu_analog;
                    return loon_terminal::LoopAction.Draw;
                }
                if !m.zen_cassette && !m.show_help {
                    if m.screen == TuiScreen.Visualizer || vis_layout_hit_divider(m.vis_layout, mx, my) >= 0 {
                        if vis_layout_handle_mouse(m.vis_layout, mv.mouse, m.tick_count) {
                            return loon_terminal::LoopAction.Draw;
                        }
                    }
                }
                if m.zen_cassette && !m.show_help && tui_in_rect(m.zen_btns_rect, mx, my) {
                    let rx = mx - m.zen_btns_rect.x;
                    if rx >= 0 && rx < m.zen_btns_rect.width {
                        for bi in 6 {
                            if rx >= TUI_ZEN_BTN_X0[bi] && rx < TUI_ZEN_BTN_X1[bi] {
                                if bi == 0 {
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Prev, .. });
                                } else if bi == 1 {
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Toggle, .. });
                                } else if bi == 2 {
                                    m.snap.vis_tap_pre_eq = !m.snap.vis_tap_pre_eq;
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVisTapPreEq, arg_bool: m.snap.vis_tap_pre_eq, .. });
                                } else if bi == 3 {
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Next, .. });
                                } else if bi == 4 {
                                    m.snap.recording = !m.snap.recording;
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, .. });
                                    model_set_status(m, if m.snap.recording { "REC ON" } else { "REC saved WAV" });
                                } else {
                                    if m.offline_mode { m.snap.clip_count += 1; }
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 15, .. });
                                    model_set_status(m, "Saved 15s DVR clip");
                                }
                                return loon_terminal::LoopAction.Draw;
                            }
                        }
                    }
                }
                if !m.zen_cassette && !m.show_help && m.screen == TuiScreen.EqAnalysis {
                    if !m.show_presets && !m.show_apo_drawer && tui_in_rect(m.eq_mode_rect, mx, my) {
                        tui_cycle_eq_mode(m);
                        return loon_terminal::LoopAction.Draw;
                    }
                    if !m.show_presets && !m.show_apo_drawer && tui_in_rect(m.eq_preamp_rect, mx, my) {
                        if is_dbl {
                            tui_begin_num_edit(m, NumEditTarget.EqPreamp, 0);
                        }
                        return loon_terminal::LoopAction.Draw;
                    }
                    if !m.show_presets && !m.show_apo_drawer && tui_in_rect(m.eq_preset_bar_rect, mx, my) {
                        let rx = mx - m.eq_preset_bar_rect.x;
                        for pi in 8 {
                            let x1 = if pi == 7 { min(TUI_EQ_PILL_X1[7], m.eq_preset_bar_rect.width) } else { TUI_EQ_PILL_X1[pi] };
                            if rx >= TUI_EQ_PILL_X0[pi] && rx < x1 {
                                if pi < 5 {
                                    tui_load_builtin_preset(m, pi);
                                } else if pi == 5 {
                                    m.snap.eq_bypass = !m.snap.eq_bypass;
                                    m.local_eq.set_bypass(m.snap.eq_bypass);
                                    model_recompute_curve(m);
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetBypass, arg_u8: 0, arg_bool: m.snap.eq_bypass, .. });
                                } else if pi == 6 {
                                    m.snap.eq_auto_preamp = !m.snap.eq_auto_preamp;
                                    if m.snap.eq_auto_preamp {
                                        tui_sync_auto_preamp_local(m);
                                        model_recompute_curve(m);
                                    }
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetAutoPreamp, arg_bool: m.snap.eq_auto_preamp, .. });
                                } else if m.eq_preset_bar_rect.width >= 68 {
                                    tui_cycle_eq_mode(m);
                                }
                                return loon_terminal::LoopAction.Draw;
                            }
                        }
                    }
                    if m.show_presets && tui_in_rect(m.eq_body_rect, mx, my) {
                        let total = 5 + clamp(m.presets.count, 0, 64);
                        let pidx = m.preset_list.offset + (my - m.eq_body_rect.y);
                        if pidx >= 0 && pidx < total {
                            m.preset_list.selected = pidx;
                            return loon_terminal::LoopAction.Draw;
                        }
                    } else if !m.show_presets && !m.show_apo_drawer && m.snap.eq_band_count > 0 {
                        if m.snap.eq_mode == 0 && tui_in_rect(m.eq_body_rect, mx, my) {
                            let rows_vis = max(1, m.eq_body_rect.height);
                            let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
                            let offset = clamp(m.selected_band - rows_vis / 2, 0, max(0, bc - rows_vis));
                            let idx = offset + (my - m.eq_body_rect.y);
                            if idx >= 0 && idx < bc {
                                m.selected_band = idx;
                                m.eq_table.row = idx;
                                if is_dbl {
                                    let rx = mx - m.eq_body_rect.x;
                                    let tgt = if rx >= 17 && rx < 28 {
                                        NumEditTarget.ParamFreq
                                    } else if rx >= 30 && rx < 38 {
                                        NumEditTarget.ParamQ
                                    } else {
                                        NumEditTarget.ParamGain
                                    };
                                    tui_begin_num_edit(m, tgt, idx);
                                }
                                return loon_terminal::LoopAction.Draw;
                            }
                        } else if m.snap.eq_mode != 0 && tui_in_rect(m.eq_body_rect, mx, my) {
                            let idx = tui_fader_band_at_x(m, mx);
                            if idx >= 0 {
                                m.selected_band = idx;
                                if is_dbl && my == m.eq_body_rect.y {
                                    tui_begin_num_edit(m, NumEditTarget.GraphicGain, idx);
                                }
                                return loon_terminal::LoopAction.Draw;
                            }
                        } else if tui_in_rect(m.eq_plot_rect, mx, my) {
                            let nx = clamp((mx - m.eq_plot_rect.x) / max(1.0, (m.eq_plot_rect.width - 1) * 1.0), 0.0, 1.0);
                            let ny = clamp(1.0 - 2.0 * ((my - m.eq_plot_rect.y) / max(1.0, (m.eq_plot_rect.height - 1) * 1.0)), -1.0, 1.0);
                            let qgain = ((clamp(ny * m.eq_y_span - m.snap.eq_preamp_db, -24.0, 24.0) * 2.0) as! i64) * 0.5;
                            let freq = clamp(20.0 * kometa_dsp::dsp_pow10(nx * 3.0), 20.0, 20000.0);
                            if m.snap.eq_mode != 0 {
                                var best:   i64 = 0;
                                var best_d: f64 = 1e12;
                                let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
                                for bi in bc {
                                    let d = abs(m.snap.eq_bands[bi].freq_hz - freq);
                                    if d < best_d { best_d = d; best = bi; }
                                }
                                m.selected_band = best;
                                var b = m.snap.eq_bands[best];
                                b.gain_db = qgain;
                                b.enabled = true;
                                tui_emit_band(m, best, b);
                            } else {
                                var b = m.snap.eq_bands[m.selected_band];
                                b.freq_hz = freq;
                                b.gain_db = qgain;
                                b.enabled = true;
                                tui_emit_band(m, m.selected_band, b);
                            }
                            return loon_terminal::LoopAction.Draw;
                        }
                    }
                }
                if !m.zen_cassette && !m.show_help && m.screen == TuiScreen.QueueSources {
                    if tui_in_rect(m.q_list_rect, mx, my) && m.snap.queue_window_len > 0 {
                        m.q_focus = QueueSubFocus.QueueList;
                        let n = clamp(m.snap.queue_window_len, 0, kometa_ipc::SNAPSHOT_QUEUE_CAP);
                        let row_idx = clamp(m.q_table.offset + (my - m.q_list_rect.y), 0, n - 1);
                        m.q_table.row = row_idx;
                        return loon_terminal::LoopAction.Draw;
                    }
                    if tui_in_rect(m.picker_rect, mx, my) && g_picker.entries.len > 0 {
                        m.q_focus = QueueSubFocus.FileBrowser;
                        g_picker.state.selected = clamp(g_picker.state.offset + (my - m.picker_rect.y), 0, g_picker.entries.len - 1);
                        return loon_terminal::LoopAction.Draw;
                    }
                    if tui_in_rect(m.url_rect, mx, my) {
                        m.q_focus = QueueSubFocus.UrlInput;
                        return loon_terminal::LoopAction.Draw;
                    }
                    if tui_in_rect(m.dsp_rect, mx, my) {
                        m.q_focus = QueueSubFocus.DspGen;
                        return loon_terminal::LoopAction.Draw;
                    }
                }
                if cancelled_num { return loon_terminal::LoopAction.Draw; }
            }
            return loon_terminal::LoopAction.Wait;
        },
        _ => { return loon_terminal::LoopAction.Wait; },
    }
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Keyboard and mouse input controller for `kometa-tui` across EQ, Visualizer, and Queue views.
namespace kometa_tui;

import std;
import os;
import loon from "nicodes/loon@v0.7.1";
import kometa from "..";
import kometa_ipc from "../ipc";

// Maps Russian ЙЦУКЕН Unicode codepoints (`а-я`, `ё`, `А-Я`, `Ё`) to QWERTY ASCII keys.
const CYR_LOWER_TO_QWERTY: i64[32] = [
    'f', ',', 'd', 'u', 'l', 't', ';', 'p', 'b', 'q', 'r', 'k', 'v', 'y', 'j', 'g',
    'h', 'c', 'n', 'e', 'a', '[', 'w', 'x', 'i', 'o', ']', 's', 'm', '\'', '.', 'z',
];
const CYR_UPPER_TO_QWERTY: i64[32] = [
    'F', '<', 'D', 'U', 'L', 'T', ':', 'P', 'B', 'Q', 'R', 'K', 'V', 'Y', 'J', 'G',
    'H', 'C', 'N', 'E', 'A', '{', 'W', 'X', 'I', 'O', '}', 'S', 'M', '"', '>', 'Z',
];

fn tui_cyrillic_to_latin(sc: i64) -> i64 {
    if sc >= 0x0430 && sc <= 0x044F { return CYR_LOWER_TO_QWERTY[sc - 0x0430]; }
    if sc >= 0x0410 && sc <= 0x042F { return CYR_UPPER_TO_QWERTY[sc - 0x0410]; }
    if sc == 0x0451 { return '`'; }
    if sc == 0x0401 { return '~'; }
    return 0;
}

fn tui_hotkey(key: loon_terminal::Key) -> i64 {
    if key.scalar > 0 && key.scalar < 128 { return key.scalar; }
    let b = tui_cyrillic_to_latin(key.scalar);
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

// Defense(embedded-nul): skips `%00` when percent-decoding dropped `file://` URIs.
// Cost: NUL bytes truncate downstream OS path checks when forwarded into C shims.
fn tui_append_pct_decoded(src: const u8[:], out: u8[>..]&) {
    let n = src.len;
    var i: i64 = 0;
    while i < n {
        if src[i] == '%' && i + 2 < n {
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
    // Quirk(Windows-console-drop): restores missing drive letters when drag-and-drop omits `C:`.
    // Cost: dropped local file paths fail to open when the terminal strips the drive prefix.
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
    let pay_len = payload.len;
    var count: i64     = 0;
    var i:     i64     = 0;
    var tok:   u8[>..] = [];
    while i < pay_len {
        while i < pay_len && tui_is_ws(payload[i]) { i += 1; }
        if i >= pay_len { break; }
        var seg_start = i;
        var seg_end = i;
        if payload[i] == '"' || payload[i] == '\'' {
            let q = payload[i];
            i += 1;
            seg_start = i;
            while i < pay_len && payload[i] != q { i += 1; }
            seg_end = i;
            if i < pay_len && payload[i] == q { i += 1; }
        } else {
            while i < pay_len && payload[i] != '\r' && payload[i] != '\n' { i += 1; }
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
        let tok = kometa_ipc::ipc_text(m.api_token[..], m.api_token_len);
        let _ = tui_ws_send_req(cmd, tok);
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
        // Defense(bounds-input): limits numeric edits to ASCII digits/signs/`k` and 16 bytes max.
        // Cost: stray control or Unicode characters corrupt frequency, Q, and gain parsing.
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

fn tui_eq_add_band(m: TuiModel&) -> bool {
    guard m.snap.eq_mode == 0 && m.snap.eq_band_count < kometa_dsp::EQ_MAX_BANDS else { return false; }
    let nb = kometa_dsp::EqBand {
        enabled: true,
        channel: kometa_dsp::EqChannel.All,
        kind:    kometa_dsp::BiquadKind.Peaking,
        freq_hz: 1000.0,
        q:       1.41,
        gain_db: 0.0,
    };
    let idx = m.local_eq.add_band(nb);
    guard idx >= 0 else { return false; }
    m.snap.eq_preset_len = 0;
    tui_sync_auto_preamp_local(m);
    model_recompute_curve(m);
    tui_sync_snap_bands_from_local(m);
    m.selected_band = idx;
    m.eq_table.row = idx;
    tui_emit(m, kometa_ipc::DaemonCmd {
        kind:      kometa_ipc::DaemonCmdKind.EqSetBand,
        arg_i64:   -1,
        arg_bool:  true,
        arg_u8_b:  0,
        arg_u8_c:  5,
        arg_f64:   1000.0,
        arg_f32:   1.41,
        arg_f64_b: 0.0,
        ..
    });
    return true;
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
    if ch == 'p' {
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
    if m.snap.eq_mode == 0 && (ch == 'i' || ch == '+' || key.code == loon_terminal::KeyCode.Insert) && bc < kometa_dsp::EQ_MAX_BANDS {
        let _ = tui_eq_add_band(m);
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
        let target_raw = if cur_n.widget == VisWidgetKind.WasmPlugin && cur_n.plugin_idx >= 0 && cur_n.plugin_idx < w_cnt {
            VIS_WIDGET_COUNT + cur_n.plugin_idx
        } else if cur_n.widget == VisWidgetKind.MilkDropSlot && cur_n.milk_idx >= 0 && cur_n.milk_idx < m_cnt {
            VIS_WIDGET_COUNT + w_cnt + cur_n.milk_idx
        } else {
            vis_widget_to_i64(cur_n.widget)
        };
        var slots: i64[>..] = [];
        tui_vis_picker_collect_widgets(tui_vis_rail_active(m), slots);
        m.vis_picker_sel = 0;
        for si in slots.len {
            if slots[si] == target_raw {
                m.vis_picker_sel = si;
                break;
            }
        }
    }
}

fn tui_apply_vis_picker_sel(m: TuiModel&) {
    let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
    if m.vis_picker_tab == 0 {
        var slots: i64[>..] = [];
        tui_vis_picker_collect_widgets(tui_vis_rail_active(m), slots);
        guard slots.len > 0 else {
            m.show_vis_picker = false;
            return;
        }
        let sel = clamp(m.vis_picker_sel, 0, slots.len - 1);
        let raw = slots[sel];
        let w_cnt = clamp(g_wasm_reg.count, 0, VIS_PLUGIN_MAX_FILES);
        if raw < VIS_WIDGET_COUNT {
            m.vis_layout.nodes[al].widget = vis_widget_from_i64(raw);
            m.vis_layout.dirty_save = true;
            model_set_status(m, str("Widget: ", vis_widget_title(m.vis_layout.nodes[al].widget)));
        } else if raw < VIS_WIDGET_COUNT + w_cnt {
            let pidx = raw - VIS_WIDGET_COUNT;
            m.vis_layout.nodes[al].widget = VisWidgetKind.WasmPlugin;
            m.vis_layout.nodes[al].plugin_idx = pidx as! i16;
            m.vis_layout.dirty_save = true;
            model_set_status(m, str("WASM: ", vis_plugin_entry_name(g_wasm_reg.entries[pidx])));
        } else {
            let midx = raw - VIS_WIDGET_COUNT - w_cnt;
            m.vis_layout.nodes[al].widget = VisWidgetKind.MilkDropSlot;
            m.vis_layout.nodes[al].milk_idx = midx as! i16;
            m.vis_layout.dirty_save = true;
            model_set_status(m, str("MilkDrop: ", milk_preset_entry_name(g_milk_reg.entries[midx])));
        }
    } else if m.vis_picker_tab == 1 {
        let sel = clamp(m.vis_picker_sel, 0, VIS_PRESET_COUNT - 1);
        let p = vis_preset_from_i64(sel);
        vis_layout_apply_preset(m.vis_layout, p);
        model_set_status(m, str("Layout: ", vis_preset_name(p)));
    } else {
        let total = tui_vis_picker_count_for(m, 2);
        let sel = clamp(m.vis_picker_sel, 0, max(0, total - 1));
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
    if g_ui_hits.hit_id(mx, my) == "vis_picker_close" {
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
        let list_h: i64 = max(1, box.height - 1);
        let total = tui_vis_picker_count_for(m, m.vis_picker_tab);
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
    let total = tui_vis_picker_count_for(m, m.vis_picker_tab);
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

fn tui_cycle_active_vis_widget(m: TuiModel&, delta: i64) -> bool {
    let al = clamp(m.vis_layout.active_leaf as i64, 0, VIS_MAX_NODES - 1);
    guard m.vis_layout.nodes[al].kind == VisNodeKind.Leaf else { return false; }
    for _ in VIS_WIDGET_COUNT {
        if !vis_layout_cycle_widget(m.vis_layout, delta) { return false; }
        let w = m.vis_layout.nodes[al].widget;
        if tui_vis_widget_cyclable(m, w) {
            model_set_status(m, str("Widget: ", vis_widget_title(w)));
            return true;
        }
    }
    return true;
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
            if tui_cycle_active_vis_widget(m, 1) { return loon_terminal::LoopAction.Draw; }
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
        guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_SEEK) else {
            model_set_status(m, "Seek disabled by active source");
            return loon_terminal::LoopAction.Draw;
        }
        let ms: i64 = if key.code == loon_terminal::KeyCode.Left { -5000 } else { 5000 };
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SeekRelMs, arg_i64: ms, .. });
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_sync_browser_path_buf(m: TuiModel&) {
    kometa_ipc::ipc_set_text16(m.browser_path_buf, m.browser_path_len, g_path_editor.value[..]);
}

fn tui_begin_browser_path_edit(m: TuiModel&) {
    tui_browser_ensure_ready(m);
    m.q_focus = QueueSubFocus.BrowserPath;
    m.browser_path_edit = true;
    let init_p = if g_browser.in_drives { "" } else { g_browser.dir[..] };
    loon::editor_set(g_path_editor, init_p, loon::EditorOptions { max_bytes: 255, focused: true, .. });
    tui_sync_browser_path_buf(m);
}

fn tui_browser_activate_selected(m: TuiModel&) {
    tui_browser_ensure_ready(m);
    guard g_browser.selected >= 0 && g_browser.selected < g_browser.entries.len else { return; }
    let e = g_browser.entries[g_browser.selected];
    let nm = g_browser.names[e.start..e.end];
    if e.is_up {
        tui_browser_go_up(m);
        return;
    }
    if e.is_drv {
        let _ = tui_browser_open_dir(m, nm, true);
        return;
    }
    var full: u8[>..] = [];
    tui_browser_join(g_browser.dir[..], nm, full);
    if e.is_dir {
        let _ = tui_browser_open_dir(m, full[..], true);
        return;
    }
    if full.len > 0 && full.len <= 256 {
        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
        kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, full[..]);
        tui_emit(m, cmd);
        model_set_status(m, "Opened file");
    } else {
        model_set_status(m, "Path too long (>256)");
    }
}

fn tui_playlist_load_sel(m: TuiModel&) {
    let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
    guard pl_n > 0 && m.pl_sel >= 0 && m.pl_sel < pl_n else { return; }
    let nm = kometa_ipc::ipc_text(m.playlists.names[m.pl_sel][..], m.playlists.lens[m.pl_sel]);
    guard nm.len > 0 else { return; }
    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistLoad, .. };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, nm);
    tui_emit(m, cmd);
    if m.offline_mode {
        kometa_ipc::ipc_set_text8(m.playlists.active, m.playlists.active_len, nm);
        kometa_ipc::ipc_set_text8(m.snap.active_playlist, m.snap.active_playlist_len, nm);
    }
    model_set_status(m, str("Loaded playlist: ", nm));
}

fn tui_open_playlist_modal(m: TuiModel&, save_cur: bool = true) {
    m.q_focus = QueueSubFocus.Playlists;
    m.browser_path_edit = false;
    m.pl_creating = true;
    m.pl_modal_open = true;
    m.pl_save_current = save_cur;
    m.pl_input_len = 0;
    loon::editor_set(g_pl_editor, "", loon::EditorOptions { max_bytes: kometa_ipc::PLAYLIST_NAME_CAP, focused: true, .. });
}

fn tui_close_playlist_modal(m: TuiModel&) {
    m.pl_creating = false;
    m.pl_modal_open = false;
    m.pl_input_len = 0;
    g_pl_editor.value.clear();
    g_pl_editor.caret = 0;
}

fn tui_commit_playlist_modal(m: TuiModel&, save_cur: bool) {
    let nm = if g_pl_editor.value.len > 0 {
        g_pl_editor.value[..]
    } else {
        kometa_ipc::ipc_text(m.pl_input, m.pl_input_len)
    };
    if nm.len > 0 {
        var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistNewPreserve, .. };
        kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, nm);
        tui_emit(m, cmd);
        if save_cur {
            var sv = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistSave, .. };
            kometa_ipc::ipc_set_text16(sv.text, sv.text_len, nm);
            tui_emit(m, sv);
        }
        if m.offline_mode {
            var found: i64 = -1;
            let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
            for pi in pl_n {
                if kometa_ipc::ipc_text(m.playlists.names[pi][..], m.playlists.lens[pi]) == nm {
                    found = pi;
                    break;
                }
            }
            if found < 0 && pl_n < kometa_ipc::PLAYLIST_LIST_CAP {
                kometa_ipc::ipc_set_text8(m.playlists.names[pl_n][..], m.playlists.lens[pl_n], nm);
                m.playlists.count = pl_n + 1;
                found = pl_n;
            }
            if found >= 0 { m.pl_sel = found; }
            kometa_ipc::ipc_set_text8(m.playlists.active, m.playlists.active_len, nm);
            kometa_ipc::ipc_set_text8(m.snap.active_playlist, m.snap.active_playlist_len, nm);
        }
        let st_msg: u8[>..] = if save_cur { str("Created + saved: ", nm) } else { str("Created empty: ", nm) };
        model_set_status(m, st_msg[..]);
    }
    tui_close_playlist_modal(m);
}

fn tui_playlist_save_cur(m: TuiModel&) {
    let act_a = kometa_ipc::ipc_text(m.playlists.active, m.playlists.active_len);
    let act_b = kometa_ipc::ipc_text(m.snap.active_playlist, m.snap.active_playlist_len);
    let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
    var nm: u8[>..] = [];
    if act_a.len > 0 {
        nm.append(act_a);
    } else if act_b.len > 0 {
        nm.append(act_b);
    } else if pl_n > 0 && m.pl_sel >= 0 && m.pl_sel < pl_n {
        nm.append(kometa_ipc::ipc_text(m.playlists.names[m.pl_sel][..], m.playlists.lens[m.pl_sel]));
    }
    if nm.len == 0 {
        tui_open_playlist_modal(m, true);
        return;
    }
    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistSave, .. };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, nm[..]);
    tui_emit(m, cmd);
    model_set_status(m, str("Saved playlist: ", nm[..]));
}

fn tui_playlist_delete_sel(m: TuiModel&) {
    let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
    guard pl_n > 0 && m.pl_sel >= 0 && m.pl_sel < pl_n else { return; }
    let nm = kometa_ipc::ipc_text(m.playlists.names[m.pl_sel][..], m.playlists.lens[m.pl_sel]);
    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.PlaylistDelete, .. };
    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, nm);
    tui_emit(m, cmd);
    if m.offline_mode {
        let act_a = kometa_ipc::ipc_text(m.playlists.active, m.playlists.active_len);
        if act_a == nm { m.playlists.active_len = 0; m.snap.active_playlist_len = 0; }
        for j in m.pl_sel..(pl_n - 1) {
            m.playlists.names[j] = m.playlists.names[j + 1];
            m.playlists.lens[j] = m.playlists.lens[j + 1];
        }
        m.playlists.count = pl_n - 1;
        m.pl_sel = clamp(m.pl_sel, 0, max(0, m.playlists.count - 1));
    }
    model_set_status(m, "Deleted playlist");
}

fn tui_handle_dsp_shortcut(m: TuiModel&, ch: i64) -> bool {
    if ch == 'w' {
        m.snap.pitch_preserve = !m.snap.pitch_preserve;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetPitchPreserve, arg_bool: m.snap.pitch_preserve, .. });
        return true;
    }
    if ch == 'c' {
        guard model_policy_allows_crossfade(m) else {
            model_set_status(m, "Crossfade disabled by active source policy");
            return true;
        }
        m.snap.crossfade_curve = if m.snap.crossfade_curve == 0 { 1 } else { 0 };
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfadeCurve, arg_u8: m.snap.crossfade_curve, .. });
        return true;
    }
    if ch == '{' || ch == '}' {
        guard model_policy_allows_crossfade(m) else {
            model_set_status(m, "Crossfade disabled by active source policy");
            return true;
        }
        let step: i64 = if ch == '{' { -500 } else { 500 };
        let next_ms = clamp(m.snap.crossfade_ms + step, 0, 12000);
        m.snap.crossfade_ms = next_ms as! u32;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetCrossfade, arg_i64: next_ms, arg_u8: 255, .. });
        return true;
    }
    if ch == 'l' {
        m.snap.lufs_norm = !m.snap.lufs_norm;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetLufsNorm, arg_bool: m.snap.lufs_norm, .. });
        return true;
    }
    if ch == 'k' {
        m.snap.limiter_enabled = !m.snap.limiter_enabled;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetLimiter, arg_bool: m.snap.limiter_enabled, .. });
        return true;
    }
    if ch == 't' {
        m.snap.silence_trim = !m.snap.silence_trim;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetSilenceTrim, arg_bool: m.snap.silence_trim, .. });
        return true;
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
        return true;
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
        return true;
    }
    return false;
}

fn tui_handle_pl_creating_key(
    m:       TuiModel&,
    event:   loon_terminal::Event,
    payload: const u8[:],
    key:     loon_terminal::Key,
) -> loon_terminal::LoopAction {
    if key.code == loon_terminal::KeyCode.Escape {
        tui_close_playlist_modal(m);
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Tab {
        m.pl_save_current = !m.pl_save_current;
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Enter {
        tui_commit_playlist_modal(m, m.pl_save_current);
        return loon_terminal::LoopAction.Draw;
    }
    if loon::editor_handle(g_pl_editor, event, payload, loon::EditorOptions { max_bytes: kometa_ipc::PLAYLIST_NAME_CAP, focused: true, .. }) {
        kometa_ipc::ipc_set_text8(m.pl_input, m.pl_input_len, g_pl_editor.value[..]);
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_browser_path_key(
    m:       TuiModel&,
    event:   loon_terminal::Event,
    payload: const u8[:],
    key:     loon_terminal::Key,
) -> loon_terminal::LoopAction {
    if key.code == loon_terminal::KeyCode.Escape {
        m.browser_path_edit = false;
        m.q_focus = QueueSubFocus.FileBrowser;
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Enter {
        var clean: u8[>..] = [];
        tui_clean_dropped_uri(g_path_editor.value[..], clean);
        if clean[..] == "Drives" || clean[..] == "drives" {
            tui_browser_open_drives(m);
            m.browser_path_edit = false;
            m.q_focus = QueueSubFocus.FileBrowser;
        } else if clean.len > 0 && is_dir(clean[..]) && tui_browser_open_dir(m, clean[..], true) {
            m.browser_path_edit = false;
            m.q_focus = QueueSubFocus.FileBrowser;
        } else if clean.len > 0 && clean.len <= 256 && file_exists(clean[..]) {
            var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueOpenUri, .. };
            kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, clean[..]);
            tui_emit(m, cmd);
            var pdir: u8[>..] = [];
            if tui_browser_parent_dir(clean[..], pdir) { let _ = tui_browser_open_dir(m, pdir[..], true); }
            m.browser_path_edit = false;
            m.q_focus = QueueSubFocus.FileBrowser;
            model_set_status(m, "Opened path");
        } else {
            model_set_status(m, "Path not found");
        }
        return loon_terminal::LoopAction.Draw;
    }
    let _ = loon::editor_handle(g_path_editor, event, payload, loon::EditorOptions { max_bytes: 255, focused: true, .. });
    tui_sync_browser_path_buf(m);
    return loon_terminal::LoopAction.Draw;
}

fn tui_handle_playlists_key(m: TuiModel&, key: loon_terminal::Key, ch: i64) -> loon_terminal::LoopAction {
    let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
    if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down {
        if pl_n > 0 {
            let d: i64 = if key.code == loon_terminal::KeyCode.Up { -1 } else { 1 };
            m.pl_sel = clamp(m.pl_sel + d, 0, pl_n - 1);
            return loon_terminal::LoopAction.Draw;
        }
        return loon_terminal::LoopAction.Wait;
    }
    if key.code == loon_terminal::KeyCode.Enter {
        tui_playlist_load_sel(m);
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'c' || ch == '+' {
        tui_open_playlist_modal(m, true);
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 's' {
        tui_playlist_save_cur(m);
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'x' || key.code == loon_terminal::KeyCode.Delete {
        tui_playlist_delete_sel(m);
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_browser_key(m: TuiModel&, key: loon_terminal::Key, ch: i64) -> loon_terminal::LoopAction {
    tui_browser_ensure_ready(m);
    let bn = g_browser.entries.len;
    if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down
        || key.code == loon_terminal::KeyCode.PageUp || key.code == loon_terminal::KeyCode.PageDown
    {
        guard bn > 0 else { return loon_terminal::LoopAction.Wait; }
        let page = max(1, m.q_browser_rect.height as i64);
        let d: i64 = if key.code == loon_terminal::KeyCode.Up {
            -1
        } else if key.code == loon_terminal::KeyCode.Down {
            1
        } else if key.code == loon_terminal::KeyCode.PageUp {
            -page
        } else {
            page
        };
        g_browser.selected = clamp(g_browser.selected + d, 0, bn - 1);
        m.browser_marquee_gen = m.ui_tick;
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Backspace {
        tui_browser_go_up(m);
        return loon_terminal::LoopAction.Draw;
    }
    if key.code == loon_terminal::KeyCode.Enter {
        tui_browser_activate_selected(m);
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'f' {
        m.browser_filter_all = !m.browser_filter_all;
        tui_browser_refresh(m);
        m.browser_marquee_gen = m.ui_tick;
        model_set_status(m, if m.browser_filter_all { "Filter: All files" } else { "Filter: Media only" });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'd' {
        tui_browser_open_drives(m);
        return loon_terminal::LoopAction.Draw;
    }
    if (ch == 'a' || ch == 'B') && g_browser.selected >= 0 && g_browser.selected < bn {
        if ch == 'B' && !model_policy_allows_crossfade(m) {
            model_set_status(m, "Deck B cue disabled by active source policy");
            return loon_terminal::LoopAction.Draw;
        }
        if ch == 'a' && !model_policy_allows_queue_edit(m) {
            model_set_status(m, "Queue edit disabled by active source");
            return loon_terminal::LoopAction.Draw;
        }
        let e = g_browser.entries[g_browser.selected];
        guard !e.is_up && !e.is_drv else { return loon_terminal::LoopAction.Wait; }
        var full: u8[>..] = [];
        tui_browser_join(g_browser.dir[..], g_browser.names[e.start..e.end], full);
        if e.is_dir && ch == 'a' {
            var paths: u8[>..]  = [];
            var spans: i64[>..] = [];
            tui_browser_list_media_in_dir(full[..], paths, spans);
            let cnt = spans.len / 2;
            for fi in cnt {
                var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
                kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, paths[spans[fi * 2]..spans[fi * 2 + 1]]);
                tui_emit(m, cmd);
            }
            if cnt > 0 {
                let msg = str("Queued ", cnt, " folder tracks");
                model_set_status(m, msg[..]);
            } else {
                model_set_status(m, "No media files in folder");
            }
            return loon_terminal::LoopAction.Draw;
        }
        if !e.is_dir {
            if full.len <= 256 {
                if ch == 'B' {
                    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. };
                    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, full[..]);
                    m.snap.cued_active = true;
                    kometa_ipc::ipc_set_text8(m.snap.cued_title, m.snap.cued_title_len, g_browser.names[e.start..e.end]);
                    tui_emit(m, cmd);
                    model_set_status(m, "Cued Deck B");
                } else {
                    var cmd = kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueAddUri, .. };
                    kometa_ipc::ipc_set_text16(cmd.text, cmd.text_len, full[..]);
                    tui_emit(m, cmd);
                    model_set_status(m, "Added to queue");
                }
            } else {
                model_set_status(m, "Path too long (>256)");
            }
            return loon_terminal::LoopAction.Draw;
        }
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_queue_list_key(m: TuiModel&, key: loon_terminal::Key, ch: i64) -> loon_terminal::LoopAction {
    let n = tui_queue_len(m);
    guard n > 0 else { return loon_terminal::LoopAction.Wait; }
    m.q_table.row = clamp(m.q_table.row, 0, n - 1);
    let start_idx = tui_queue_start_idx(m);
    let abs_idx = start_idx + m.q_table.row;

    let is_move_up = ch == 'K' || ((key.modifiers.shift || key.modifiers.alt) && key.code == loon_terminal::KeyCode.Up);
    let is_move_dn = ch == 'J' || ((key.modifiers.shift || key.modifiers.alt) && key.code == loon_terminal::KeyCode.Down);
    if is_move_up || is_move_dn {
        guard model_policy_allows_queue_edit(m) else {
            model_set_status(m, "Queue reorder disabled by active source");
            return loon_terminal::LoopAction.Draw;
        }
        let max_q = max(0, max(tui_queue_total_count(m), n) - 1);
        let dst_idx = clamp(if is_move_up { abs_idx - 1 } else { abs_idx + 1 }, 0, max_q);
        if dst_idx != abs_idx {
            tui_queue_local_move(m, abs_idx, dst_idx);
            m.q_table.row = clamp(m.q_table.row + (dst_idx - abs_idx), 0, n - 1);
            m.sel_marquee_gen = m.ui_tick;
            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueMove, arg_i64: abs_idx, arg_i64_b: dst_idx, .. });
        }
        return loon_terminal::LoopAction.Draw;
    }

    if key.code == loon_terminal::KeyCode.Up || key.code == loon_terminal::KeyCode.Down
        || key.code == loon_terminal::KeyCode.PageUp || key.code == loon_terminal::KeyCode.PageDown
    {
        let page = max(1, m.q_list_rect.height as i64);
        let d: i64 = if key.code == loon_terminal::KeyCode.Up {
            -1
        } else if key.code == loon_terminal::KeyCode.Down {
            1
        } else if key.code == loon_terminal::KeyCode.PageUp {
            -page
        } else {
            page
        };
        m.q_table.row = clamp(m.q_table.row + d, 0, n - 1);
        m.sel_marquee_gen = m.ui_tick;
        return loon_terminal::LoopAction.Draw;
    }

    if key.code == loon_terminal::KeyCode.Enter {
        guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_QUEUE) else {
            model_set_status(m, "Queue jump disabled by active source");
            return loon_terminal::LoopAction.Draw;
        }
        m.sel_marquee_gen = m.ui_tick;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueJumpIndex, arg_i64: abs_idx, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'x' || key.code == loon_terminal::KeyCode.Delete {
        guard model_policy_allows_queue_edit(m) else {
            model_set_status(m, "Queue remove disabled by active source");
            return loon_terminal::LoopAction.Draw;
        }
        m.sel_marquee_gen = m.ui_tick;
        tui_queue_local_remove(m, abs_idx);
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueRemoveAt, arg_i64: abs_idx, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'X' {
        guard model_policy_allows_queue_edit(m) else {
            model_set_status(m, "Queue clear disabled by active source");
            return loon_terminal::LoopAction.Draw;
        }
        m.q_table.row = 0;
        m.q_table.offset = 0;
        m.q_scroll = 0;
        m.sel_marquee_gen = m.ui_tick;
        tui_queue_local_clear(m);
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueClear, .. });
        return loon_terminal::LoopAction.Draw;
    }
    if ch == 'B' {
        guard model_policy_allows_crossfade(m) else {
            model_set_status(m, "Deck B cue disabled by active source policy");
            return loon_terminal::LoopAction.Draw;
        }
        let qv = tui_queue_entry_at(m, m.q_table.row);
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
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_queue_key(m: TuiModel&, event: loon_terminal::Event, payload: const u8[:], key: loon_terminal::Key) -> loon_terminal::LoopAction {
    let ch = tui_hotkey(key);
    if m.show_dsp_modal {
        if key.code == loon_terminal::KeyCode.Escape || ch == 'D' || ch == 'X' {
            m.show_dsp_modal = false;
            return loon_terminal::LoopAction.Draw;
        }
        if tui_handle_dsp_shortcut(m, ch) { return loon_terminal::LoopAction.Draw; }
        return loon_terminal::LoopAction.Wait;
    }
    if m.pl_creating || m.pl_modal_open {
        return tui_handle_pl_creating_key(m, event, payload, key);
    }
    if key.code == loon_terminal::KeyCode.Tab {
        m.browser_path_edit = false;
        let rev = key.modifiers.shift;
        let next_f = if !rev {
            match m.q_focus {
                QueueList => QueueSubFocus.Playlists,
                Playlists => QueueSubFocus.FileBrowser,
                FileBrowser => QueueSubFocus.BrowserPath,
                BrowserPath => QueueSubFocus.UrlInput,
                UrlInput, DspGen => QueueSubFocus.QueueList,
            }
        } else {
            match m.q_focus {
                QueueList => QueueSubFocus.UrlInput,
                UrlInput => QueueSubFocus.BrowserPath,
                BrowserPath => QueueSubFocus.FileBrowser,
                FileBrowser => QueueSubFocus.Playlists,
                Playlists, DspGen => QueueSubFocus.QueueList,
            }
        };
        if next_f == QueueSubFocus.BrowserPath {
            tui_begin_browser_path_edit(m);
        } else {
            m.q_focus = next_f;
        }
        return loon_terminal::LoopAction.Draw;
    }

    if m.browser_path_edit || m.q_focus == QueueSubFocus.BrowserPath {
        return tui_handle_browser_path_key(m, event, payload, key);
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

    if ch == 'D' {
        m.show_dsp_modal = !m.show_dsp_modal;
        return loon_terminal::LoopAction.Draw;
    }
    if m.q_focus == QueueSubFocus.Playlists {
        let act = tui_handle_playlists_key(m, key, ch);
        if act != loon_terminal::LoopAction.Wait { return act; }
    } else if m.q_focus == QueueSubFocus.FileBrowser {
        let act = tui_handle_browser_key(m, key, ch);
        if act != loon_terminal::LoopAction.Wait { return act; }
    } else if m.q_focus == QueueSubFocus.QueueList {
        let act = tui_handle_queue_list_key(m, key, ch);
        if act != loon_terminal::LoopAction.Wait { return act; }
    } else if m.q_focus == QueueSubFocus.DspGen && ch == 'B' && m.snap.cued_active {
        m.snap.cued_active = false;
        m.snap.cued_title_len = 0;
        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckCueUri, .. });
        model_set_status(m, "Cleared Deck B cue");
        return loon_terminal::LoopAction.Draw;
    }

    if ch == 's' {
        return tui_handle_focus_hit(m, "transport_shuffle", 0);
    }
    if ch == 'r' {
        return tui_handle_focus_hit(m, "transport_repeat", 0);
    }
    if tui_handle_dsp_shortcut(m, ch) { return loon_terminal::LoopAction.Draw; }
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

fn tui_seek_from_mouse(m: TuiModel&, mx: i32) -> bool {
    guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_SEEK) else {
        model_set_status(m, "Seek disabled by active source");
        return false;
    }
    let dur_ms = model_effective_dur_ms(m);
    guard dur_ms > 0 && m.seek_rect.width >= 2 else { return false; }
    let rel = mx - m.seek_rect.x;
    let frac = clamp((rel * 1.0) / ((m.seek_rect.width - 1) * 1.0), 0.0, 1.0);
    let target_ms = (frac * (dur_ms * 1.0) + 0.5) as! i64;
    if m.snap.ext_active {
        m.snap.ext_pos_ms = target_ms as! u64;
        m.snap.ext_sync_mono_ms = model_now_mono_ms(m);
    } else {
        m.snap.position_ms = target_ms as! u64;
        m.vis.position_ms = m.snap.position_ms;
    }
    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SeekAbsMs, arg_i64: target_ms, .. });
    return true;
}

fn tui_eq_plot_apply_mouse(m: TuiModel&, mx: i32, my: i32) -> bool {
    guard m.eq_plot_rect.width >= 2 && m.eq_plot_rect.height >= 2 && m.snap.eq_band_count > 0 else { return false; }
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
    return true;
}

fn tui_eq_fader_apply_mouse(m: TuiModel&, mx: i32, my: i32, select_col: bool) -> bool {
    let bc = clamp(m.snap.eq_band_count, 0, kometa_dsp::EQ_MAX_BANDS);
    guard bc > 0 else { return false; }
    let idx = if select_col { tui_fader_band_at_x(m, mx) } else { m.selected_band };
    guard idx >= 0 && idx < bc else { return false; }
    if select_col {
        m.selected_band = idx;
    }
    guard m.eq_fader_h >= 2 else { return select_col; }
    if select_col && (my < m.eq_fader_y0 || my >= m.eq_fader_y0 + m.eq_fader_h) {
        return true;
    }
    let yc = clamp(my, m.eq_fader_y0, m.eq_fader_y0 + m.eq_fader_h - 1);
    let mid_row = m.eq_fader_h / 2;
    let y_mid = m.eq_fader_y0 + mid_row;
    let span = max(6.0, m.eq_fader_span);
    var raw_g: f64 = 0.0;
    if yc < y_mid {
        raw_g = (((y_mid - yc) * 1.0) / max(1.0, mid_row * 1.0)) * span;
    } else if yc > y_mid {
        let dn_rows = max(1, m.eq_fader_h - 1 - mid_row);
        raw_g = -((((yc - y_mid) * 1.0) / (dn_rows * 1.0)) * span);
    }
    let round_half = ((raw_g * 2.0 + (if raw_g >= 0.0 { 0.5 } else { -0.5 })) as! i64) * 0.5;
    let qgain = clamp(round_half, -24.0, 24.0);
    var b = m.snap.eq_bands[idx];
    b.gain_db = qgain;
    b.enabled = true;
    tui_emit_band(m, idx, b);
    return true;
}

fn tui_handle_dsp_modal_mouse(m: TuiModel&, mx: i32, my: i32) -> loon_terminal::LoopAction {
    if !tui_in_rect(m.q_dsp_modal_rect, mx, my) || tui_in_rect(m.q_dsp_close_rect, mx, my) {
        m.show_dsp_modal = false;
        return loon_terminal::LoopAction.Draw;
    }
    for ci in 12 {
        if tui_in_rect(m.q_dsp_ctrl_rects[ci], mx, my) {
            if ci == 0 { let _ = tui_handle_dsp_shortcut(m, 'w'); }
            else if ci == 1 { let _ = tui_handle_dsp_shortcut(m, 'l'); }
            else if ci == 2 { let _ = tui_handle_dsp_shortcut(m, 'k'); }
            else if ci == 3 { let _ = tui_handle_dsp_shortcut(m, 't'); }
            else if ci == 4 { let _ = tui_handle_dsp_shortcut(m, 'c'); }
            else if ci == 5 {
                let half = m.q_dsp_ctrl_rects[5].x + m.q_dsp_ctrl_rects[5].width / 2;
                let _ = tui_handle_dsp_shortcut(m, if mx < half { '{' } else { '}' });
            } else if ci == 6 {
                m.snap.vis_tap_pre_eq = !m.snap.vis_tap_pre_eq;
                tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVisTapPreEq, arg_bool: m.snap.vis_tap_pre_eq, .. });
            } else if ci == 7 { let _ = tui_handle_dsp_shortcut(m, 'g'); }
            else if ci == 8 { let _ = tui_handle_dsp_shortcut(m, 'G'); }
            else if ci == 9 {
                if model_policy_allows_record(m) {
                    m.snap.recording = !m.snap.recording;
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, .. });
                    model_set_status(m, if m.snap.recording { "REC ON" } else { "REC saved WAV" });
                } else {
                    model_set_status(m, "Recording disabled by active source policy");
                }
            } else if ci == 10 {
                if model_policy_allows_dvr(m) {
                    if m.offline_mode { m.snap.clip_count += 1; }
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 15, .. });
                    model_set_status(m, "Saved 15s DVR clip");
                } else {
                    model_set_status(m, "DVR clip disabled by active source policy");
                }
            } else if ci == 11 {
                if model_policy_allows_crossfade(m) {
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckSwap, .. });
                    model_set_status(m, if m.snap.cued_active { "Swap A <-> B" } else { "Swap A/B sent" });
                } else {
                    model_set_status(m, "Deck swap disabled by active source policy");
                }
            }
            return loon_terminal::LoopAction.Draw;
        }
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_scroll_list_pane(
    n:          i64,
    vis_rows:   i64,
    up:         bool,
    ui_tick:    u64,
    scroll:     i64&,
    selected:   i64&,
    marquee_gn: u64&,
) {
    guard n > 0 else { return; }
    let d:    i64 = if up { -3 } else { 3 };
    let step: i64 = if up { -1 } else { 1 };
    let max_off = max(0, n - vis_rows);
    let prev_off = scroll;
    scroll = clamp(scroll + d, 0, max_off);
    if max_off == 0 || scroll == prev_off {
        let prev_row = selected;
        selected = clamp(selected + step, 0, n - 1);
        if selected != prev_row { marquee_gn = ui_tick; }
    } else if selected < scroll {
        selected = scroll;
        marquee_gn = ui_tick;
    } else if selected >= scroll + vis_rows {
        selected = clamp(scroll + vis_rows - 1, 0, n - 1);
        marquee_gn = ui_tick;
    }
}

fn tui_handle_queue_mouse_scroll(m: TuiModel&, mx: i32, my: i32, up: bool) -> bool {
    if tui_in_rect(m.q_list_rect, mx, my) {
        let n = tui_queue_len(m);
        let vis_rows = max(1, m.q_list_rect.height as i64);
        tui_scroll_list_pane(n, vis_rows, up, m.ui_tick, m.q_scroll, m.q_table.row, m.sel_marquee_gen);
        m.q_table.offset = m.q_scroll;
        return true;
    }
    if tui_in_rect(m.q_browser_rect, mx, my) {
        tui_browser_ensure_ready(m);
        let bn = g_browser.entries.len;
        let vis_rows = max(1, m.q_browser_rect.height as i64);
        tui_scroll_list_pane(bn, vis_rows, up, m.ui_tick, m.browser_scroll, g_browser.selected, m.browser_marquee_gen);
        g_browser.offset = m.browser_scroll;
        return true;
    }
    if tui_in_rect(m.q_pl_list_rect, mx, my) && m.playlists.count > 0 {
        let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
        m.pl_sel = clamp(m.pl_sel + (if up { -1 } else { 1 }), 0, pl_n - 1);
        return true;
    }
    return false;
}

fn tui_handle_queue_mouse_press(m: TuiModel&, mx: i32, my: i32, is_dbl: bool) -> loon_terminal::LoopAction {
    if tui_in_rect(m.q_div_rect, mx, my) {
        if is_dbl {
            m.q_split_pct = VIS_Q_SPLIT_DEFAULT;
            m.mouse_drag = MouseDragTarget.None;
            model_save_prefs_to_layout(m);
            if m.vis_cfg_len > 0 {
                let _ = vis_layout_save_json(m.vis_layout, m.vis_cfg_path[..m.vis_cfg_len]);
                m.vis_layout.dirty_save = false;
            }
        } else {
            m.mouse_drag = MouseDragTarget.QueueDivider;
            m.q_drag_start_x = mx;
            m.q_drag_start_pct = m.q_split_pct;
        }
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_rdiv_rect, mx, my) {
        if is_dbl {
            m.q_right_split_pct = VIS_Q_RIGHT_SPLIT_DEFAULT;
            m.mouse_drag = MouseDragTarget.None;
            model_save_prefs_to_layout(m);
            if m.vis_cfg_len > 0 {
                let _ = vis_layout_save_json(m.vis_layout, m.vis_cfg_path[..m.vis_cfg_len]);
                m.vis_layout.dirty_save = false;
            }
        } else {
            m.mouse_drag = MouseDragTarget.QueueRightDivider;
            m.q_drag_start_y = my;
            m.q_drag_start_pct = m.q_right_split_pct;
        }
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_rep_rect, mx, my) {
        return tui_handle_focus_hit(m, "transport_repeat", 0);
    }
    if tui_in_rect(m.q_shuf_rect, mx, my) {
        return tui_handle_focus_hit(m, "transport_shuffle", 0);
    }
    if tui_in_rect(m.q_cover_rect, mx, my) || g_ui_hits.hit_id(mx, my) == "np_focus" {
        m.show_dsp_modal = false;
        m.show_focus = true;
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_dsp_btn_rect, mx, my) {
        m.show_dsp_modal = !m.show_dsp_modal;
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_drives_btn_rect, mx, my) {
        m.q_focus = QueueSubFocus.FileBrowser;
        m.browser_path_edit = false;
        tui_browser_open_drives(m);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_music_btn_rect, mx, my) {
        m.q_focus = QueueSubFocus.FileBrowser;
        m.browser_path_edit = false;
        tui_browser_open_music(m);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_home_btn_rect, mx, my) {
        m.q_focus = QueueSubFocus.FileBrowser;
        m.browser_path_edit = false;
        tui_browser_open_home(m);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_all_btn_rect, mx, my) {
        m.q_focus = QueueSubFocus.FileBrowser;
        m.browser_path_edit = false;
        m.browser_filter_all = !m.browser_filter_all;
        tui_browser_refresh(m);
        m.browser_marquee_gen = m.ui_tick;
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_path_rect, mx, my) {
        tui_begin_browser_path_edit(m);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_pl_new_rect, mx, my) {
        tui_open_playlist_modal(m, true);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_pl_load_rect, mx, my) {
        m.q_focus = QueueSubFocus.Playlists;
        m.browser_path_edit = false;
        tui_playlist_load_sel(m);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_pl_save_rect, mx, my) {
        m.q_focus = QueueSubFocus.Playlists;
        m.browser_path_edit = false;
        tui_playlist_save_cur(m);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_pl_del_rect, mx, my) {
        m.q_focus = QueueSubFocus.Playlists;
        m.browser_path_edit = false;
        tui_playlist_delete_sel(m);
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_pl_list_rect, mx, my) {
        m.q_focus = QueueSubFocus.Playlists;
        m.browser_path_edit = false;
        let pl_n = clamp(m.playlists.count, 0, kometa_ipc::PLAYLIST_LIST_CAP);
        if pl_n > 0 {
            let vis_rows = max(1, m.q_pl_list_rect.height as i64);
            let off = clamp(m.pl_sel - vis_rows / 2, 0, max(0, pl_n - vis_rows));
            let idx = off + (my - m.q_pl_list_rect.y);
            if idx >= 0 && idx < pl_n {
                m.pl_sel = idx;
                if is_dbl { tui_playlist_load_sel(m); }
            }
        }
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_pl_rect, mx, my) {
        m.q_focus = QueueSubFocus.Playlists;
        m.browser_path_edit = false;
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_list_rect, mx, my) {
        m.q_focus = QueueSubFocus.QueueList;
        m.browser_path_edit = false;
        let n = tui_queue_len(m);
        if n > 0 {
            let row_idx = clamp(m.q_scroll + (my - m.q_list_rect.y), 0, n - 1);
            if row_idx != m.q_table.row { m.sel_marquee_gen = m.ui_tick; }
            m.q_table.row = row_idx;
            if is_dbl {
                if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_QUEUE) {
                    let abs_idx = tui_queue_start_idx(m) + row_idx;
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.QueueJumpIndex, arg_i64: abs_idx, .. });
                } else {
                    model_set_status(m, "Queue jump disabled by active source");
                }
            }
        }
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.q_browser_rect, mx, my) {
        m.q_focus = QueueSubFocus.FileBrowser;
        m.browser_path_edit = false;
        tui_browser_ensure_ready(m);
        let bn = g_browser.entries.len;
        if bn > 0 {
            let row_idx = clamp(m.browser_scroll + (my - m.q_browser_rect.y), 0, bn - 1);
            if row_idx != g_browser.selected { m.browser_marquee_gen = m.ui_tick; }
            g_browser.selected = row_idx;
            if is_dbl { tui_browser_activate_selected(m); }
        }
        return loon_terminal::LoopAction.Draw;
    }
    if tui_in_rect(m.url_rect, mx, my) {
        m.q_focus = QueueSubFocus.UrlInput;
        m.browser_path_edit = false;
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_handle_pl_modal_mouse(m: TuiModel&, mx: i32, my: i32) -> loon_terminal::LoopAction {
    if !tui_in_rect(m.pl_modal_rect, mx, my) {
        tui_close_playlist_modal(m);
        return loon_terminal::LoopAction.Draw;
    }
    let hid = g_ui_hits.hit_id(mx, my);
    if hid == "pl_modal_close" {
        tui_close_playlist_modal(m);
        return loon_terminal::LoopAction.Draw;
    }
    if hid == "pl_mode_toggle" {
        m.pl_save_current = !m.pl_save_current;
        return loon_terminal::LoopAction.Draw;
    }
    if hid == "pl_btn_save" {
        tui_commit_playlist_modal(m, true);
        return loon_terminal::LoopAction.Draw;
    }
    if hid == "pl_btn_empty" {
        tui_commit_playlist_modal(m, false);
        return loon_terminal::LoopAction.Draw;
    }
    if hid == "pl_name_input" {
        return loon_terminal::LoopAction.Draw;
    }
    return loon_terminal::LoopAction.Wait;
}

fn tui_plus_is_local_bind(m: const TuiModel&) -> bool {
    if m.zen_cassette || m.show_focus || m.show_help || m.show_vis_picker || m.show_sources_drawer {
        return false;
    }
    if m.screen == TuiScreen.EqAnalysis && !m.show_presets && !m.show_apo_drawer && m.snap.eq_mode == 0 {
        return true;
    }
    if m.screen == TuiScreen.QueueSources && !m.show_dsp_modal && m.q_focus == QueueSubFocus.Playlists {
        return true;
    }
    return false;
}

fn tui_f_is_local_bind(m: const TuiModel&) -> bool {
    if m.zen_cassette || m.show_focus || m.show_help || m.show_vis_picker || m.show_sources_drawer {
        return false;
    }
    if m.screen == TuiScreen.EqAnalysis && !m.show_presets && !m.show_apo_drawer && m.snap.eq_mode == 0 {
        return true;
    }
    if m.screen == TuiScreen.Visualizer {
        return true;
    }
    if m.screen == TuiScreen.QueueSources && !m.show_dsp_modal && (m.q_focus == QueueSubFocus.FileBrowser || m.browser_path_edit) {
        return true;
    }
    return false;
}

// Processes a terminal key or mouse event against `m`.
fn tui_handle_event(m: TuiModel&, event: loon_terminal::Event, payload: const u8[:]) -> loon_terminal::LoopAction {
    match event {
        Paste => {
            if m.show_sources_drawer && !m.show_help && !m.show_welcome {
                return tui_sources_handle_paste(m, event, payload);
            } else if m.screen == TuiScreen.EqAnalysis && m.show_apo_drawer {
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
            } else if !m.zen_cassette && !m.show_presets && !m.show_help && !m.show_dsp_modal && m.screen == TuiScreen.QueueSources && (m.pl_creating || m.pl_modal_open) {
                if loon::editor_handle(g_pl_editor, event, payload, loon::EditorOptions { max_bytes: kometa_ipc::PLAYLIST_NAME_CAP, focused: true, .. }) {
                    kometa_ipc::ipc_set_text8(m.pl_input, m.pl_input_len, g_pl_editor.value[..]);
                    return loon_terminal::LoopAction.Draw;
                }
            } else if !m.zen_cassette && !m.show_presets && !m.show_help && !m.show_dsp_modal && m.screen == TuiScreen.QueueSources && m.q_focus == QueueSubFocus.UrlInput {
                if loon::editor_handle(g_url_editor, event, payload, loon::EditorOptions { focused: true, .. }) {
                    return loon_terminal::LoopAction.Draw;
                }
            } else if !m.zen_cassette && !m.show_presets && !m.show_help && !m.show_dsp_modal && m.screen == TuiScreen.QueueSources && (m.browser_path_edit || m.q_focus == QueueSubFocus.BrowserPath) {
                if loon::editor_handle(g_path_editor, event, payload, loon::EditorOptions { max_bytes: 255, focused: true, .. }) {
                    tui_sync_browser_path_buf(m);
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
                || tui_sources_is_typing(m)
                || m.pl_creating || m.pl_modal_open
                || (m.screen == TuiScreen.EqAnalysis && m.num_edit != NumEditTarget.None)
                || (m.screen == TuiScreen.QueueSources && !m.show_focus && !m.show_sources_drawer && (m.q_focus == QueueSubFocus.UrlInput || m.browser_path_edit || m.q_focus == QueueSubFocus.BrowserPath));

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
            }
            if m.show_sources_drawer && !m.show_help {
                return tui_sources_handle_key(m, event, payload, key);
            }
            if !typing {
                if m.show_vis_picker {
                    return tui_handle_vis_picker_key(m, key);
                }
                if ch == 'P' {
                    tui_reset_vis_drag(m);
                    tui_open_sources_drawer(m, SourcesDrawerFocus.SourcesList);
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '4' || ch == 'F' || (ch == 'f' && !tui_f_is_local_bind(m)) {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = false;
                    m.show_dsp_modal = false;
                    m.show_focus = if ch == '4' { true } else { !m.show_focus };
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'T' {
                    tui_open_vis_picker(m, 2);
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 't' && !m.show_focus && (m.screen != TuiScreen.QueueSources || m.zen_cassette) {
                    tui_set_active_theme(m, m.active_theme + 1);
                    model_set_status(m, str("Theme: ", tui_theme_get_name(m.active_theme)));
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'w' && !m.show_focus && (m.screen != TuiScreen.QueueSources || m.zen_cassette) {
                    tui_open_vis_picker(m, 0);
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'z' {
                    tui_reset_vis_drag(m);
                    m.show_focus = false;
                    m.zen_cassette = !m.zen_cassette;
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '1' {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = false;
                    m.show_focus = false;
                    m.show_dsp_modal = false;
                    m.screen = TuiScreen.EqAnalysis;
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '2' {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = false;
                    m.show_focus = false;
                    m.show_dsp_modal = false;
                    m.screen = TuiScreen.Visualizer;
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '3' {
                    tui_reset_vis_drag(m);
                    m.zen_cassette = false;
                    m.show_focus = false;
                    m.screen = TuiScreen.QueueSources;
                    return loon_terminal::LoopAction.Draw;
                }
                if key.code == loon_terminal::KeyCode.Character && ch == ' ' {
                    if model_ext_allows_play_toggle(m) {
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Toggle, .. });
                    } else {
                        model_set_status(m, "Play/Pause disabled by active source");
                    }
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
                if ch == '=' || (ch == '+' && !tui_plus_is_local_bind(m)) {
                    if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME) {
                        if m.snap.ext_active {
                            let pct = clamp((m.snap.ext_volume as i64) + 5, 0, 100);
                            m.snap.ext_volume = pct as! u8;
                            m.snap.volume = pct / 100.0;
                            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: m.snap.volume, .. });
                        } else {
                            m.snap.volume = clamp(m.snap.volume + 0.05, 0.0, 2.0);
                            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: 0.05, .. });
                        }
                    } else {
                        model_set_status(m, "Volume disabled by active source");
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == '-' {
                    if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME) {
                        if m.snap.ext_active {
                            let pct = clamp((m.snap.ext_volume as i64) - 5, 0, 100);
                            m.snap.ext_volume = pct as! u8;
                            m.snap.volume = pct / 100.0;
                            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: m.snap.volume, .. });
                        } else {
                            m.snap.volume = clamp(m.snap.volume - 0.05, 0.0, 2.0);
                            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: -0.05, .. });
                        }
                    } else {
                        model_set_status(m, "Volume disabled by active source");
                    }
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
                    if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_NEXT) {
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Next, .. });
                    } else {
                        model_set_status(m, "Next disabled by active source");
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'N' {
                    if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_PREV) {
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Prev, .. });
                    } else {
                        model_set_status(m, "Prev disabled by active source");
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'o' {
                    if model_policy_allows_record(m) {
                        m.snap.recording = !m.snap.recording;
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, .. });
                        model_set_status(m, if m.snap.recording { "REC ON" } else { "REC saved WAV" });
                    } else {
                        model_set_status(m, "Recording disabled by active source policy");
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'O' {
                    if model_policy_allows_dvr(m) {
                        if m.offline_mode { m.snap.clip_count += 1; }
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 15, .. });
                        model_set_status(m, "Saved 15s DVR clip");
                    } else {
                        model_set_status(m, "DVR clip disabled by active source policy");
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if ch == 'W' {
                    if model_policy_allows_crossfade(m) {
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.DeckSwap, .. });
                        model_set_status(m, if m.snap.cued_active { "Swap A <-> B" } else { "Swap A/B sent" });
                    } else {
                        model_set_status(m, "Deck swap disabled by active source policy");
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if m.zen_cassette {
                    return tui_handle_vis_key(m, key);
                }
                if m.show_focus {
                    return tui_handle_focus_key(m, key);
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
                if mv.mouse.action == loon_terminal::MouseAction.Release {
                    let prev_drag = m.mouse_drag;
                    let was_drag = prev_drag != MouseDragTarget.None;
                    m.mouse_drag = MouseDragTarget.None;
                    if prev_drag == MouseDragTarget.QueueDivider && m.q_view_rect.width >= 64 {
                        let avail_w = max(1, m.q_view_rect.width - 1);
                        let start_px = (avail_w * m.q_drag_start_pct + 50) / 100;
                        let target_px = start_px + (mx - m.q_drag_start_x);
                        let next_pct = clamp((target_px * 100 + avail_w / 2) / avail_w, VIS_Q_SPLIT_MIN, VIS_Q_SPLIT_MAX);
                        if next_pct != m.q_split_pct {
                            m.q_split_pct = next_pct;
                            model_save_prefs_to_layout(m);
                            return loon_terminal::LoopAction.Draw;
                        }
                        return loon_terminal::LoopAction.Wait;
                    }
                    if prev_drag == MouseDragTarget.QueueRightDivider && m.q_right_rect.height >= 12 {
                        let avail_h = max(1, m.q_right_rect.height - 1);
                        let start_py = (avail_h * m.q_drag_start_pct + 50) / 100;
                        let target_py = start_py + (my - m.q_drag_start_y);
                        let next_pct = clamp((target_py * 100 + avail_h / 2) / avail_h, VIS_Q_RIGHT_SPLIT_MIN, VIS_Q_RIGHT_SPLIT_MAX);
                        if next_pct != m.q_right_split_pct {
                            m.q_right_split_pct = next_pct;
                            model_save_prefs_to_layout(m);
                            return loon_terminal::LoopAction.Draw;
                        }
                        return loon_terminal::LoopAction.Wait;
                    }
                    if !m.show_vis_picker && m.vis_layout.drag_div_idx >= 0 && vis_layout_handle_mouse(m.vis_layout, mv.mouse, m.tick_count) {
                        return loon_terminal::LoopAction.Draw;
                    }
                    return if was_drag { loon_terminal::LoopAction.Draw } else { loon_terminal::LoopAction.Wait };
                }
                if m.mouse_drag == MouseDragTarget.TimelineSeek {
                    if tui_seek_from_mouse(m, mx) { return loon_terminal::LoopAction.Draw; }
                    return loon_terminal::LoopAction.Wait;
                }
                if m.mouse_drag == MouseDragTarget.FocusSeek {
                    if tui_focus_seek_at(m, mx) { return loon_terminal::LoopAction.Draw; }
                    return loon_terminal::LoopAction.Wait;
                }
                if m.mouse_drag == MouseDragTarget.FocusVol {
                    if tui_focus_vol_at(m, mx) { return loon_terminal::LoopAction.Draw; }
                    return loon_terminal::LoopAction.Wait;
                }
                if m.mouse_drag == MouseDragTarget.EqDivider && m.eq_view_rect.height >= 12 {
                    let max_top = max(6, m.eq_view_rect.height - 6);
                    let target_h = clamp(m.eq_drag_start_h + (my - m.eq_drag_start_y), 6, max_top);
                    let next_pct = clamp((target_h * 100 + m.eq_view_rect.height / 2) / max(1, m.eq_view_rect.height), 20, 75);
                    if target_h != m.eq_top_rows || next_pct != m.eq_split_pct {
                        m.eq_top_rows = target_h;
                        m.eq_split_pct = next_pct;
                        return loon_terminal::LoopAction.Draw;
                    }
                    return loon_terminal::LoopAction.Wait;
                }
                if m.mouse_drag == MouseDragTarget.EqPlot {
                    if tui_eq_plot_apply_mouse(m, mx, my) { return loon_terminal::LoopAction.Draw; }
                    return loon_terminal::LoopAction.Wait;
                }
                if m.mouse_drag == MouseDragTarget.EqFader {
                    if tui_eq_fader_apply_mouse(m, mx, my, false) { return loon_terminal::LoopAction.Draw; }
                    return loon_terminal::LoopAction.Wait;
                }
                if m.mouse_drag == MouseDragTarget.FooterVol && m.vol_rect.width > 0 {
                    guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME) else {
                        return loon_terminal::LoopAction.Wait;
                    }
                    let span_w = max(8, m.vol_rect.width + 6);
                    let frac = clamp((mx - (m.vol_rect.x - 3)) / (span_w * 1.0), 0.0, if m.snap.ext_active { 1.0 } else { 1.5 });
                    m.snap.volume = frac;
                    if m.snap.ext_active {
                        m.snap.ext_volume = clamp((frac * 100.0 + 0.5) as! i64, 0, 100) as! u8;
                    }
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: frac, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if m.mouse_drag == MouseDragTarget.QueueDivider && m.q_view_rect.width >= 64 {
                    let avail_w = max(1, m.q_view_rect.width - 1);
                    let start_px = (avail_w * m.q_drag_start_pct + 50) / 100;
                    let target_px = start_px + (mx - m.q_drag_start_x);
                    let next_pct = clamp((target_px * 100 + avail_w / 2) / avail_w, VIS_Q_SPLIT_MIN, VIS_Q_SPLIT_MAX);
                    if next_pct != m.q_split_pct {
                        m.q_split_pct = next_pct;
                        model_save_prefs_to_layout(m);
                        return loon_terminal::LoopAction.Draw;
                    }
                    return loon_terminal::LoopAction.Wait;
                }
                if m.mouse_drag == MouseDragTarget.QueueRightDivider && m.q_right_rect.height >= 12 {
                    let avail_h = max(1, m.q_right_rect.height - 1);
                    let start_py = (avail_h * m.q_drag_start_pct + 50) / 100;
                    let target_py = start_py + (my - m.q_drag_start_y);
                    let next_pct = clamp((target_py * 100 + avail_h / 2) / avail_h, VIS_Q_RIGHT_SPLIT_MIN, VIS_Q_RIGHT_SPLIT_MAX);
                    if next_pct != m.q_right_split_pct {
                        m.q_right_split_pct = next_pct;
                        model_save_prefs_to_layout(m);
                        return loon_terminal::LoopAction.Draw;
                    }
                    return loon_terminal::LoopAction.Wait;
                }
                if !m.show_vis_picker && m.vis_layout.drag_div_idx >= 0 && vis_layout_handle_mouse(m.vis_layout, mv.mouse, m.tick_count) {
                    return loon_terminal::LoopAction.Draw;
                }
                return loon_terminal::LoopAction.Wait;
            }
            if mv.mouse.action == loon_terminal::MouseAction.Scroll {
                if mv.mouse.button == loon_terminal::MouseButton.WheelUp || mv.mouse.button == loon_terminal::MouseButton.WheelDown {
                    let up = mv.mouse.button == loon_terminal::MouseButton.WheelUp;
                    if tui_in_rect(m.rate_rect, mx, my) {
                        let dr = if up { 0.05 } else { -0.05 };
                        m.snap.playback_rate = clamp(m.snap.playback_rate + dr, 0.25, 4.0);
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRate, arg_f64: m.snap.playback_rate, .. });
                        return loon_terminal::LoopAction.Draw;
                    }
                    if tui_in_rect(m.vol_rect, mx, my) {
                        guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME) else {
                            model_set_status(m, "Volume disabled by active source");
                            return loon_terminal::LoopAction.Draw;
                        }
                        let dv = if up { 0.03 } else { -0.03 };
                        m.snap.volume = clamp(m.snap.volume + dv, 0.0, if m.snap.ext_active { 1.0 } else { 2.0 });
                        if m.snap.ext_active {
                            m.snap.ext_volume = clamp((m.snap.volume * 100.0 + 0.5) as! i64, 0, 100) as! u8;
                            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: m.snap.volume, .. });
                        } else {
                            tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: dv, .. });
                        }
                        return loon_terminal::LoopAction.Draw;
                    }
                    if m.show_sources_drawer && !m.show_help {
                        let res = tui_sources_handle_mouse(m, event, mx, my, false);
                        if res != loon_terminal::LoopAction.Wait { return res; }
                        return loon_terminal::LoopAction.Wait;
                    }
                    if m.show_vis_picker {
                        let total = tui_vis_picker_count_for(m, m.vis_picker_tab);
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
                    if !m.zen_cassette && !m.show_help && !m.show_focus && !m.show_vis_picker && m.screen == TuiScreen.QueueSources {
                        if m.show_dsp_modal || m.pl_modal_open || m.pl_creating { return loon_terminal::LoopAction.Wait; }
                        if tui_handle_queue_mouse_scroll(m, mx, my, up) { return loon_terminal::LoopAction.Draw; }
                    }
                    guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME) else {
                        return loon_terminal::LoopAction.Wait;
                    }
                    let d = if up { 0.03 } else { -0.03 };
                    m.snap.volume = clamp(m.snap.volume + d, 0.0, if m.snap.ext_active { 1.0 } else { 2.0 });
                    if m.snap.ext_active {
                        m.snap.ext_volume = clamp((m.snap.volume * 100.0 + 0.5) as! i64, 0, 100) as! u8;
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: m.snap.volume, .. });
                    } else {
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: d, .. });
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                return loon_terminal::LoopAction.Wait;
            }
            if mv.mouse.action == loon_terminal::MouseAction.Press && mv.mouse.button == loon_terminal::MouseButton.Left {
                let is_dbl = (m.tick_count >= m.last_click_tick && m.tick_count - m.last_click_tick <= 14)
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
                if tui_in_rect(m.help_btn_rect, mx, my) {
                    tui_reset_vis_drag(m);
                    m.mouse_drag = MouseDragTarget.None;
                    m.show_vis_picker = false;
                    m.show_help = !m.show_help;
                    return loon_terminal::LoopAction.Draw;
                }
                if m.show_help {
                    if g_ui_hits.hit_id(mx, my) == "help_close" {
                        m.show_help = false;
                        return loon_terminal::LoopAction.Draw;
                    }
                    return loon_terminal::LoopAction.Wait;
                }
                if tui_in_rect(m.tab_sources_rect, mx, my) {
                    tui_reset_vis_drag(m);
                    m.mouse_drag = MouseDragTarget.None;
                    if m.show_sources_drawer {
                        m.show_sources_drawer = false;
                        m.sources_cfg_editing = false;
                    } else {
                        tui_open_sources_drawer(m, SourcesDrawerFocus.SourcesList);
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if m.show_sources_drawer {
                    return tui_sources_handle_mouse(m, event, mx, my, is_dbl);
                }
                if tui_in_rect(m.tab_focus_rect, mx, my) {
                    tui_reset_vis_drag(m);
                    m.mouse_drag = MouseDragTarget.None;
                    m.show_vis_picker = false;
                    m.show_dsp_modal = false;
                    m.zen_cassette = false;
                    m.show_focus = !m.show_focus;
                    return loon_terminal::LoopAction.Draw;
                }
                if tui_in_rect(m.tape_btn_rect, mx, my) {
                    tui_reset_vis_drag(m);
                    m.mouse_drag = MouseDragTarget.None;
                    m.show_vis_picker = false;
                    m.show_dsp_modal = false;
                    m.show_help = false;
                    m.show_focus = false;
                    m.zen_cassette = !m.zen_cassette;
                    return loon_terminal::LoopAction.Draw;
                }
                for ti in 3 {
                    if tui_in_rect(m.tab_rects[ti], mx, my) {
                        tui_reset_vis_drag(m);
                        m.mouse_drag = MouseDragTarget.None;
                        m.show_vis_picker = false;
                        m.show_dsp_modal = false;
                        m.show_help = false;
                        m.show_focus = false;
                        m.zen_cassette = false;
                        m.screen = if ti == 0 {
                            TuiScreen.EqAnalysis
                        } else if ti == 1 {
                            TuiScreen.Visualizer
                        } else {
                            TuiScreen.QueueSources
                        };
                        return loon_terminal::LoopAction.Draw;
                    }
                }
                if !m.zen_cassette && !m.show_focus && m.screen == TuiScreen.QueueSources {
                    if m.show_dsp_modal {
                        return tui_handle_dsp_modal_mouse(m, mx, my);
                    }
                    if m.pl_modal_open || m.pl_creating {
                        return tui_handle_pl_modal_mouse(m, mx, my);
                    }
                }
                if tui_in_rect(m.eq_footer_rect, mx, my) {
                    m.snap.eq_bypass = !m.snap.eq_bypass;
                    m.local_eq.set_bypass(m.snap.eq_bypass);
                    model_recompute_curve(m);
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.EqSetBypass, arg_u8: 0, arg_bool: m.snap.eq_bypass, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if tui_in_rect(m.rate_rect, mx, my) {
                    m.snap.playback_rate = 1.0;
                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetRate, arg_f64: 1.0, .. });
                    return loon_terminal::LoopAction.Draw;
                }
                if tui_in_rect(m.vol_rect, mx, my) {
                    guard model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_VOLUME) else {
                        model_set_status(m, "Volume disabled by active source");
                        return loon_terminal::LoopAction.Draw;
                    }
                    m.mouse_drag = MouseDragTarget.FooterVol;
                    let half_x = m.vol_rect.x + m.vol_rect.width / 2;
                    let dv = if mx < half_x { -0.05 } else { 0.05 };
                    m.snap.volume = clamp(m.snap.volume + dv, 0.0, if m.snap.ext_active { 1.0 } else { 2.0 });
                    if m.snap.ext_active {
                        m.snap.ext_volume = clamp((m.snap.volume * 100.0 + 0.5) as! i64, 0, 100) as! u8;
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolume, arg_f64: m.snap.volume, .. });
                    } else {
                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVolumeRel, arg_f64: dv, .. });
                    }
                    return loon_terminal::LoopAction.Draw;
                }
                if m.show_vis_picker {
                    return tui_handle_vis_picker_mouse(m, mx, my, is_dbl);
                }
                if tui_in_rect(m.seek_rect, mx, my) && model_effective_dur_ms(m) > 0 {
                    m.mouse_drag = MouseDragTarget.TimelineSeek;
                    if tui_seek_from_mouse(m, mx) {
                        return loon_terminal::LoopAction.Draw;
                    }
                }
                if m.show_focus && !m.zen_cassette && !m.show_help {
                    let hit_id = g_ui_hits.hit_id(mx, my);
                    let fact = tui_handle_focus_hit(m, hit_id, mx);
                    if fact != loon_terminal::LoopAction.Wait { return fact; }
                    return loon_terminal::LoopAction.Wait;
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
                                    if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_PREV) {
                                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Prev, .. });
                                    } else {
                                        model_set_status(m, "Prev disabled by active source");
                                    }
                                } else if bi == 1 {
                                    if model_ext_allows_play_toggle(m) {
                                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Toggle, .. });
                                    } else {
                                        model_set_status(m, "Play/Pause disabled by active source");
                                    }
                                } else if bi == 2 {
                                    m.snap.vis_tap_pre_eq = !m.snap.vis_tap_pre_eq;
                                    tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SetVisTapPreEq, arg_bool: m.snap.vis_tap_pre_eq, .. });
                                } else if bi == 3 {
                                    if model_ext_allows_action(m, kometa_ipc::PLUGIN_ACT_NEXT) {
                                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.Next, .. });
                                    } else {
                                        model_set_status(m, "Next disabled by active source");
                                    }
                                } else if bi == 4 {
                                    if model_policy_allows_record(m) {
                                        m.snap.recording = !m.snap.recording;
                                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.RecordToggle, .. });
                                        model_set_status(m, if m.snap.recording { "REC ON" } else { "REC saved WAV" });
                                    } else {
                                        model_set_status(m, "Recording disabled by active source policy");
                                    }
                                } else {
                                    if model_policy_allows_dvr(m) {
                                        if m.offline_mode { m.snap.clip_count += 1; }
                                        tui_emit(m, kometa_ipc::DaemonCmd { kind: kometa_ipc::DaemonCmdKind.SaveClip, arg_i64: 15, .. });
                                        model_set_status(m, "Saved 15s DVR clip");
                                    } else {
                                        model_set_status(m, "DVR clip disabled by active source policy");
                                    }
                                }
                                return loon_terminal::LoopAction.Draw;
                            }
                        }
                    }
                }
                if !m.zen_cassette && !m.show_help && m.screen == TuiScreen.EqAnalysis {
                    if !m.show_presets && !m.show_apo_drawer && tui_in_rect(m.eq_add_btn_rect, mx, my) {
                        let _ = tui_eq_add_band(m);
                        return loon_terminal::LoopAction.Draw;
                    }
                    if m.show_presets && g_ui_hits.hit_id(mx, my) == "eq_pres_close" {
                        m.show_presets = false;
                        return loon_terminal::LoopAction.Draw;
                    }
                    if m.show_apo_drawer && g_ui_hits.hit_id(mx, my) == "eq_apo_close" {
                        m.show_apo_drawer = false;
                        return loon_terminal::LoopAction.Draw;
                    }
                    if !m.show_presets && !m.show_apo_drawer && tui_in_rect(m.eq_div_rect, mx, my) {
                        if is_dbl {
                            m.eq_split_pct = 48;
                            m.eq_top_rows = 0;
                            m.mouse_drag = MouseDragTarget.None;
                        } else {
                            m.mouse_drag = MouseDragTarget.EqDivider;
                            m.eq_drag_start_y = my;
                            m.eq_drag_start_h = max(6, (m.eq_div_rect.y - m.eq_view_rect.y) + 1);
                        }
                        return loon_terminal::LoopAction.Draw;
                    }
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
                                } else if m.eq_preset_bar_rect.width >= 70 {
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
                                } else {
                                    m.mouse_drag = MouseDragTarget.EqFader;
                                    let _ = tui_eq_fader_apply_mouse(m, mx, my, true);
                                }
                                return loon_terminal::LoopAction.Draw;
                            }
                        } else if tui_in_rect(m.eq_plot_rect, mx, my) {
                            m.mouse_drag = MouseDragTarget.EqPlot;
                            let _ = tui_eq_plot_apply_mouse(m, mx, my);
                            return loon_terminal::LoopAction.Draw;
                        }
                    }
                }
                if !m.zen_cassette && !m.show_help && m.screen == TuiScreen.QueueSources {
                    let qact = tui_handle_queue_mouse_press(m, mx, my, is_dbl);
                    if qact != loon_terminal::LoopAction.Wait { return qact; }
                }
                if cancelled_num { return loon_terminal::LoopAction.Draw; }
            }
            return loon_terminal::LoopAction.Wait;
        },
        _ => { return loon_terminal::LoopAction.Wait; },
    }
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

namespace kometa_ctl;

import std;
import kometa_ipc from "../ipc";

enum CtlAction {
    None,
    SendCmd,
    Status,
}

struct CtlRequest {
    action:       CtlAction             = CtlAction.None,
    port:         u16                   = 0,
    dir_override: u8[260]               = [0; 260],
    dir_len:      u16                   = 0,
    cmd:          kometa_ipc::DaemonCmd = kometa_ipc::DaemonCmd { .. },
    err_msg:      u8[128]               = [0; 128],
    err_len:      u8                    = 0,
}

fn ctl_fail(out: CtlRequest&, msg: const u8[:]) -> bool {
    out.action = CtlAction.None;
    kometa_ipc::ipc_set_text8(out.err_msg, out.err_len, msg);
    return false;
}

fn ctl_parse_signed_i64(s: const u8[:]) -> i64, bool, bool {
    guard s.len > 0 else { return 0, false, false; }
    var idx: i64 = 0;
    var neg = false;
    var is_signed = false;
    if s[0] == '-' {
        neg = true;
        is_signed = true;
        idx = 1;
    } else if s[0] == '+' {
        is_signed = true;
        idx = 1;
    }
    let slen = s.len;
    guard idx < slen else { return 0, false, false; }
    var acc: i64 = 0;
    while idx < slen {
        let b = s[idx];
        guard b >= '0' && b <= '9' else { return 0, false, false; }
        guard acc < 900000000000000000 else { return 0, false, false; }
        acc = acc * 10 + (b - '0');
        idx += 1;
    }
    if neg { acc = -acc; }
    return acc, is_signed, true;
}

fn ctl_parse_f64(s: const u8[:]) -> f64, bool {
    guard s.len > 0 else { return 0.0, false; }
    var idx: i64 = 0;
    var neg = false;
    if s[0] == '-' {
        neg = true;
        idx = 1;
    } else if s[0] == '+' {
        idx = 1;
    }
    let slen = s.len;
    guard idx < slen else { return 0.0, false; }
    var int_part: f64 = 0.0;
    var frac:     f64 = 0.0;
    var div:      f64 = 1.0;
    var seen_dot = false;
    var digits: i64 = 0;
    while idx < slen {
        let b = s[idx];
        if b == '.' {
            guard !seen_dot else { return 0.0, false; }
            seen_dot = true;
        } else {
            guard b >= '0' && b <= '9' else { return 0.0, false; }
            let d = (b - '0') as f64;
            if !seen_dot {
                int_part = int_part * 10.0 + d;
            } else {
                div *= 10.0;
                frac += d / div;
            }
            digits += 1;
        }
        idx += 1;
    }
    guard digits > 0 else { return 0.0, false; }
    let res = int_part + frac;
    return if neg { -res } else { res }, true;
}

fn ctl_parse_bool_arg(s: const u8[:]) -> bool, bool {
    if s == "on" || s == "true" || s == "1" { return true, true; }
    if s == "off" || s == "false" || s == "0" { return false, true; }
    return false, false;
}

// Parses `kometa-ctl` CLI arguments into a typed request, supporting `--port` and `--dir`.
// Example: `["--port", "4712", "vol", "+10"]` -> `SetVolumeRel(arg_f64 = 0.10)`.
fn parse_ctl_args(argv: const u8[:][:], out: CtlRequest&) -> bool {
    out = CtlRequest { .. };
    var pos: const u8[:][..4] = [];
    let argc = argv.len;
    var i: i64 = 0;
    while i < argc {
        let a = argv[i];
        if a == "--port" {
            guard i + 1 < argc else { return ctl_fail(out, "missing --port value"); }
            i += 1;
            let pv, signed_p, ok_p = ctl_parse_signed_i64(argv[i]);
            guard ok_p && !signed_p && pv >= 1 && pv <= 65535 else {
                return ctl_fail(out, "invalid --port");
            }
            out.port = pv as! u16;
        } else if a == "--dir" {
            guard i + 1 < argc else { return ctl_fail(out, "missing --dir value"); }
            i += 1;
            guard argv[i].len > 0 && argv[i].len <= 260 else {
                return ctl_fail(out, "invalid --dir path");
            }
            kometa_ipc::ipc_set_text16(out.dir_override, out.dir_len, argv[i]);
        } else {
            guard pos.len < 4 else { return ctl_fail(out, "too many arguments"); }
            pos.push(a);
        }
        i += 1;
    }
    guard pos.len >= 1 else { return ctl_fail(out, "missing command"); }
    let verb = pos[0];
    let n = pos.len;

    if verb == "status" {
        guard n == 1 else { return ctl_fail(out, "status takes no arguments"); }
        out.action = CtlAction.Status;
        return true;
    }

    out.action = CtlAction.SendCmd;
    if verb == "toggle" || verb == "play" || verb == "pause" || verb == "next" || verb == "prev" || verb == "swap" || verb == "quit" {
        guard n == 1 else { return ctl_fail(out, "unexpected extra argument"); }
        if verb == "toggle" { out.cmd.kind = kometa_ipc::DaemonCmdKind.Toggle; }
        else if verb == "play" { out.cmd.kind = kometa_ipc::DaemonCmdKind.Play; }
        else if verb == "pause" { out.cmd.kind = kometa_ipc::DaemonCmdKind.Pause; }
        else if verb == "next" { out.cmd.kind = kometa_ipc::DaemonCmdKind.Next; }
        else if verb == "prev" { out.cmd.kind = kometa_ipc::DaemonCmdKind.Prev; }
        else if verb == "swap" { out.cmd.kind = kometa_ipc::DaemonCmdKind.DeckSwap; }
        else { out.cmd.kind = kometa_ipc::DaemonCmdKind.Quit; }
        return true;
    }

    if verb == "rec" {
        guard n <= 2 else { return ctl_fail(out, "rec takes 0 or 1 argument"); }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.RecordToggle;
        if n == 1 {
            out.cmd.arg_i64 = 0;
            return true;
        }
        let b, ok_b = ctl_parse_bool_arg(pos[1]);
        guard ok_b else { return ctl_fail(out, "rec expects on|off"); }
        out.cmd.arg_i64 = if b { 1 } else { 2 };
        return true;
    }

    if verb == "clip" {
        guard n <= 2 else { return ctl_fail(out, "clip takes 0 or 1 argument"); }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.SaveClip;
        if n == 1 {
            out.cmd.arg_i64 = 0;
            return true;
        }
        let secs, signed_s, ok_s = ctl_parse_signed_i64(pos[1]);
        guard ok_s && !signed_s && secs >= 1 && secs <= 30 else {
            return ctl_fail(out, "clip seconds must be 1..30");
        }
        out.cmd.arg_i64 = secs;
        return true;
    }

    if verb == "eq-bypass" {
        guard n <= 2 else { return ctl_fail(out, "eq-bypass takes 0 or 1 argument"); }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.EqSetBypass;
        if n == 1 {
            out.cmd.arg_u8 = 2;
            return true;
        }
        let b, ok_b = ctl_parse_bool_arg(pos[1]);
        guard ok_b else { return ctl_fail(out, "eq-bypass expects on|off"); }
        out.cmd.arg_u8 = 0;
        out.cmd.arg_bool = b;
        return true;
    }

    guard n == 2 else { return ctl_fail(out, "expected command argument"); }
    let arg1 = pos[1];

    if verb == "seek" {
        let sec, is_rel, ok_s = ctl_parse_signed_i64(arg1);
        guard ok_s && abs(sec) <= 86400 else { return ctl_fail(out, "invalid seek seconds"); }
        out.cmd.kind = if is_rel { kometa_ipc::DaemonCmdKind.SeekRelMs } else { kometa_ipc::DaemonCmdKind.SeekAbsMs };
        out.cmd.arg_i64 = sec * 1000;
        return true;
    }
    if verb == "vol" {
        let pct, is_rel, ok_v = ctl_parse_signed_i64(arg1);
        guard ok_v else { return ctl_fail(out, "invalid volume percent"); }
        if is_rel {
            guard pct >= -100 && pct <= 100 else { return ctl_fail(out, "relative volume out of range"); }
            out.cmd.kind = kometa_ipc::DaemonCmdKind.SetVolumeRel;
            out.cmd.arg_f64 = pct / 100.0;
            return true;
        }
        guard pct >= 0 && pct <= 100 else { return ctl_fail(out, "volume must be 0..100"); }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.SetVolume;
        out.cmd.arg_f64 = pct / 100.0;
        return true;
    }
    if verb == "rate" {
        let r, ok_r = ctl_parse_f64(arg1);
        guard ok_r && r >= 0.25 && r <= 4.0 else { return ctl_fail(out, "rate must be 0.25..4.0"); }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.SetRate;
        out.cmd.arg_f64 = r;
        return true;
    }
    if verb == "pitch" {
        let b, ok_p = ctl_parse_bool_arg(arg1);
        guard ok_p else { return ctl_fail(out, "pitch expects on|off"); }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.SetPitchPreserve;
        out.cmd.arg_bool = b;
        return true;
    }
    if verb == "crossfade" {
        let ms, signed_c, ok_c = ctl_parse_signed_i64(arg1);
        guard ok_c && !signed_c && ms >= 0 && ms <= 12000 else {
            return ctl_fail(out, "crossfade ms must be 0..12000");
        }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.SetCrossfade;
        out.cmd.arg_i64 = ms;
        out.cmd.arg_u8 = 255;
        return true;
    }
    if verb == "eq-preset" {
        guard arg1.len > 0 && arg1.len <= 64 else { return ctl_fail(out, "invalid eq preset name"); }
        out.cmd.kind = kometa_ipc::DaemonCmdKind.EqLoadPreset;
        kometa_ipc::ipc_set_text16(out.cmd.text, out.cmd.text_len, arg1);
        return true;
    }
    if verb == "open" || verb == "add" || verb == "cue" {
        guard arg1.len > 0 && arg1.len <= 256 else { return ctl_fail(out, "invalid track URI length"); }
        if verb == "cue" {
            out.cmd.kind = kometa_ipc::DaemonCmdKind.DeckCueUri;
            if arg1 != "clear" {
                kometa_ipc::ipc_set_text16(out.cmd.text, out.cmd.text_len, arg1);
            }
            return true;
        }
        out.cmd.kind = if verb == "open" { kometa_ipc::DaemonCmdKind.QueueOpenUri } else { kometa_ipc::DaemonCmdKind.QueueAddUri };
        kometa_ipc::ipc_set_text16(out.cmd.text, out.cmd.text_len, arg1);
        return true;
    }
    return ctl_fail(out, "unknown command");
}

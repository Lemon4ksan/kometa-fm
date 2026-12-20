// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure POD translation of `PushSmtcTimeline` effects without importing `daemon` or `goose-smtc`.
namespace kometa_relay;

// Bounds-checked timeline snapshot ready for `daemon/smtc_sync` (`set_timeline`).
struct SmtcTimelineUpdate {
    pos_ms:      u64  = 0,
    dur_ms:      u64  = 0,
    min_seek_ms: u64  = 0,
    max_seek_ms: u64  = 0,
    valid:       bool = false,
}

// Converts a `RelayEffect.PushSmtcTimeline` payload into a clamped `SmtcTimelineUpdate`.
// Clamps `pos_ms` to `dur_ms` when `dur_ms > 0` (live streams keep `dur_ms == 0`).
fn relay_to_smtc_timeline(fx: RelayEffect) -> SmtcTimelineUpdate {
    match fx {
        PushSmtcTimeline tl => {
            let clamped_pos = if tl.dur_ms > 0 && tl.pos_ms > tl.dur_ms {
                tl.dur_ms
            } else {
                tl.pos_ms
            };
            return SmtcTimelineUpdate {
                pos_ms:      clamped_pos,
                dur_ms:      tl.dur_ms,
                min_seek_ms: 0,
                max_seek_ms: tl.dur_ms,
                valid:       true,
            };
        },
        _ => {
            return SmtcTimelineUpdate { .. };
        },
    }
}

// Returns true when an SMTC timeline push passes the same throttle thresholds as
// `daemon/smtc_sync.goose:228-230` (>1500 ms jump, duration change, or >=1000 ms elapsed).
fn relay_smtc_should_push(
    prev_pos_ms:  u64,
    prev_dur_ms:  u64,
    prev_push_ns: u64,
    next_pos_ms:  u64,
    next_dur_ms:  u64,
    now_ns:       u64,
    initialized:  bool,
) -> bool {
    if !initialized { return true; }
    if next_dur_ms != prev_dur_ms { return true; }
    if now_ns < prev_push_ns { return true; }
    let diff_ms = if next_pos_ms >= prev_pos_ms {
        next_pos_ms - prev_pos_ms
    } else {
        prev_pos_ms - next_pos_ms
    };
    if diff_ms > RELAY_SMTC_POS_DIFF_MS { return true; }
    return (now_ns - prev_push_ns) >= RELAY_SMTC_INTERVAL_NS;
}

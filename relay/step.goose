// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure streaming relay state machine: zero globals, zero OS I/O, zero heap allocations.
namespace kometa_relay;

fn relay_valid_deck(deck: u8) -> bool {
    return deck < RELAY_MAX_DECKS;
}

fn relay_push_fx(out_fx: RelayEffect[:], count: i64&, fx: RelayEffect) {
    if count < out_fx.len {
        out_fx[count] = fx;
        count += 1;
    }
}

fn relay_is_redirect_status(status: u16) -> bool {
    return status == 301 || status == 302 || status == 303 || status == 307 || status == 308;
}

// Computes exponential backoff delay: 500ms, 1000ms, 2000ms, 4000ms, 8000ms.
fn relay_backoff_ns(attempt: u8) -> u64 {
    let shift: u64 = if attempt <= 1 {
        0
    } else {
        min(RELAY_BACKOFF_MAX_SHIFT as u64, attempt - 1)
    };
    return RELAY_BACKOFF_BASE_NS << shift;
}

// Schedules a bounded reconnect attempt or emits `FailDeck` after 5 attempts.
fn relay_schedule_reconnect(
    slot:   DeckRelaySlot&,
    deck:   u8,
    now_ns: u64,
    out_fx: RelayEffect[:],
    count:  i64&,
) {
    if slot.reconnect_attempts >= RELAY_MAX_RECONNECTS {
        slot.phase = DeckPhase.Failed;
        slot.wake_ns = 0;
        relay_push_fx(out_fx, count, RelayEffect.FailDeck {
            deck:   deck,
            reason: FailReason.RetriesExhausted,
        });
        return;
    }
    slot.reconnect_attempts += 1;
    let delay_ns = relay_backoff_ns(slot.reconnect_attempts);
    let wake_ns = now_ns + delay_ns;
    slot.phase = DeckPhase.Backoff;
    slot.wake_ns = wake_ns;
    slot.wait_reason = WaitReason.ReconnectBackoff;
    relay_push_fx(out_fx, count, RelayEffect.WaitUntil {
        deck:    deck,
        wake_ns: wake_ns,
        reason:  WaitReason.ReconnectBackoff,
    });
}

// Computes live HLS reload wait clamped to >= 1000 ms (RFC 8216 target_dur / 2).
fn relay_hls_reload_wait_ns(target_duration_ms: u32) -> u64 {
    let half_ns = (target_duration_ms as u64) * 500_000;
    return max(RELAY_HLS_MIN_RELOAD_NS, half_ns);
}

// Converts frame count to milliseconds without intermediate `u64` overflow.
fn relay_frames_to_ms(frames: u64, sample_rate: u32) -> u64 {
    guard sample_rate > 0 else { return 0; }
    let sr = sample_rate as u64;
    let whole_s = frames / sr;
    let rem_f = frames % sr;
    return whole_s * 1_000 + (rem_f * 1_000) / sr;
}

// Dispatches a single HLS segment if its sequence advances past the Sequence Anchor.
// Invariant(HLS-seq-anchor): drops duplicate or regressing sequences across live reloads.
// Cost: live playlists replay overlapping segments, causing audible stutters or loops.
fn relay_emit_segment(
    slot:           DeckRelaySlot&,
    deck:           u8,
    media_seq:      u64,
    uri:            ByteSpan,
    init_map:       ByteSpan,
    byte_range_off: u64,
    byte_range_len: u64,
    out_fx:         RelayEffect[:],
    count:          i64&,
) -> bool {
    if slot.has_dispatched_seq && media_seq <= slot.last_dispatched_seq {
        return false;
    }
    slot.has_dispatched_seq = true;
    slot.last_dispatched_seq = media_seq;
    if init_map.len > 0 {
        slot.init_map_span = init_map;
    }
    relay_push_fx(out_fx, count, RelayEffect.FetchSegment {
        deck:           deck,
        media_seq:      media_seq,
        uri:            uri,
        init_map:       slot.init_map_span,
        byte_range_off: byte_range_off,
        byte_range_len: byte_range_len,
    });
    return true;
}

fn relay_step_tune(
    st:          RelayState&,
    deck:        u8,
    uri:         ByteSpan,
    kind:        StreamKind,
    allow_local: bool,
    buf:         const u8[:],
    out_fx:      RelayEffect[:],
    count:       i64&,
) {
    guard relay_valid_deck(deck) else {
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.InvalidDeck });
        return;
    }
    let d_idx = deck as i64;
    reset_slot(st.decks[d_idx]);
    let target = uri.slice(buf);
    let sec = relay_check_redirect(st.decks[d_idx], target, allow_local, false);
    if sec != SecurityReason.None {
        st.decks[d_idx].phase = DeckPhase.Failed;
        relay_push_fx(out_fx, count, RelayEffect.BlockRedirect { deck: deck, target: uri, reason: sec });
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.RedirectDenied });
        return;
    }
    st.decks[d_idx].phase = DeckPhase.Connecting;
    st.decks[d_idx].kind = kind;
    st.decks[d_idx].allow_local = allow_local;
    st.decks[d_idx].last_uri = uri;
    st.decks[d_idx].reconnect_attempts = 0;
    relay_push_fx(out_fx, count, RelayEffect.ConnectHttp { deck: deck, uri: uri, attempt: 1 });
}

fn relay_step_http_response(
    st:       RelayState&,
    deck:     u8,
    status:   u16,
    location: ByteSpan,
    metaint:  u32,
    now_ns:   u64,
    buf:      const u8[:],
    out_fx:   RelayEffect[:],
    count:    i64&,
) {
    guard relay_valid_deck(deck) else {
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.InvalidDeck });
        return;
    }
    let d_idx = deck as i64;
    if relay_is_redirect_status(status) {
        let loc_bytes = location.slice(buf);
        let sec = relay_check_redirect(st.decks[d_idx], loc_bytes, st.decks[d_idx].allow_local, true);
        if sec != SecurityReason.None {
            st.decks[d_idx].phase = DeckPhase.Failed;
            relay_push_fx(out_fx, count, RelayEffect.BlockRedirect { deck: deck, target: location, reason: sec });
            relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.RedirectDenied });
            return;
        }
        st.decks[d_idx].redirect_hops += 1;
        st.decks[d_idx].phase = DeckPhase.Redirecting;
        st.decks[d_idx].last_uri = location;
        relay_push_fx(out_fx, count, RelayEffect.ConnectHttp {
            deck:    deck,
            uri:     location,
            attempt: 1,
        });
        return;
    }
    if status >= 200 && status < 300 {
        if metaint > RELAY_MAX_ICY_METAINT {
            st.decks[d_idx].phase = DeckPhase.Failed;
            relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadMetaint });
            return;
        }
        st.decks[d_idx].icy_metaint = metaint;
        st.decks[d_idx].icy_rem = metaint;
        st.decks[d_idx].icy_meta_len = 0;
        st.decks[d_idx].reconnect_attempts = 0;
        st.decks[d_idx].phase = DeckPhase.Probing;
        return;
    }
    if status >= 500 || status == 408 || status == 429 {
        relay_schedule_reconnect(st.decks[d_idx], deck, now_ns, out_fx, count);
        return;
    }
    st.decks[d_idx].phase = DeckPhase.Failed;
    relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadHeader });
}

fn relay_step_chunk(
    st:     RelayState&,
    deck:   u8,
    span:   ByteSpan,
    eof:    bool,
    now_ns: u64,
    buf:    const u8[:],
    out_fx: RelayEffect[:],
    count:  i64&,
) {
    guard relay_valid_deck(deck) else {
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.InvalidDeck });
        return;
    }
    let d_idx = deck as i64;
    if st.decks[d_idx].phase == DeckPhase.Failed || st.decks[d_idx].phase == DeckPhase.Idle {
        return;
    }
    let view = span.slice(buf);
    if view.len > 0 {
        let clamped = ByteSpan {
            off: clamp(span.off as i64, 0, buf.len) as! u32,
            len: view.len as! u32,
        };
        if st.decks[d_idx].phase == DeckPhase.Probing || st.decks[d_idx].phase == DeckPhase.Connecting {
            st.decks[d_idx].phase = DeckPhase.Playing;
        }
        relay_push_fx(out_fx, count, RelayEffect.EmitAudioSpan { deck: deck, span: clamped });
    }
    if eof {
        let k = st.decks[d_idx].kind;
        if k == StreamKind.HlsLive && !st.decks[d_idx].end_list {
            let wake_ns = now_ns + relay_hls_reload_wait_ns(st.decks[d_idx].target_duration_ms);
            st.decks[d_idx].phase = DeckPhase.Reloading;
            st.decks[d_idx].wake_ns = wake_ns;
            st.decks[d_idx].wait_reason = WaitReason.HlsReload;
            relay_push_fx(out_fx, count, RelayEffect.WaitUntil {
                deck:    deck,
                wake_ns: wake_ns,
                reason:  WaitReason.HlsReload,
            });
        } else if k == StreamKind.IcyRadio {
            relay_schedule_reconnect(st.decks[d_idx], deck, now_ns, out_fx, count);
        } else {
            st.decks[d_idx].phase = DeckPhase.Draining;
        }
    }
}

fn relay_has_extm3u_magic(raw: const u8[:]) -> bool {
    let rlen = raw.len;
    var i: i64 = 0;
    if rlen >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF {
        i = 3;
    }
    while i < rlen && (raw[i] == ' ' || raw[i] == '\t' || raw[i] == '\r' || raw[i] == '\n') {
        i += 1;
    }
    return rlen - i >= 7 && raw[i..(i + 7)] == "#EXTM3U";
}

fn relay_step_playlist(
    st:     RelayState&,
    deck:   u8,
    span:   ByteSpan,
    now_ns: u64,
    buf:    const u8[:],
    out_fx: RelayEffect[:],
    count:  i64&,
) {
    guard relay_valid_deck(deck) else {
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.InvalidDeck });
        return;
    }
    let d_idx = deck as i64;
    let body = span.slice(buf);
    guard relay_has_extm3u_magic(body) else {
        st.decks[d_idx].phase = DeckPhase.Failed;
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadPlaylist });
        return;
    }
    if st.decks[d_idx].kind == StreamKind.HlsLive && !st.decks[d_idx].end_list {
        let wake_ns = now_ns + relay_hls_reload_wait_ns(st.decks[d_idx].target_duration_ms);
        st.decks[d_idx].phase = DeckPhase.Reloading;
        st.decks[d_idx].wake_ns = wake_ns;
        st.decks[d_idx].wait_reason = WaitReason.HlsReload;
        relay_push_fx(out_fx, count, RelayEffect.WaitUntil {
            deck:    deck,
            wake_ns: wake_ns,
            reason:  WaitReason.HlsReload,
        });
    } else {
        st.decks[d_idx].phase = DeckPhase.Draining;
    }
}

fn relay_step_clock(
    st:            RelayState&,
    deck:          u8,
    fed_frames:    u64,
    queued_frames: u64,
    sample_rate:   u32,
    now_ns:        u64,
    out_fx:        RelayEffect[:],
    count:         i64&,
) {
    guard relay_valid_deck(deck) else { return; }
    let d_idx = deck as i64;
    let played_frames = if fed_frames >= queued_frames { fed_frames - queued_frames } else { 0 };
    let pos_ms = relay_frames_to_ms(played_frames, sample_rate);
    let dur_ms = st.decks[d_idx].duration_ms;

    // Detect backward wall-clock jump without unsigned underflow.
    let backward = st.decks[d_idx].last_clock_ns > 0 && now_ns < st.decks[d_idx].last_clock_ns;
    if backward {
        let delta_ns = st.decks[d_idx].last_clock_ns - now_ns;
        st.decks[d_idx].skew_ms = -((delta_ns / RELAY_U64_MAX_NS_PER_MS) as! i64);
    } else if st.decks[d_idx].last_clock_ns > 0 {
        let elapsed_ms = (now_ns - st.decks[d_idx].last_clock_ns) / RELAY_U64_MAX_NS_PER_MS;
        let pos_delta_ms: i64 = (pos_ms as! i64) - (st.decks[d_idx].last_pos_ms as! i64);
        st.decks[d_idx].skew_ms = pos_delta_ms - (elapsed_ms as! i64);
    }
    st.decks[d_idx].last_pos_ms = pos_ms;
    st.decks[d_idx].last_clock_ns = now_ns;

    let pos_diff = if pos_ms >= st.last_smtc_pos_ms {
        pos_ms - st.last_smtc_pos_ms
    } else {
        st.last_smtc_pos_ms - pos_ms
    };
    let elapsed_push_ns = if now_ns >= st.last_smtc_push_ns {
        now_ns - st.last_smtc_push_ns
    } else {
        RELAY_SMTC_INTERVAL_NS
    };
    if !st.smtc_initialized
        || backward
        || dur_ms != st.last_smtc_dur_ms
        || pos_diff > RELAY_SMTC_POS_DIFF_MS
        || elapsed_push_ns >= RELAY_SMTC_INTERVAL_NS
    {
        st.smtc_initialized = true;
        st.last_smtc_pos_ms = pos_ms;
        st.last_smtc_dur_ms = dur_ms;
        st.last_smtc_push_ns = now_ns;
        relay_push_fx(out_fx, count, RelayEffect.PushSmtcTimeline { pos_ms: pos_ms, dur_ms: dur_ms });
    }
    if dur_ms > 0 && !st.decks[d_idx].preopen_fired && pos_ms <= dur_ms {
        let rem_ms = dur_ms - pos_ms;
        if rem_ms <= st.preopen_lead_ms {
            st.decks[d_idx].preopen_fired = true;
            let next_deck: u8 = if deck == 0 { 1 } else { 0 };
            relay_push_fx(out_fx, count, RelayEffect.PreopenNext {
                next_deck: next_deck,
                lead_ms:   st.preopen_lead_ms,
            });
        }
    }
}

fn relay_step_tick(st: RelayState&, now_ns: u64, out_fx: RelayEffect[:], count: i64&) {
    for d in RELAY_MAX_DECKS {
        let deck = d as! u8;
        let phase = st.decks[d].phase;
        if phase == DeckPhase.Backoff && st.decks[d].wake_ns > 0 && now_ns >= st.decks[d].wake_ns {
            st.decks[d].phase = DeckPhase.Connecting;
            st.decks[d].wake_ns = 0;
            let attempt: u8 = min(RELAY_MAX_RECONNECTS, st.decks[d].reconnect_attempts + 1);
            relay_push_fx(out_fx, count, RelayEffect.ConnectHttp {
                deck:    deck,
                uri:     st.decks[d].last_uri,
                attempt: attempt,
            });
        } else if phase == DeckPhase.Reloading && st.decks[d].wake_ns > 0 && now_ns >= st.decks[d].wake_ns {
            st.decks[d].phase = DeckPhase.Connecting;
            st.decks[d].wake_ns = 0;
            relay_push_fx(out_fx, count, RelayEffect.ConnectHttp {
                deck:    deck,
                uri:     st.decks[d].last_uri,
                attempt: 1,
            });
        }
    }
}

// Pure transition contract for `kometa_relay`: returns number of effects written to `out_fx`.
fn step(
    st:     RelayState&,
    input:  RelayInput,
    buf:    const u8[:],
    out_fx: RelayEffect[:],
) -> i64 {
    var count: i64 = 0;
    match input {
        TuneUri m => {
            relay_step_tune(st, m.deck, m.uri, m.kind, m.allow_local, buf, out_fx, count);
        },
        HttpResponse r => {
            relay_step_http_response(st, r.deck, r.status, r.location, r.metaint, r.now_ns, buf, out_fx, count);
        },
        Chunk c => {
            relay_step_chunk(st, c.deck, c.span, c.eof, c.now_ns, buf, out_fx, count);
        },
        PlaylistBody p => {
            relay_step_playlist(st, p.deck, p.span, p.now_ns, buf, out_fx, count);
        },
        TrackSwitch sw => {
            guard relay_valid_deck(sw.from_deck) && relay_valid_deck(sw.to_deck) else {
                relay_push_fx(out_fx, count, RelayEffect.FailDeck {
                    deck:   sw.to_deck,
                    reason: FailReason.InvalidDeck,
                });
                return count;
            }
            if sw.from_deck != sw.to_deck {
                let to_i = sw.to_deck as i64;
                let from_i = sw.from_deck as i64;
                if st.decks[to_i].phase == DeckPhase.Idle {
                    relay_push_fx(out_fx, count, RelayEffect.PreopenNext {
                        next_deck: sw.to_deck,
                        lead_ms:   sw.crossfade_ms,
                    });
                }
                st.decks[to_i].crossfade_ms = sw.crossfade_ms;
                st.decks[from_i].preopen_fired = false;
                st.active_deck = sw.to_deck;
                relay_push_fx(out_fx, count, RelayEffect.SwapDecks {
                    from_deck: sw.from_deck,
                    to_deck:   sw.to_deck,
                });
            }
        },
        ClockSample cs => {
            relay_step_clock(st, cs.deck, cs.fed_frames, cs.queued_frames, cs.sample_rate, cs.now_ns, out_fx, count);
        },
        Disconnect dc => {
            guard relay_valid_deck(dc.deck) else { return count; }
            let d_idx = dc.deck as i64;
            if st.decks[d_idx].phase != DeckPhase.Idle && st.decks[d_idx].phase != DeckPhase.Failed {
                relay_schedule_reconnect(st.decks[d_idx], dc.deck, dc.now_ns, out_fx, count);
            }
        },
        Tick tk => {
            relay_step_tick(st, tk.now_ns, out_fx, count);
        },
    }
    return count;
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Adapter feeding `kometa::M3u8Cursor` items into `kometa_relay` without duplicating HLS parsing.
namespace kometa_relay;

import kometa from "..";

// Returns true when `raw` looks like an absolute or scheme-relative URI.
fn relay_is_abs_or_scheme_rel(raw: const u8[:]) -> bool {
    if raw.len >= 2 && raw[0] == '/' && raw[1] == '/' {
        return true;
    }
    for i in 0..max(0, raw.len - 2) {
        if raw[i] == ':' && raw[i + 1] == '/' && raw[i + 2] == '/' {
            return true;
        }
    }
    return false;
}

// Converts an `M3u8Span` relative to `base_off` inside caller `buf` into a `ByteSpan`.
inline fn relay_m3u8_span(base_off: u32, sp: kometa::M3u8Span, body_len: i64) -> ByteSpan {
    let lo = clamp(sp.start, 0, body_len);
    let hi = clamp(sp.end, lo, body_len);
    return ByteSpan {
        off: base_off + (lo as! u32),
        len: (hi - lo) as! u32,
    };
}

struct M3u8ScanAcc {
    best_var_span: ByteSpan = ByteSpan { .. },
    best_bw:       u64      = 0,
    has_var:       bool     = false,
    init_span:     ByteSpan = ByteSpan { .. },
    saw_segment:   bool     = false,
}

// Parses an HLS playlist slice via `kometa::m3u8_open` and emits deduplicated
// `FetchSegment`, redirect `ConnectHttp`, `BlockRedirect`, `WaitUntil`, or `FailDeck` effects.
fn relay_dispatch_m3u8_playlist(
    st:       RelayState&,
    deck:     u8,
    playlist: ByteSpan,
    now_ns:   u64,
    buf:      const u8[:],
    out_fx:   RelayEffect[:],
) -> i64 {
    var count: i64 = 0;
    guard relay_valid_deck(deck) else {
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.InvalidDeck });
        return count;
    }
    let d_idx = deck as i64;
    let base_off = clamp(playlist.off as i64, 0, buf.len) as! u32;
    let body = playlist.slice(buf);
    var cur, ok = kometa::m3u8_open(body);
    guard ok else {
        st.decks[d_idx].phase = DeckPhase.Failed;
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadPlaylist });
        return count;
    }

    var acc = M3u8ScanAcc { init_span: st.decks[d_idx].init_map_span, .. };

    loop {
        let item = cur.next(body);
        match item {
            InitMap m => {
                let map_uri = m.map.uri.slice(body);
                guard map_uri.len > 0 else {
                    st.decks[d_idx].phase = DeckPhase.Failed;
                    relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadPlaylist });
                    return count;
                }
                if relay_is_abs_or_scheme_rel(map_uri) {
                    let sec = relay_check_redirect(st.decks[d_idx], map_uri, st.decks[d_idx].allow_local, true);
                    if sec != SecurityReason.None {
                        let bad_sp = relay_m3u8_span(base_off, m.map.uri, body.len);
                        st.decks[d_idx].phase = DeckPhase.Failed;
                        relay_push_fx(out_fx, count, RelayEffect.BlockRedirect { deck: deck, target: bad_sp, reason: sec });
                        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.RedirectDenied });
                        return count;
                    }
                }
                acc.init_span = relay_m3u8_span(base_off, m.map.uri, body.len);
                st.decks[d_idx].init_map_span = acc.init_span;
            },
            Variant v => {
                if !acc.has_var || v.var_info.bandwidth > acc.best_bw {
                    acc.best_bw = v.var_info.bandwidth;
                    acc.best_var_span = relay_m3u8_span(base_off, v.var_info.uri, body.len);
                    acc.has_var = true;
                }
            },
            Segment s => {
                acc.saw_segment = true;
                let seg_uri_raw = s.seg.uri.slice(body);
                let seg_sp = relay_m3u8_span(base_off, s.seg.uri, body.len);
                if relay_is_abs_or_scheme_rel(seg_uri_raw) {
                    let sec = relay_check_redirect(st.decks[d_idx], seg_uri_raw, st.decks[d_idx].allow_local, true);
                    if sec != SecurityReason.None {
                        st.decks[d_idx].phase = DeckPhase.Failed;
                        relay_push_fx(out_fx, count, RelayEffect.BlockRedirect { deck: deck, target: seg_sp, reason: sec });
                        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.RedirectDenied });
                        return count;
                    }
                }
                let br_off: u64 = if s.seg.byte_range_off >= 0 { s.seg.byte_range_off as! u64 } else { 0 };
                let br_len: u64 = if s.seg.byte_range_len >= 0 { s.seg.byte_range_len as! u64 } else { 0 };
                let _ = relay_emit_segment(
                    st.decks[d_idx],
                    deck,
                    s.seg.sequence,
                    seg_sp,
                    acc.init_span,
                    br_off,
                    br_len,
                    out_fx,
                    count,
                );
            },
            End => { break; },
            Error => {
                st.decks[d_idx].phase = DeckPhase.Failed;
                relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadPlaylist });
                return count;
            },
        }
    }

    if cur.header.kind == kometa::M3u8PlaylistKind.Media {
        if cur.header.target_duration_sec == 0 || cur.header.target_duration_sec > RELAY_HLS_MAX_TARGET_SEC {
            st.decks[d_idx].phase = DeckPhase.Failed;
            relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadPlaylist });
            return count;
        }
        st.decks[d_idx].target_duration_ms = cur.header.target_duration_sec * 1_000;
        st.decks[d_idx].end_list = cur.header.end_list;
        if cur.header.end_list {
            st.decks[d_idx].phase = DeckPhase.Draining;
        } else {
            let wake_ns = now_ns + relay_hls_reload_wait_ns(st.decks[d_idx].target_duration_ms);
            st.decks[d_idx].phase = DeckPhase.Reloading;
            st.decks[d_idx].wake_ns = wake_ns;
            st.decks[d_idx].wait_reason = WaitReason.HlsReload;
            relay_push_fx(out_fx, count, RelayEffect.WaitUntil {
                deck:    deck,
                wake_ns: wake_ns,
                reason:  WaitReason.HlsReload,
            });
        }
        return count;
    }

    if acc.has_var {
        let var_raw = acc.best_var_span.slice(buf);
        if relay_is_abs_or_scheme_rel(var_raw) {
            let sec = relay_check_redirect(st.decks[d_idx], var_raw, st.decks[d_idx].allow_local, true);
            if sec != SecurityReason.None {
                st.decks[d_idx].phase = DeckPhase.Failed;
                relay_push_fx(out_fx, count, RelayEffect.BlockRedirect { deck: deck, target: acc.best_var_span, reason: sec });
                relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.RedirectDenied });
                return count;
            }
        }
        st.decks[d_idx].redirect_hops += 1;
        st.decks[d_idx].phase = DeckPhase.Redirecting;
        st.decks[d_idx].last_uri = acc.best_var_span;
        relay_push_fx(out_fx, count, RelayEffect.ConnectHttp {
            deck:    deck,
            uri:     acc.best_var_span,
            attempt: 1,
        });
        return count;
    }

    if !acc.saw_segment {
        st.decks[d_idx].phase = DeckPhase.Failed;
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadPlaylist });
    }
    return count;
}

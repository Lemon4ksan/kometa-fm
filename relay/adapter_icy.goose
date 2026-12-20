// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Adapter driving `kometa::IcyDemuxer` into `kometa_relay` zero-copy audio/metadata effects.
namespace kometa_relay;

import kometa from "..";

// Holds a caller-owned `kometa::IcyDemuxer` paired with a fixed metadata staging slice
// offset base so emitted `EmitTrackTitle` spans remain valid in `meta_out`.
struct RelayIcyAdapter {
    demux:  kometa::IcyDemuxer = kometa::IcyDemuxer { .. },
    active: bool               = false,
}

// Configures `ad` for a validated `icy-metaint` interval (`0` means passthrough).
fn relay_icy_open(ad: RelayIcyAdapter&, slot: DeckRelaySlot&, metaint: i64) -> bool {
    guard metaint >= 0 && metaint <= RELAY_MAX_ICY_METAINT else {
        ad.active = false;
        return false;
    }
    let d, ok = kometa::icy_init(metaint);
    guard ok else {
        ad.active = false;
        return false;
    }
    ad.demux = d;
    ad.active = true;
    slot.icy_metaint = metaint as! u32;
    slot.icy_rem = metaint as! u32;
    slot.icy_meta_len = 0;
    return true;
}

// Copies the latest raw metadata bytes into `meta_out` and emits `EmitTrackTitle`
// with `ByteSpan` indices relative to `meta_out`.
fn relay_icy_emit_meta(
    raw_meta: const u8[:],
    meta_out: u8[:],
    deck:     u8,
    out_fx:   RelayEffect[:],
    count:    i64&,
) {
    let clamped_n = min(raw_meta.len, min(meta_out.len, RELAY_MAX_ICY_META_BYTES));
    guard clamped_n > 0 else { return; }
    for i in clamped_n {
        meta_out[i] = raw_meta[i];
    }
    let view = meta_out[..clamped_n];
    let spans = kometa::icy_parse_metadata(view);
    guard spans.has_title || spans.has_url else { return; }

    let t_sp = if spans.has_title && spans.title_start >= 0 && spans.title_end >= spans.title_start && spans.title_end <= clamped_n {
        ByteSpan { off: spans.title_start as! u32, len: (spans.title_end - spans.title_start) as! u32 }
    } else {
        ByteSpan { .. }
    };
    let u_sp = if spans.has_url && spans.url_start >= 0 && spans.url_end >= spans.url_start && spans.url_end <= clamped_n {
        ByteSpan { off: spans.url_start as! u32, len: (spans.url_end - spans.url_start) as! u32 }
    } else {
        ByteSpan { .. }
    };
    relay_push_fx(out_fx, count, RelayEffect.EmitTrackTitle {
        deck:  deck,
        title: t_sp,
        url:   u_sp,
    });
}

// Steps `ad` across `chunk_span` inside `buf` (including 1-byte fragmented chunks).
// Mirrors demuxer countdown fields into `RelayState.decks[deck]`.
fn relay_icy_feed(
    st:         RelayState&,
    ad:         RelayIcyAdapter&,
    deck:       u8,
    chunk_span: ByteSpan,
    buf:        const u8[:],
    meta_out:   u8[:],
    out_fx:     RelayEffect[:],
) -> i64 {
    var count: i64 = 0;
    guard relay_valid_deck(deck) else {
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.InvalidDeck });
        return count;
    }
    let d_idx = deck as i64;
    guard ad.active else {
        st.decks[d_idx].phase = DeckPhase.Failed;
        relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadMetaint });
        return count;
    }

    let base_off = clamp(chunk_span.off as i64, 0, buf.len);
    let view = chunk_span.slice(buf);
    let view_len = view.len;
    var pos: i64 = 0;
    while pos < view_len {
        let consumed, ev = ad.demux.step(view[pos..]);
        match ev {
            Audio a => {
                if a.end > a.start {
                    let abs_off = base_off + pos + a.start;
                    let abs_len = a.end - a.start;
                    if st.decks[d_idx].phase == DeckPhase.Probing || st.decks[d_idx].phase == DeckPhase.Connecting {
                        st.decks[d_idx].phase = DeckPhase.Playing;
                    }
                    relay_push_fx(out_fx, count, RelayEffect.EmitAudioSpan {
                        deck: deck,
                        span: ByteSpan { off: abs_off as! u32, len: abs_len as! u32 },
                    });
                }
            },
            Metadata => {
                relay_icy_emit_meta(ad.demux.meta_bytes(), meta_out, deck, out_fx, count);
            },
            EmptyMetadata => {},
            NeedMore => {},
            Error => {
                st.decks[d_idx].phase = DeckPhase.Failed;
                relay_push_fx(out_fx, count, RelayEffect.FailDeck { deck: deck, reason: FailReason.BadMetaint });
                return count;
            },
        }
        guard consumed > 0 else { break; }
        pos += consumed;
    }

    st.decks[d_idx].icy_rem = max(0, ad.demux.audio_remaining) as! u32;
    st.decks[d_idx].icy_meta_len = max(0, ad.demux.meta_buf.len) as! u32;
    return count;
}

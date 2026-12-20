// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// === kometa_relay pipeline ===
//
//  caller buf: const u8[:]  +  RelayInput
//            |
//            v
//    +---------------+     +------------------+
//    |   uri_guard   |<--->|   RelayState     |
//    | SSRF / hops / |     | decks[2] (flat)  |
//    | UTF-8 clamp   |     | active_deck      |
//    +---------------+     | SMTC throttle    |
//            |             +------------------+
//            v                      |
//    +---------------+              v
//    |  step() pure  |-----> RelayEffect[:]
//    | 0 globals     |     (ConnectHttp,
//    | 0 heap allocs |      BlockRedirect,
//    +---------------+      WaitUntil,
//        ^       ^          FetchSegment,
//        |       |          EmitAudioSpan,
//  +-----------+ +-----------+ EmitTrackTitle,
//  | adapter_  | | adapter_  | PreopenNext,
//  | m3u8 /    | | icy /     | SwapDecks,
//  | kometa::  | | smtc      | PushSmtcTimeline,
//  | m3u8      | | (pure POD)| FailDeck)
//  +-----------+ +-----------+
//
// Deterministic fault driver: relay/sim.goose (seed: u64 -> trace hash).

// Flat zero-copy streaming relay IR and two-deck state ledger.
namespace kometa_relay;

const RELAY_MAX_DECKS:          i64 = 2;
const RELAY_MAX_RECONNECTS:     u8  = 5;
const RELAY_BACKOFF_BASE_NS:    u64 = 500_000_000;
const RELAY_BACKOFF_MAX_SHIFT:  u8  = 4;
const RELAY_MAX_REDIRECT_HOPS:  u8  = 8;
const RELAY_REDIRECT_HISTORY:   i64 = 8;
const RELAY_MAX_ICY_METAINT:    u32 = 1_048_576;
const RELAY_MAX_ICY_META_BYTES: u32 = 4_080;
const RELAY_HLS_MIN_RELOAD_NS:  u64 = 1_000_000_000;
const RELAY_HLS_MAX_TARGET_SEC: u32 = 3_600;
const RELAY_SMTC_POS_DIFF_MS:   u64 = 1_500;
const RELAY_SMTC_INTERVAL_NS:   u64 = 1_000_000_000;
const RELAY_PREOPEN_LEAD_MS:    u32 = 350;
const RELAY_URI_MAX_LEN:        i64 = 512;
const RELAY_U64_MAX_NS_PER_MS:  u64 = 1_000_000;

// Offset/length range referencing caller-owned byte storage without copying.
struct ByteSpan {
    off: u32 = 0,
    len: u32 = 0,
}

// Clamps `sp` to `buf` bounds and returns the zero-copy sub-slice.
inline fn slice(sp: ByteSpan, buf: const u8[:]) -> const u8[:] {
    let n = buf.len;
    let lo = clamp(sp.off as i64, 0, n);
    let end_i = min(n, lo + clamp(sp.len as i64, 0, n - lo));
    return buf[lo..end_i];
}

// Declares the ingest framing mode requested for a deck.
enum StreamKind {
    DirectAudio,
    IcyRadio,
    HlsVod,
    HlsLive,
    M3uLinkList,
}

// Flat per-deck state machine phases.
enum DeckPhase {
    Idle,
    Connecting,
    Redirecting,
    Probing,
    Playing,
    Reloading,
    Backoff,
    Draining,
    Failed,
}

// Reason a URI or HTTP redirect was rejected by the Redirect Fence.
enum SecurityReason {
    None,
    LocalHostBlocked,
    PrivateIpBlocked,
    RedirectLoop,
    RedirectLimit,
    InvalidScheme,
    InvalidUri,
}

// Reason a deck entered a timed wait without blocking or sleeping.
enum WaitReason {
    ReconnectBackoff,
    HlsReload,
}

// Terminal failure reason emitted with `FailDeck`.
enum FailReason {
    None,
    InvalidDeck,
    RetriesExhausted,
    RedirectDenied,
    BadPlaylist,
    BadHeader,
    BadMetaint,
}

// Input event delivered to the pure `step()` transition function.
enum RelayInput {
    TuneUri { deck: u8, uri: ByteSpan, kind: StreamKind, allow_local: bool, now_ns: u64 },
    HttpResponse { deck: u8, status: u16, location: ByteSpan, metaint: u32, content_type: ByteSpan, now_ns: u64 },
    Chunk { deck: u8, span: ByteSpan, eof: bool, now_ns: u64 },
    PlaylistBody { deck: u8, span: ByteSpan, now_ns: u64 },
    TrackSwitch { from_deck: u8, to_deck: u8, crossfade_ms: u32, now_ns: u64 },
    ClockSample { deck: u8, fed_frames: u64, queued_frames: u64, sample_rate: u32, now_ns: u64 },
    Disconnect { deck: u8, code: i32, now_ns: u64 },
    Tick { now_ns: u64 },
}

// Output effect written into the caller-provided `RelayEffect[:]` slice.
enum RelayEffect {
    ConnectHttp { deck: u8, uri: ByteSpan, attempt: u8 },
    BlockRedirect { deck: u8, target: ByteSpan, reason: SecurityReason },
    WaitUntil { deck: u8, wake_ns: u64, reason: WaitReason },
    FetchSegment { deck: u8, media_seq: u64, uri: ByteSpan, init_map: ByteSpan, byte_range_off: u64, byte_range_len: u64 },
    EmitAudioSpan { deck: u8, span: ByteSpan },
    EmitTrackTitle { deck: u8, title: ByteSpan, url: ByteSpan },
    PreopenNext { next_deck: u8, lead_ms: u32 },
    SwapDecks { from_deck: u8, to_deck: u8 },
    PushSmtcTimeline { pos_ms: u64, dur_ms: u64 },
    FailDeck { deck: u8, reason: FailReason },
}

// Per-deck streaming, redirect-history, HLS sequence, and backoff state.
struct DeckRelaySlot {
    phase:               DeckPhase                   = DeckPhase.Idle,
    kind:                StreamKind                  = StreamKind.DirectAudio,
    allow_local:         bool                        = false,
    reconnect_attempts:  u8                          = 0,
    wake_ns:             u64                         = 0,
    wait_reason:         WaitReason                  = WaitReason.ReconnectBackoff,
    last_uri:            ByteSpan                    = ByteSpan { .. },
    redirect_hops:       u8                          = 0,
    seen_uri_hashes:     u64[RELAY_REDIRECT_HISTORY] = [0; RELAY_REDIRECT_HISTORY],
    seen_hash_count:     u8                          = 0,
    has_dispatched_seq:  bool                        = false,
    last_dispatched_seq: u64                         = 0,
    target_duration_ms:  u32                         = 0,
    end_list:            bool                        = false,
    init_map_span:       ByteSpan                    = ByteSpan { .. },
    icy_metaint:         u32                         = 0,
    icy_rem:             u32                         = 0,
    icy_meta_len:        u32                         = 0,
    duration_ms:         u64                         = 0,
    last_pos_ms:         u64                         = 0,
    last_clock_ns:       u64                         = 0,
    skew_ms:             i64                         = 0,
    preopen_fired:       bool                        = false,
    crossfade_ms:        u32                         = 0,
}

// Caller-owned two-deck Relay Ledger (zero globals, zero nested root structs).
struct RelayState {
    decks:             DeckRelaySlot[RELAY_MAX_DECKS] = [DeckRelaySlot { .. }; RELAY_MAX_DECKS],
    active_deck:       u8                             = 0,
    preopen_lead_ms:   u32                            = RELAY_PREOPEN_LEAD_MS,
    last_smtc_pos_ms:  u64                            = 0,
    last_smtc_dur_ms:  u64                            = 0,
    last_smtc_push_ns: u64                            = 0,
    smtc_initialized:  bool                           = false,
}

// Resets one deck slot to idle defaults while preserving no prior session state.
fn reset_slot(slot: DeckRelaySlot&) {
    slot = DeckRelaySlot { .. };
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Flat POD message types and protocol constants shared across daemon, CLI, and TUI.
namespace kometa_ipc;

import std;

const API_ROUTE_STATE:     const u8[:] = "/api/v1/state";
const API_ROUTE_CMD:       const u8[:] = "/api/v1/cmd";
const API_ROUTE_PRESETS:   const u8[:] = "/api/v1/presets";
const API_ROUTE_EQ_APO:    const u8[:] = "/api/v1/eq/apo";
const API_ROUTE_QUEUE:     const u8[:] = "/api/v1/queue";
const API_ROUTE_PLAYLISTS: const u8[:] = "/api/v1/playlists";
const API_ROUTE_WS:        const u8[:] = "/ws";

const TOPIC_STATE: const u8[:] = "state";
const TOPIC_VIS:   const u8[:] = "vis";

const VIS1_MAGIC:         const u8[:] = "VIS1";
const VIS1_VERSION:       u8          = 1;
const VIS2_MAGIC:         const u8[:] = "VIS2";
const VIS2_VERSION:       u8          = 2;
const VIS_BAND_CAP:       i64         = 64;
const VIS_SCOPE_CAP:      i64         = 64;
const VIS_GONIO_CAP:      i64         = 32;
const VIS_PCM_CAP:        i64         = 512;
const SNAPSHOT_QUEUE_CAP: i64         = 16;
const QUEUE_TEXT_CAP:     i64         = 49152;
const PLAYLIST_LIST_CAP:  i64         = 32;
const PLAYLIST_NAME_CAP:  i64         = 48;

// Command opcodes accepted by `kometa-d` via HTTP `/api/v1/cmd` or WebSocket.
enum DaemonCmdKind {
    None,
    Play,
    Pause,
    Toggle,
    Next,
    Prev,
    SeekAbsMs,
    SeekRelMs,
    SetVolume,
    SetVolumeRel,
    SetRate,
    SetPitchPreserve,
    SetCrossfade,
    SetCrossfadeCurve,
    SetSilenceTrim,
    SetRepeat,
    SetShuffle,
    SetLufsNorm,
    SetLimiter,
    SetVisTapPreEq,
    EqSetBypass,
    EqSetPreamp,
    EqSetAutoPreamp,
    EqSetMode,
    EqSetBand,
    EqSetGraphicBand,
    EqResetFlat,
    EqLoadPreset,
    EqSavePreset,
    EqDeletePreset,
    QueueOpenUri,
    QueueAddUri,
    QueueRemoveAt,
    QueueMove,
    QueueClear,
    QueueJumpIndex,
    GeneratorStart,
    GeneratorStop,
    RecordToggle,
    SaveClip,
    DeckCueUri,
    DeckSwap,
    Quit,
    PlaylistLoad,
    PlaylistSave,
    PlaylistNew,
    PlaylistDelete,
}

// Flat value command envelope safe for Goose typed queues (`qput`/`qpoll`).
struct DaemonCmd {
    kind:      DaemonCmdKind = DaemonCmdKind.None,
    arg_i64:   i64           = 0,
    arg_i64_b: i64           = 0,
    arg_f64:   f64           = 0.0,
    arg_f64_b: f64           = 0.0,
    arg_f32:   f32           = 0.0,
    arg_bool:  bool          = false,
    arg_u8:    u8            = 0,
    arg_u8_b:  u8            = 0,
    arg_u8_c:  u8            = 0,
    text:      u8[512]       = [0; 512],
    text_len:  u16           = 0,
}

// Flat Equalizer APO `.txt` upload envelope passed from HTTP hub to audio engine.
struct DaemonApoUpload {
    reset: bool     = true,
    data:  u8[4096] = [0; 4096],
    len:   u16      = 0,
}

// Hub -> Audio engine subscription telemetry message.
struct HubMetaMsg {
    vis_subscribers: i32  = 0,
    port:            u16  = 0,
    ready:           bool = true,
}

// Engine/Test -> Hub shutdown trigger queued on its own type.
struct HubStopMsg {
    stop: bool = true,
}

// Engine -> Hub latest formatted Equalizer APO `.txt` cache (`GET /api/v1/eq/apo`).
struct DaemonApoText {
    data: u8[4096] = [0; 4096],
    len:  u16      = 0,
}

// Rolling playlist window entry embedded in `DaemonStateSnapshot`.
struct QueueEntryView {
    title:       u8[64]  = [0; 64],
    title_len:   u8      = 0,
    uri:         u8[128] = [0; 128],
    uri_len:     u8      = 0,
    duration_ms: u64     = 0,
    is_stream:   bool    = false,
}

// Serialized Equalizer band DTO (`channel`: 0=All,1=Left,2=Right; `kind`: BiquadKind ordinal).
struct EqBandDto {
    enabled: bool = true,
    channel: u8   = 0,
    kind:    u8   = 5,
    freq_hz: f64  = 1000.0,
    q:       f64  = 1.4142135623730951,
    gain_db: f64  = 0.0,
}

// Canonical player, queue window, and Equalizer APO snapshot (`state` topic + HTTP GET).
struct DaemonStateSnapshot {
    state_ver:           u64                = 0,
    playing:             bool               = false,
    paused:              bool               = false,
    crossfading:         bool               = false,
    crossfade_alpha:     f32                = 0.0,
    active_deck:         u8                 = 0,
    position_ms:         u64                = 0,
    duration_ms:         u64                = 0,
    seekable:            bool               = false,
    is_live:             bool               = false,
    volume:              f64                = 1.0,
    playback_rate:       f64                = 1.0,
    pitch_preserve:      bool               = true,
    repeat_mode:         u8                 = 0,
    shuffle:             bool               = false,
    crossfade_ms:        u32                = 2500,
    crossfade_curve:     u8                 = 0,
    silence_trim:        bool               = false,
    silence_trim_db:     f32                = -55.0,
    lufs_norm:           bool               = false,
    limiter_enabled:     bool               = true,
    vis_tap_pre_eq:      bool               = false,
    gen_active:          bool               = false,
    gen_kind:            u8                 = 0,
    gen_freq_hz:         f64                = 1000.0,
    gen_gain_db:         f64                = -12.0,
    sample_rate:         u32                = 48000,
    channels:            u8                 = 2,
    format_name:         u8[24]             = [0; 24],
    format_len:          u8                 = 0,
    title:               u8[128]            = [0; 128],
    title_len:           u8                 = 0,
    uri:                 u8[256]            = [0; 256],
    uri_len:             u16                = 0,
    icy_title:           u8[128]            = [0; 128],
    icy_title_len:       u8                 = 0,
    eq_mode:             u8                 = 0,
    eq_bypass:           bool               = false,
    eq_preamp_db:        f64                = 0.0,
    eq_auto_preamp:      bool               = false,
    eq_peak_gain_db:     f64                = 0.0,
    eq_band_count:       i64                = 0,
    eq_bands:            EqBandDto[32]      = [EqBandDto { .. }; 32],
    eq_preset:           u8[64]             = [0; 64],
    eq_preset_len:       u8                 = 0,
    queue_count:         i64                = 0,
    queue_idx:           i64                = -1,
    queue_window_start:  i64                = 0,
    queue_window_len:    i64                = 0,
    queue_items:         QueueEntryView[16] = [QueueEntryView { .. }; 16],
    reconnecting:        bool               = false,
    last_error:          u8[96]             = [0; 96],
    last_error_len:      u8                 = 0,
    recording:           bool               = false,
    rec_ms:              u64                = 0,
    dvr_secs:            u16                = 0,
    clip_count:          u16                = 0,
    cued_active:         bool               = false,
    cued_title:          u8[64]             = [0; 64],
    cued_title_len:      u8                 = 0,
    queue_rev:           u64                = 0,
    playlist_rev:        u64                = 0,
    active_playlist:     u8[48]             = [0; 48],
    active_playlist_len: u8                 = 0,
    bitrate_kbps:        u32                = 0,
    bit_depth:           u8                 = 0,
}

// Compact quantized visualizer telemetry packet streamed over WS `/ws` on `vis` topic.
struct DaemonVisPacket {
    seq:           u64      = 0,
    playing:       bool     = false,
    paused:        bool     = false,
    crossfading:   bool     = false,
    crossfade_a:   f32      = 0.0,
    l_peak_db:     f32      = -120.0,
    r_peak_db:     f32      = -120.0,
    l_rms_db:      f32      = -120.0,
    r_rms_db:      f32      = -120.0,
    l_hold_db:     f32      = -120.0,
    r_hold_db:     f32      = -120.0,
    lufs_s_db:     f32      = -120.0,
    correlation:   f32      = 0.0,
    balance:       f32      = 0.0,
    clip_l:        bool     = false,
    clip_r:        bool     = false,
    lim_active:    bool     = false,
    position_ms:   u64      = 0,
    duration_ms:   u64      = 0,
    band_count:    u8       = 64,
    scope_len:     u8       = 64,
    gonio_len:     u8       = 32,
    levels_q:      u8[64]   = [0; 64],
    peaks_q:       u8[64]   = [0; 64],
    scope_q:       i8[64]   = [0; 64],
    gonio_x:       i8[32]   = [0; 32],
    gonio_y:       i8[32]   = [0; 32],
    levels_l_q:    u8[64]   = [0; 64],
    levels_r_q:    u8[64]   = [0; 64],
    levels_mid_q:  u8[64]   = [0; 64],
    levels_side_q: u8[64]   = [0; 64],
    scope_r_q:     i8[64]   = [0; 64],
    bass_energy:   u8       = 0,
    mid_energy:    u8       = 0,
    high_energy:   u8       = 0,
    beat_pulse:    u8       = 0,
    pcm_len:       u16      = 0,
    pcm_l_q:       i16[512] = [0; 512],
    pcm_r_q:       i16[512] = [0; 512],
}

// Preset list snapshot for `/api/v1/presets` HTTP endpoints.
struct DaemonPresetList {
    count: i64        = 0,
    names: u8[64][64] = [[0; 64]; 64],
    lens:  u8[64]     = [0; 64],
}

// Full serialized JSON queue payload covering up to 128 tracks (`GET /api/v1/queue`).
struct DaemonQueueText {
    data: u8[49152] = [0; 49152],
    len:  u16       = 0,
    rev:  u64       = 0,
}

// Saved playlist list snapshot (`GET /api/v1/playlists`).
struct DaemonPlaylistList {
    names:      u8[48][32] = [[0; 48]; 32],
    lens:       u8[32]     = [0; 32],
    count:      i64        = 0,
    active:     u8[48]     = [0; 48],
    active_len: u8         = 0,
    rev:        u64        = 0,
}

// Zero-copy reference descriptor used to encode one track entry into `DaemonQueueText`.
struct QueueItemRef {
    uri:         const u8[:] = "",
    label:       const u8[:] = "",
    duration_ms: u64         = 0,
    is_stream:   bool        = false,
}

// Decoded track entry parsed from `/api/v1/queue` JSON payload.
struct QueueJsonItem {
    uri:         u8[256] = [0; 256],
    uri_len:     u16     = 0,
    label:       u8[128] = [0; 128],
    label_len:   u8      = 0,
    duration_ms: u64     = 0,
    is_stream:   bool    = false,
}

// Copies UTF-8 `src` into a fixed buffer `dst[:]` and stores the clamped length in `out_len` (`u8`).
fn ipc_set_text8(dst: u8[:], out_len: u8&, src: const u8[:]) {
    let n = min(min(src.len, dst.len), 255);
    for i in n { dst[i] = src[i]; }
    out_len = n as! u8;
}

// Copies UTF-8 `src` into a fixed buffer `dst[:]` and stores the clamped length in `out_len` (`u16`).
fn ipc_set_text16(dst: u8[:], out_len: u16&, src: const u8[:]) {
    let n = min(min(src.len, dst.len), 65535);
    for i in n { dst[i] = src[i]; }
    out_len = n as! u16;
}

// Returns the valid slice view of a fixed buffer paired with a byte/u16 length field.
inline fn ipc_text(buf: const u8[:], len: i64) -> const u8[:] {
    let n = clamp(len, 0, buf.len);
    return buf[..n];
}

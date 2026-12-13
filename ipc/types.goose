// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Flat POD message types and protocol constants shared across daemon, CLI, and TUI.
namespace kometa_ipc;

import std;

const API_ROUTE_STATE:       const u8[:] = "/api/v1/state";
const API_ROUTE_CMD:         const u8[:] = "/api/v1/cmd";
const API_ROUTE_PRESETS:     const u8[:] = "/api/v1/presets";
const API_ROUTE_EQ_APO:      const u8[:] = "/api/v1/eq/apo";
const API_ROUTE_QUEUE:       const u8[:] = "/api/v1/queue";
const API_ROUTE_PLAYLISTS:   const u8[:] = "/api/v1/playlists";
const API_ROUTE_SOURCES:     const u8[:] = "/api/v1/sources";
const API_ROUTE_SOURCES_CFG: const u8[:] = "/api/v1/sources/config";
const API_ROUTE_AUDIO_DEVS:  const u8[:] = "/api/v1/audio/devices";
const API_ROUTE_WS:          const u8[:] = "/ws";
const API_ROUTE_PLUGIN_WS:   const u8[:] = "/ws/plugin";

const TOPIC_STATE:     const u8[:] = "state";
const TOPIC_VIS:       const u8[:] = "vis";
const TOPIC_PLUGIN_UI: const u8[:] = "plugin_ui";

const EXT_ROUTE_NONE:             u8 = 0;
const EXT_ROUTE_VIRTUAL_CABLE:    u8 = 1;
const EXT_ROUTE_PROCESS_LOOPBACK: u8 = 2;
const EXT_ROUTE_CONTROL_ONLY:     u8 = 3;

const PLUGIN_STATUS_STOPPED:   u8 = 0;
const PLUGIN_STATUS_PLAYING:   u8 = 1;
const PLUGIN_STATUS_PAUSED:    u8 = 2;
const PLUGIN_STATUS_BUFFERING: u8 = 3;

const PLUGIN_REPEAT_OFF:     u8 = 0;
const PLUGIN_REPEAT_CONTEXT: u8 = 1;
const PLUGIN_REPEAT_TRACK:   u8 = 2;

const PLUGIN_ACT_PLAY:    u16 = 1;
const PLUGIN_ACT_PAUSE:   u16 = 2;
const PLUGIN_ACT_NEXT:    u16 = 4;
const PLUGIN_ACT_PREV:    u16 = 8;
const PLUGIN_ACT_SEEK:    u16 = 16;
const PLUGIN_ACT_VOLUME:  u16 = 32;
const PLUGIN_ACT_SHUFFLE: u16 = 64;
const PLUGIN_ACT_REPEAT:  u16 = 128;
const PLUGIN_ACT_QUEUE:   u16 = 256;
const PLUGIN_ACT_TOGGLE:  u16 = 512;

const PLUGIN_CAP_PLAY:    u32 = 1;
const PLUGIN_CAP_PAUSE:   u32 = 2;
const PLUGIN_CAP_NEXT:    u32 = 4;
const PLUGIN_CAP_PREV:    u32 = 8;
const PLUGIN_CAP_SEEK:    u32 = 16;
const PLUGIN_CAP_VOLUME:  u32 = 32;
const PLUGIN_CAP_SHUFFLE: u32 = 64;
const PLUGIN_CAP_REPEAT:  u32 = 128;
const PLUGIN_CAP_QUEUE:   u32 = 256;
const PLUGIN_CAP_TOGGLE:  u32 = 512;
const PLUGIN_CAP_UI:      u32 = 1024;

const PLUGIN_QUEUE_PREV_CAP:     i64 = 10;
const PLUGIN_QUEUE_UPCOMING_CAP: i64 = 50;

const PLUGIN_QUEUE_SRC_CONTEXT:  u8 = 0;
const PLUGIN_QUEUE_SRC_QUEUE:    u8 = 1;
const PLUGIN_QUEUE_SRC_AUTOPLAY: u8 = 2;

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
    SourceActivate,
    SourceDeactivate,
    SourceRestart,
    SetOutputDevice,
    RefreshAudioDevices,
    PlaylistNewPreserve,
    SourceUiAction,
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
    state_ver:            u64                = 0,
    playing:              bool               = false,
    paused:               bool               = false,
    crossfading:          bool               = false,
    crossfade_alpha:      f32                = 0.0,
    active_deck:          u8                 = 0,
    position_ms:          u64                = 0,
    duration_ms:          u64                = 0,
    seekable:             bool               = false,
    is_live:              bool               = false,
    volume:               f64                = 1.0,
    playback_rate:        f64                = 1.0,
    pitch_preserve:       bool               = true,
    repeat_mode:          u8                 = 0,
    shuffle:              bool               = false,
    crossfade_ms:         u32                = 2500,
    crossfade_curve:      u8                 = 0,
    silence_trim:         bool               = false,
    silence_trim_db:      f32                = -55.0,
    lufs_norm:            bool               = false,
    limiter_enabled:      bool               = true,
    vis_tap_pre_eq:       bool               = false,
    gen_active:           bool               = false,
    gen_kind:             u8                 = 0,
    gen_freq_hz:          f64                = 1000.0,
    gen_gain_db:          f64                = -12.0,
    sample_rate:          u32                = 48000,
    channels:             u8                 = 2,
    format_name:          u8[24]             = [0; 24],
    format_len:           u8                 = 0,
    title:                u8[128]            = [0; 128],
    title_len:            u8                 = 0,
    uri:                  u8[256]            = [0; 256],
    uri_len:              u16                = 0,
    icy_title:            u8[128]            = [0; 128],
    icy_title_len:        u8                 = 0,
    eq_mode:              u8                 = 0,
    eq_bypass:            bool               = false,
    eq_preamp_db:         f64                = 0.0,
    eq_auto_preamp:       bool               = false,
    eq_peak_gain_db:      f64                = 0.0,
    eq_band_count:        i64                = 0,
    eq_bands:             EqBandDto[32]      = [EqBandDto { .. }; 32],
    eq_preset:            u8[64]             = [0; 64],
    eq_preset_len:        u8                 = 0,
    queue_count:          i64                = 0,
    queue_idx:            i64                = -1,
    queue_window_start:   i64                = 0,
    queue_window_len:     i64                = 0,
    queue_items:          QueueEntryView[16] = [QueueEntryView { .. }; 16],
    reconnecting:         bool               = false,
    last_error:           u8[96]             = [0; 96],
    last_error_len:       u8                 = 0,
    recording:            bool               = false,
    rec_ms:               u64                = 0,
    dvr_secs:             u16                = 0,
    clip_count:           u16                = 0,
    cued_active:          bool               = false,
    cued_title:           u8[64]             = [0; 64],
    cued_title_len:       u8                 = 0,
    queue_rev:            u64                = 0,
    playlist_rev:         u64                = 0,
    active_playlist:      u8[48]             = [0; 48],
    active_playlist_len:  u8                 = 0,
    bitrate_kbps:         u32                = 0,
    bit_depth:            u8                 = 0,
    ext_active:           bool               = false,
    ext_id:               u8[32]             = [0; 32],
    ext_id_len:           u8                 = 0,
    ext_name:             u8[48]             = [0; 48],
    ext_name_len:         u8                 = 0,
    ext_artist:           u8[96]             = [0; 96],
    ext_artist_len:       u8                 = 0,
    ext_album:            u8[96]             = [0; 96],
    ext_album_len:        u8                 = 0,
    ext_attrib_label:     u8[32]             = [0; 32],
    ext_attrib_label_len: u8                 = 0,
    ext_attrib_url:       u8[128]            = [0; 128],
    ext_attrib_url_len:   u8                 = 0,
    ext_url:              u8[192]            = [0; 192],
    ext_url_len:          u8                 = 0,
    ext_cover_url:        u8[192]            = [0; 192],
    ext_cover_url_len:    u8                 = 0,
    ext_audio_badge:      u8[32]             = [0; 32],
    ext_audio_badge_len:  u8                 = 0,
    ext_device_name:      u8[64]             = [0; 64],
    ext_device_name_len:  u8                 = 0,
    ext_notice:           u8[128]            = [0; 128],
    ext_notice_len:       u8                 = 0,
    ext_route_mode:       u8                 = 0,
    ext_connected:        bool               = false,
    ext_logged_in:        bool               = false,
    ext_is_active:        bool               = false,
    ext_shuffle:          bool               = false,
    ext_repeat:           u8                 = 0,
    ext_volume:           u8                 = 0,
    ext_pos_ms:           u64                = 0,
    ext_sync_mono_ms:     u64                = 0,
    ext_speed:            f32                = 1.0,
    ext_dur_ms:           u64                = 0,
    ext_actions_mask:     u16                = 0,
    policy_no_dvr:        bool               = false,
    policy_no_record:     bool               = false,
    policy_no_restream:   bool               = false,
    policy_no_crossfade:  bool               = false,
    out_dev_id:           u8[128]            = [0; 128],
    out_dev_id_len:       u8                 = 0,
    out_dev_fallback:     bool               = false,
    meta_track_num:       u16                = 0,
    meta_genre:           u8[32]             = [0; 32],
    meta_genre_len:       u8                 = 0,
    meta_codec:           u8[24]             = [0; 24],
    meta_codec_len:       u8                 = 0,
    meta_lufs_db:         f32                = 0.0,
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

// External source plugin handshake message (`hub_worker` -> `engine`).
struct PluginHelloMsg {
    id:                u8[32]  = [0; 32],
    id_len:            u8      = 0,
    target_pid:        u64     = 0,
    audio_route_hint:  u8[32]  = [0; 32],
    route_hint_len:    u8      = 0,
    capture_device_id: u8[128] = [0; 128],
    capture_dev_len:   u8      = 0,
    audio_badge:       u8[32]  = [0; 32],
    audio_badge_len:   u8      = 0,
    allow_dvr:         bool    = false,
    allow_record:      bool    = false,
    allow_restream:    bool    = false,
    allow_crossfade:   bool    = false,
    require_attrib:    bool    = true,
    has_policy:        bool    = false,
}

// External source plugin playback & metadata update (`hub_worker` -> `engine`).
struct PluginStateMsg {
    id:                u8[32]  = [0; 32],
    id_len:            u8      = 0,
    connected:         bool    = false,
    logged_in:         bool    = false,
    is_active:         bool    = false,
    device_name:       u8[64]  = [0; 64],
    device_name_len:   u8      = 0,
    status:            u8      = 0,
    title:             u8[128] = [0; 128],
    title_len:         u8      = 0,
    artist:            u8[96]  = [0; 96],
    artist_len:        u8      = 0,
    album:             u8[96]  = [0; 96],
    album_len:         u8      = 0,
    track_uri:         u8[256] = [0; 256],
    track_uri_len:     u16     = 0,
    external_url:      u8[192] = [0; 192],
    external_url_len:  u8      = 0,
    cover_url:         u8[192] = [0; 192],
    cover_url_len:     u8      = 0,
    duration_ms:       u64     = 0,
    position_ms:       u64     = 0,
    timestamp_ms:      u64     = 0,
    recv_mono_ms:      u64     = 0,
    speed:             f32     = 1.0,
    volume:            u8      = 0,
    shuffle:           bool    = false,
    repeat:            u8      = 0,
    available_actions: u16     = 0,
    audio_badge:       u8[32]  = [0; 32],
    audio_badge_len:   u8      = 0,
    notice:            u8[128] = [0; 128],
    notice_len:        u8      = 0,
}

// Single external source queue entry used in `PluginQueueMsg`.
struct PluginQueueEntry {
    uri:         u8[160] = [0; 160],
    uri_len:     u8      = 0,
    title:       u8[96]  = [0; 96],
    title_len:   u8      = 0,
    artist:      u8[64]  = [0; 64],
    artist_len:  u8      = 0,
    album:       u8[64]  = [0; 64],
    album_len:   u8      = 0,
    duration_ms: u64     = 0,
    source:      u8      = 0,
}

// External source queue snapshot (`hub_worker` -> `engine`, capped at 10 prev + 50 upcoming).
struct PluginQueueMsg {
    id:             u8[32]               = [0; 32],
    id_len:         u8                   = 0,
    prev_count:     u8                   = 0,
    upcoming_count: u8                   = 0,
    previous:       PluginQueueEntry[10] = [PluginQueueEntry { .. }; 10],
    upcoming:       PluginQueueEntry[50] = [PluginQueueEntry { .. }; 50],
}

// External source plugin diagnostic/error notice (`hub_worker` -> `engine`).
struct PluginErrorMsg {
    id:             u8[32]  = [0; 32],
    id_len:         u8      = 0,
    code:           u8[48]  = [0; 48],
    code_len:       u8      = 0,
    message:        u8[128] = [0; 128],
    message_len:    u8      = 0,
    action_url:     u8[192] = [0; 192],
    action_url_len: u8      = 0,
}

// Notification queued when a source plugin disconnects or exits (`hub_worker`/supervisor -> `engine`).
struct PluginDisconnectMsg {
    id:         u8[32]  = [0; 32],
    id_len:     u8      = 0,
    exit_code:  i32     = 0,
    reason:     u8[128] = [0; 128],
    reason_len: u8      = 0,
}

// Pre-serialized JSON command/config/UI-action frame queued from `engine` to `hub_worker` for `/ws/plugin`.
struct PluginHostOutboundMsg {
    id:       u8[32]   = [0; 32],
    id_len:   u8       = 0,
    data:     u8[4096] = [0; 4096],
    len:      u16      = 0,
    is_close: bool     = false,
}

// Cached `GET /api/v1/sources` JSON sidecar queued from `engine` to `hub_worker` (secrets masked).
struct DaemonSourcesListJson {
    data: u8[16384] = [0; 16384],
    len:  u16       = 0,
    rev:  u64       = 0,
}

// Cached `GET /api/v1/audio/devices` JSON sidecar queued from `engine` to `hub_worker`.
struct DaemonAudioDevicesJson {
    data: u8[16384] = [0; 16384],
    len:  u16       = 0,
    rev:  u64       = 0,
}

// Write-only source configuration update queued from `POST /api/v1/sources/config` to `engine`.
struct DaemonSourceConfigSaveMsg {
    req_id: u64      = 0,
    id:     u8[32]   = [0; 32],
    id_len: u8       = 0,
    json:   u8[4096] = [0; 4096],
    len:    u16      = 0,
}

// Synchronous validation acknowledgement from `engine` back to `hub_worker` for `POST /api/v1/sources/config`.
struct DaemonSourceConfigAck {
    req_id:  u64     = 0,
    ok:      bool    = false,
    status:  u16     = 200,
    id:      u8[32]  = [0; 32],
    id_len:  u8      = 0,
    message: u8[192] = [0; 192],
    msg_len: u8      = 0,
}

// Declarative plugin UI tree JSON (`plugin_ui` WS topic + `hub_worker` -> `engine` / TUI).
struct PluginUiTreeJson {
    id:       u8[32]    = [0; 32],
    id_len:   u8        = 0,
    revision: u64       = 0,
    data:     u8[16384] = [0; 16384],
    len:      u16       = 0,
}

// Clamps byte length <= `max_bytes` without splitting a multi-byte UTF-8 sequence.
fn ipc_utf8_clamp_len(src: const u8[:], max_bytes: i64) -> i64 {
    let n = min(src.len, max_bytes);
    guard n > 0 && n < src.len else { return max(0, n); }
    if (src[n] & 0xC0) != 0x80 { return n; }
    var k = n - 1;
    var steps = 0;
    while k >= 0 && steps < 3 && (src[k] & 0xC0) == 0x80 {
        k -= 1;
        steps += 1;
    }
    guard k >= 0 else { return n; }
    let b = src[k];
    let seq_len = if (b & 0xE0) == 0xC0 {
        2
    } else if (b & 0xF0) == 0xE0 {
        3
    } else if (b & 0xF8) == 0xF0 {
        4
    } else {
        0
    };
    if seq_len > 0 && k + seq_len > n {
        return k;
    }
    return n;
}

// Copies UTF-8 `src` into a fixed buffer `dst[:]` at a UTF-8 boundary and stores length in `out_len` (`u8`).
fn ipc_set_text8(dst: u8[:], out_len: u8&, src: const u8[:]) {
    let cap = min(dst.len, 255);
    let n = ipc_utf8_clamp_len(src, cap);
    guard n >= 0 && n <= dst.len && n <= src.len else {
        out_len = 0;
        return;
    }
    for i in n { dst[i] = src[i]; }
    out_len = n as! u8;
}

// Copies UTF-8 `src` into a fixed buffer `dst[:]` at a UTF-8 boundary and stores length in `out_len` (`u16`).
fn ipc_set_text16(dst: u8[:], out_len: u16&, src: const u8[:]) {
    let cap = min(dst.len, 65535);
    let n = ipc_utf8_clamp_len(src, cap);
    guard n >= 0 && n <= dst.len && n <= src.len else {
        out_len = 0;
        return;
    }
    for i in n { dst[i] = src[i]; }
    out_len = n as! u16;
}

// Returns the valid slice view of a fixed buffer paired with a byte/u16 length field.
inline fn ipc_text(buf: const u8[:], len: i64) -> const u8[:] {
    let n = if len <= 0 { 0 } else if len >= buf.len { buf.len } else { len };
    return buf[..n];
}

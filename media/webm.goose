// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation WebM / Matroska EBML audio demuxer, Cues seeker,
// Vorbis CodecPrivate Xiph splitter, and SimpleBlock/BlockGroup lacing cursor.
namespace kometa;

import std;

// EBML / Matroska limits and constants.
const WEBM_MAX_NESTING:             i64 = 16;
const WEBM_MAX_ID_BYTES:            i64 = 4;
const WEBM_MAX_SIZE_BYTES:          i64 = 8;
const WEBM_MAX_HEADER_STRIP:        i64 = 16;
const WEBM_MAX_AAC_ASC_BYTES:       i64 = 64;
const WEBM_ALAC_COOKIE_LEN:         i64 = 24;
const WEBM_DEFAULT_TC_NS:           u64 = 1_000_000;
const WEBM_DEFAULT_SR_HZ:           f64 = 8000.0;
const WEBM_USEC_PER_NSEC:           u64 = 1_000;
const WEBM_MAX_I64_U64:             u64 = 9_223_372_036_854_775_807;
const WEBM_MAX_U64:                 u64 = 0xFFFF_FFFF_FFFF_FFFF;
const WEBM_TRACK_AUDIO:             u64 = 2;
const WEBM_COMP_ALGO_ZLIB:          u64 = 0;
const WEBM_COMP_ALGO_BZLIB:         u64 = 1;
const WEBM_COMP_ALGO_LZO1X:         u64 = 2;
const WEBM_COMP_ALGO_HEADER_STRIP:  u64 = 3;
const WEBM_CONTENT_ENC_COMPRESSION: u64 = 0;
const WEBM_CONTENT_ENC_SCOPE_FRAME: u64 = 1;
const WEBM_WFMT_EXTENSIBLE:         u16 = 0xFFFE;

// ISO/IEC 14496-3 AudioSpecificConfig sampling frequency index table (entries 0..12).
const WEBM_AAC_SAMPLE_RATES: u32[13] = [
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
    16000, 12000, 11025, 8000, 7350,
];

// ISO/IEC 14496-3 AudioSpecificConfig channel configuration counts (`0..7`).
const WEBM_ASC_CHANNEL_COUNTS: u8[8] = [0, 1, 2, 3, 4, 5, 6, 8];

const WEBM_ALAC_MAX_CHANNELS:    u8  = 8;
const WEBM_ALAC_MAX_SAMPLE_RATE: u32 = 768000;

// Microsoft `WAVEFORMATEXTENSIBLE` KSDATAFORMAT_SUBTYPE GUID 14-byte tail.
const WEBM_WAV_SUBFORMAT_TAIL: u8[14] = [
    0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00,
    0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];

// Power-of-two constants for pure-Goose IEEE-754 f32/f64 decoding without libm.
const WEBM_POW2_P1:  f64 = 2.0;
const WEBM_POW2_P2:  f64 = 4.0;
const WEBM_POW2_P4:  f64 = 16.0;
const WEBM_POW2_P8:  f64 = 256.0;
const WEBM_POW2_P16: f64 = 65536.0;
const WEBM_POW2_P32: f64 = 4294967296.0;
const WEBM_POW2_P64: f64 = 4294967296.0 * 4294967296.0;

const WEBM_POW2_N1:  f64 = 0.5;
const WEBM_POW2_N2:  f64 = 0.25;
const WEBM_POW2_N4:  f64 = 0.0625;
const WEBM_POW2_N8:  f64 = 1.0 / 256.0;
const WEBM_POW2_N16: f64 = 1.0 / 65536.0;
const WEBM_POW2_N32: f64 = 1.0 / 4294967296.0;
const WEBM_POW2_N64: f64 = 1.0 / (4294967296.0 * 4294967296.0);

// EBML and Matroska / WebM element IDs.
const WEBM_ID_EBML:                  u32 = 0x1A45DFA3;
const WEBM_ID_EBML_VERSION:          u32 = 0x4286;
const WEBM_ID_EBML_READ_VERSION:     u32 = 0x42F7;
const WEBM_ID_EBML_MAX_ID_LEN:       u32 = 0x42F2;
const WEBM_ID_EBML_MAX_SIZE_LEN:     u32 = 0x42F3;
const WEBM_ID_DOC_TYPE:              u32 = 0x4282;
const WEBM_ID_DOC_TYPE_VERSION:      u32 = 0x4287;
const WEBM_ID_DOC_TYPE_READ_VERSION: u32 = 0x4285;
const WEBM_ID_VOID:                  u32 = 0xEC;
const WEBM_ID_CRC32:                 u32 = 0xBF;

const WEBM_ID_SEGMENT:     u32 = 0x18538067;
const WEBM_ID_SEEK_HEAD:   u32 = 0x114D9B74;
const WEBM_ID_INFO:        u32 = 0x1549A966;
const WEBM_ID_TRACKS:      u32 = 0x1654AE6B;
const WEBM_ID_CLUSTER:     u32 = 0x1F43B675;
const WEBM_ID_CUES:        u32 = 0x1C53BB6B;
const WEBM_ID_TAGS:        u32 = 0x1254C367;
const WEBM_ID_CHAPTERS:    u32 = 0x1043A770;
const WEBM_ID_ATTACHMENTS: u32 = 0x1941A469;

const WEBM_ID_TIMECODE_SCALE: u32 = 0x2AD7B1;
const WEBM_ID_DURATION:       u32 = 0x4489;

const WEBM_ID_TRACK_ENTRY:         u32 = 0xAE;
const WEBM_ID_TRACK_NUMBER:        u32 = 0xD7;
const WEBM_ID_TRACK_UID:           u32 = 0x73C5;
const WEBM_ID_TRACK_TYPE:          u32 = 0x83;
const WEBM_ID_DEFAULT_DURATION:    u32 = 0x23E383;
const WEBM_ID_CODEC_ID:            u32 = 0x86;
const WEBM_ID_CODEC_PRIVATE:       u32 = 0x63A2;
const WEBM_ID_CODEC_DELAY:         u32 = 0x56AA;
const WEBM_ID_SEEK_PRE_ROLL:       u32 = 0x56BB;
const WEBM_ID_AUDIO:               u32 = 0xE1;
const WEBM_ID_SAMPLING_FREQ:       u32 = 0xB5;
const WEBM_ID_OUT_SAMPLING_FREQ:   u32 = 0x78B5;
const WEBM_ID_CHANNELS:            u32 = 0x9F;
const WEBM_ID_BIT_DEPTH:           u32 = 0x6264;
const WEBM_ID_CONTENT_ENCODINGS:   u32 = 0x6D80;
const WEBM_ID_CONTENT_ENCODING:    u32 = 0x6240;
const WEBM_ID_CONTENT_ENC_ORDER:   u32 = 0x5031;
const WEBM_ID_CONTENT_ENC_SCOPE:   u32 = 0x5032;
const WEBM_ID_CONTENT_ENC_TYPE:    u32 = 0x5033;
const WEBM_ID_CONTENT_COMPRESSION: u32 = 0x5034;
const WEBM_ID_CONTENT_COMP_ALGO:   u32 = 0x4254;
const WEBM_ID_CONTENT_COMP_CFG:    u32 = 0x4255;
const WEBM_ID_CONTENT_ENCRYPTION:  u32 = 0x5035;

const WEBM_ID_TIMECODE:        u32 = 0xE7;
const WEBM_ID_SIMPLE_BLOCK:    u32 = 0xA3;
const WEBM_ID_BLOCK_GROUP:     u32 = 0xA0;
const WEBM_ID_BLOCK:           u32 = 0xA1;
const WEBM_ID_BLOCK_DURATION:  u32 = 0x9B;
const WEBM_ID_REFERENCE_BLOCK: u32 = 0xFB;
const WEBM_ID_DISCARD_PADDING: u32 = 0x75A2;

const WEBM_ID_CUE_POINT:           u32 = 0xBB;
const WEBM_ID_CUE_TIME:            u32 = 0xB3;
const WEBM_ID_CUE_TRACK_POSITIONS: u32 = 0xB7;
const WEBM_ID_CUE_TRACK:           u32 = 0xF7;
const WEBM_ID_CUE_CLUSTER_POS:     u32 = 0xF1;

const WEBM_ID_SEEK:     u32 = 0x4DBB;
const WEBM_ID_SEEK_ID:  u32 = 0x53AB;
const WEBM_ID_SEEK_POS: u32 = 0x53AC;

// SimpleBlock / Block flags masks.
const WEBM_BLOCK_FLAG_KEYFRAME:    u8 = 0x80;
const WEBM_BLOCK_FLAG_INVISIBLE:   u8 = 0x08;
const WEBM_BLOCK_FLAG_LACING_MASK: u8 = 0x06;
const WEBM_BLOCK_FLAG_DISCARDABLE: u8 = 0x01;

// Byte span `[start, end)` inside the source WebM / Matroska buffer.
struct WebmSpan {
    start: i64 = 0,
    end:   i64 = 0,
}

// Outcome status for WebM / EBML parsing and cursor iteration.
enum WebmStatus {
    Ok,
    End,
    NeedMore,
    Invalid,
}

// EBML container DocType.
enum WebmDocType {
    Unknown,
    Webm,
    Matroska,
}

// Supported audio codecs carried by Matroska / WebM tracks.
// `Mp3` corresponds to `A_MPEG/L3` (MPEG Audio Layer III) and `Mp2` to `A_MPEG/L2` (Layer II).
enum WebmAudioCodec {
    Unknown,
    Opus,
    Vorbis,
    Flac,
    Ac3,
    Eac3,
    Aac,
    Mp3,
    Mp2,
    Alac,
    Pcm,
    MsAcm,
}

// Matroska block lacing mode (bits 2..1 of block flags byte).
enum WebmLacing {
    None,
    Xiph,
    Fixed,
    Ebml,
}

// Parsed EBML element header and payload bounds.
struct WebmElement {
    id:              u32  = 0,
    offset:          i64  = 0,
    payload_start:   i64  = 0,
    end:             i64  = 0,
    is_unknown_size: bool = false,
}

// Parsed or synthesized MPEG-4 `AudioSpecificConfig` and AAC profile metadata.
struct WebmAacConfig {
    object_type:         u8       = 0,
    sampling_freq_index: u8       = 0,
    sample_rate:         u32      = 0,
    ext_sample_rate:     u32      = 0,
    channel_config:      u8       = 0,
    channels:            u8       = 0,
    frame_length_flag:   u8       = 0,
    is_sbr:              bool     = false,
    is_ps:               bool     = false,
    is_mpeg2:            bool     = false,
    synthesized:         bool     = false,
    raw_bytes:           u8[..64] = [],
    valid:               bool     = false,
}

// Parsed Microsoft `WAVEFORMATEX` / `WAVEFORMATEXTENSIBLE` fields from `A_MS/ACM` `CodecPrivate`.
struct WebmWaveFormat {
    format_tag:            u16      = 0,
    raw_format_tag:        u16      = 0,
    channels:              u16      = 0,
    sample_rate:           u32      = 0,
    avg_bytes_per_sec:     u32      = 0,
    block_align:           u16      = 0,
    bits_per_sample:       u16      = 0,
    valid_bits_per_sample: u16      = 0,
    channel_mask:          u32      = 0,
    extra_data:            WebmSpan = WebmSpan { .. },
    valid:                 bool     = false,
}

// Parsed audio `TrackEntry` metadata and zero-copy `CodecPrivate` spans.
struct WebmAudioTrack {
    track_number:        u64            = 0,
    track_uid:           u64            = 0,
    codec:               WebmAudioCodec = WebmAudioCodec.Unknown,
    codec_id:            WebmSpan       = WebmSpan { .. },
    codec_private:       WebmSpan       = WebmSpan { .. },
    flac_streaminfo:     WebmSpan       = WebmSpan { .. },
    alac_config:         WebmSpan       = WebmSpan { .. },
    codec_delay_ns:      u64            = 0,
    seek_pre_roll_ns:    u64            = 0,
    default_duration_ns: u64            = 0,
    sample_rate:         u32            = 0,
    sampling_frequency:  f64            = 0.0,
    out_sampling_freq:   f64            = 0.0,
    channels:            u8             = 0,
    bit_depth:           u8             = 0,
    is_big_endian:       bool           = false,
    is_float:            bool           = false,
    aac:                 WebmAacConfig  = WebmAacConfig { .. },
    ms_acm:              WebmWaveFormat = WebmWaveFormat { .. },
    header_strip_len:    u8             = 0,
    header_strip_bytes:  u8[16]         = [0; 16],
    found:               bool           = false,
}

// Top-level container metadata produced by `webm_parse`.
struct WebmContainerInfo {
    doc_type:             WebmDocType    = WebmDocType.Unknown,
    doc_type_version:     u32            = 0,
    doc_type_read_ver:    u32            = 0,
    segment_data_start:   i64            = 0,
    segment_end:          i64            = -1,
    segment_unknown_size: bool           = false,
    timecode_scale_ns:    u64            = WEBM_DEFAULT_TC_NS,
    duration_ticks:       f64            = 0.0,
    duration_ns:          u64            = 0,
    audio:                WebmAudioTrack = WebmAudioTrack { .. },
    first_cluster_offset: i64            = -1,
    cues_seek_offset:     i64            = -1,
    cues_span:            WebmSpan       = WebmSpan { .. },
    has_ebml:             bool           = false,
    has_segment:          bool           = false,
    has_info:             bool           = false,
    has_tracks:           bool           = false,
    has_cues:             bool           = false,
}

// Single demuxed audio frame span and timing metadata from `Cluster` / `Block`.
struct WebmSample {
    data:               WebmSpan   = WebmSpan { .. },
    time_ns:            u64        = 0,
    block_time_ns:      u64        = 0,
    duration_ns:        u64        = 0,
    discard_padding_ns: i64        = 0,
    track_number:       u64        = 0,
    frame_index:        u32        = 0,
    frame_count:        u32        = 1,
    lacing:             WebmLacing = WebmLacing.None,
    keyframe:           bool       = false,
    discardable:        bool       = false,
    invisible:          bool       = false,
}

// Zero-allocation cursor yielding `WebmSample` frames across `Cluster` elements.
struct WebmClusterCursor {
    done:                 bool       = false,
    track_number:         u64        = 0,
    timecode_scale_ns:    u64        = WEBM_DEFAULT_TC_NS,
    default_duration_ns:  u64        = 0,
    duration_ns:          u64        = 0,
    segment_data_start:   i64        = 0,
    segment_end:          i64        = -1,
    segment_unknown_size: bool       = false,
    scan_pos:             i64        = 0,
    in_cluster:           bool       = false,
    cluster_end:          i64        = -1,
    cluster_unknown_size: bool       = false,
    cluster_timecode:     u64        = 0,
    in_block:             bool       = false,
    lacing:               WebmLacing = WebmLacing.None,
    lacing_pos:           i64        = 0,
    lacing_hdr_end:       i64        = 0,
    frame_data_pos:       i64        = 0,
    block_end:            i64        = 0,
    prev_ebml_size:       i64        = 0,
    fixed_frame_size:     i64        = 0,
    frame_idx:            u32        = 0,
    frame_count:          u32        = 0,
    block_time_ns:        u64        = 0,
    block_dur_ns:         u64        = 0,
    block_frame_dur_ns:   u64        = 0,
    block_discard_ns:     i64        = 0,
    block_track:          u64        = 0,
    block_keyframe:       bool       = false,
    block_discardable:    bool       = false,
    block_invisible:      bool       = false,
}

// Returns true when `st` is `WebmStatus.Ok`.
inline fn ok(st: WebmStatus) -> bool {
    return st == WebmStatus.Ok;
}

// Clamps `sp` to `src` bounds and returns the zero-copy byte slice.
checkfree inline fn slice(sp: WebmSpan, src: const u8[:]) -> const u8[:] {
    let n = src.len;
    let lo = clamp(sp.start, 0, n);
    let hi = clamp(sp.end, lo, n);
    guard lo >= 0 && lo <= hi && hi <= n else {
        return src[0..0];
    }
    return src[lo..hi];
}

// Returns the byte length of `sp`.
inline fn len(sp: WebmSpan) -> i64 {
    if sp.end <= sp.start {
        return 0;
    }
    return sp.end - sp.start;
}

// Returns a zero-copy slice of `sample`'s encoded audio frame inside `src`.
inline fn slice(sample: WebmSample, src: const u8[:]) -> const u8[:] {
    return sample.data.slice(src);
}

// Converts `sample.time_ns` into microseconds.
inline fn time_us(sample: WebmSample) -> u64 {
    return sample.time_ns / WEBM_USEC_PER_NSEC;
}

// Returns a zero-copy slice of `track.codec_private` inside `src`.
inline fn codec_private_bytes(track: const WebmAudioTrack&, src: const u8[:]) -> const u8[:] {
    return track.codec_private.slice(src);
}

// Returns a zero-copy slice of the 34-byte FLAC `STREAMINFO` inside `src` (empty if not FLAC).
inline fn flac_streaminfo_bytes(track: const WebmAudioTrack&, src: const u8[:]) -> const u8[:] {
    return track.flac_streaminfo.slice(src);
}

// Returns a zero-copy slice of the 24-byte ALAC magic cookie inside `src` (empty if not ALAC).
inline fn alac_cookie_bytes(track: const WebmAudioTrack&, src: const u8[:]) -> const u8[:] {
    return track.alac_config.slice(src);
}

// Returns the MPEG-4 `AudioSpecificConfig` bytes for an `A_AAC*` track (either from
// `CodecPrivate` or synthesized 2/5-byte fallback when `CodecPrivate` was absent).
inline fn aac_asc_bytes(track: const WebmAudioTrack&) -> const u8[:] {
    return track.aac.raw_bytes[..];
}

// Returns a zero-copy slice of the `WAVEFORMATEX` `CodecPrivate` bytes for an `A_MS/ACM` track.
inline fn waveformat_bytes(track: const WebmAudioTrack&, src: const u8[:]) -> const u8[:] {
    if track.codec != WebmAudioCodec.MsAcm {
        return src[0..0];
    }
    return track.codec_private.slice(src);
}

// Returns a zero-copy slice of the `cbSize` codec-specific extra bytes inside `A_MS/ACM` `CodecPrivate`.
inline fn ms_acm_extra_bytes(track: const WebmAudioTrack&, src: const u8[:]) -> const u8[:] {
    return track.ms_acm.extra_data.slice(src);
}

// Returns true when `track` uses Matroska `ContentCompAlgo == 3` header stripping.
inline fn has_header_stripping(track: const WebmAudioTrack&) -> bool {
    return track.header_strip_len > 0;
}

// Reconstructs a demuxed Matroska frame into `out_buf` when `track.header_strip_len > 0`
// by prepending `track.header_strip_bytes[..track.header_strip_len]` before `frame`.
// When `track.header_strip_len == 0`, returns `frame` zero-copy without touching `out_buf`.
//
// Example:
//   var scratch: u8[8192] = [0; 8192];
//   let pkt, ok = kometa::webm_track_reconstruct_frame(info.audio, sample.slice(buf), scratch[..]);
checkfree fn webm_track_reconstruct_frame(
    track:   const WebmAudioTrack&,
    frame:   const u8[:],
    out_buf: u8[:],
) -> const u8[:], bool {
    if track.header_strip_len == 0 {
        return frame, true;
    }
    let strip_len: i64 = track.header_strip_len;
    guard strip_len > 0 && strip_len <= WEBM_MAX_HEADER_STRIP && strip_len <= out_buf.len else {
        return frame[0..0], false;
    }
    guard frame.len >= 0 && frame.len <= out_buf.len - strip_len else {
        return frame[0..0], false;
    }
    for i in 0..strip_len {
        out_buf[i] = track.header_strip_bytes[i];
    }
    let total = strip_len + frame.len;
    guard total >= strip_len && total <= out_buf.len else {
        return frame[0..0], false;
    }
    if frame.len > 0 {
        out_buf[strip_len..total].copy_from(frame);
    }
    return out_buf[0..total], true;
}

// Returns total duration in milliseconds from `info.duration_ns`.
inline fn duration_ms(info: const WebmContainerInfo&) -> u64 {
    return info.duration_ns / 1_000_000;
}

// ---- EBML primitives -------------------------------------------------------

checkfree fn webm_vint_width(b0: u8) -> i64 {
    if b0 == 0 {
        return 0;
    }
    var mask: u8 = 0x80;
    for w in 1..9 {
        if (b0 & mask) != 0 {
            return w;
        }
        mask >>= 1;
    }
    return 0;
}

checkfree inline fn webm_be_u32_slice(sub: const u8[:]) -> u32 {
    var v: u32 = 0;
    for b in sub {
        v = (v << 8) | b;
    }
    return v;
}

checkfree inline fn webm_be_slice_u64(sub: const u8[:]) -> u64 {
    let n = sub.len;
    guard n <= 8 else {
        return 0;
    }
    if n <= 4 {
        return webm_be_u32_slice(sub);
    }
    let hi: u64 = webm_be_u32_slice(sub[..(n - 4)]);
    let lo: u64 = webm_be_u32_slice(sub[(n - 4)..]);
    return (hi << 32) | lo;
}

checkfree fn webm_read_vint_id(
    buf:       const u8[:],
    pos:       i64,
    end:       i64,
    max_width: i64,
    trunc_st:  WebmStatus,
) -> u32, i64, WebmStatus {
    guard pos >= 0 && end >= pos && end <= buf.len else {
        return 0, pos, WebmStatus.Invalid;
    }
    if pos == end {
        return 0, pos, WebmStatus.End;
    }
    let w = webm_vint_width(buf[pos]);
    guard w >= 1 && w <= max_width && w <= WEBM_MAX_ID_BYTES else {
        return 0, pos, WebmStatus.Invalid;
    }
    let end_p = pos + w;
    guard end - pos >= w && end_p >= pos && end_p <= buf.len else {
        return 0, pos, trunc_st;
    }
    let val = webm_be_slice_u64(buf[pos..end_p]) as! u32;
    let marker:    u32 = (1 as u32) << ((7 * w) as u32);
    let data_mask: u32 = marker - 1;
    let data_bits = val & data_mask;
    guard data_bits != 0 && data_bits != data_mask else {
        return 0, pos, WebmStatus.Invalid;
    }
    return val, pos + w, WebmStatus.Ok;
}

checkfree fn webm_read_vint_size(
    buf:       const u8[:],
    pos:       i64,
    end:       i64,
    max_width: i64,
    trunc_st:  WebmStatus,
) -> u64, bool, i64, WebmStatus {
    guard pos >= 0 && end >= pos && end <= buf.len else {
        return 0, false, pos, WebmStatus.Invalid;
    }
    guard pos < end else {
        return 0, false, pos, trunc_st;
    }
    let w = webm_vint_width(buf[pos]);
    guard w >= 1 && w <= max_width && w <= WEBM_MAX_SIZE_BYTES else {
        return 0, false, pos, WebmStatus.Invalid;
    }
    let end_p = pos + w;
    guard end - pos >= w && end_p >= pos && end_p <= buf.len else {
        return 0, false, pos, trunc_st;
    }
    let raw = webm_be_slice_u64(buf[pos..end_p]);
    let mask: u64 = ((1 as u64) << ((7 * w) as u32)) - 1;
    let val = raw & mask;
    let is_unknown = val == mask;
    return val, is_unknown, pos + w, WebmStatus.Ok;
}

checkfree fn webm_read_vint_signed(buf: const u8[:], pos: i64, end: i64) -> i64, i64, bool {
    guard pos >= 0 && pos < end && end <= buf.len else {
        return 0, pos, false;
    }
    let w = webm_vint_width(buf[pos]);
    let end_p = pos + w;
    guard w >= 1 && w <= WEBM_MAX_SIZE_BYTES && end - pos >= w && end_p >= pos && end_p <= buf.len else {
        return 0, pos, false;
    }
    let raw = webm_be_slice_u64(buf[pos..end_p]);
    let mask: u64 = ((1 as u64) << ((7 * w) as u32)) - 1;
    let val = raw & mask;
    guard val != mask else {
        return 0, pos, false;
    }
    let bias:  u64 = ((1 as u64) << ((7 * w - 1) as u32)) - 1;
    let delta: i64 = (val as! i64) - (bias as! i64);
    return delta, pos + w, true;
}

checkfree fn webm_read_uint(buf: const u8[:], start: i64, end: i64) -> u64, bool {
    guard start >= 0 && end >= start && end <= buf.len else {
        return 0, false;
    }
    let n = end - start;
    guard n <= 8 else {
        return 0, false;
    }
    return webm_be_slice_u64(buf[start..end]), true;
}

checkfree fn webm_read_sint(buf: const u8[:], start: i64, end: i64) -> i64, bool {
    guard start >= 0 && end >= start && end <= buf.len else {
        return 0, false;
    }
    let n = end - start;
    guard n <= 8 else {
        return 0, false;
    }
    if n == 0 {
        return 0, true;
    }
    let raw = webm_be_slice_u64(buf[start..end]);
    if n == 8 {
        return raw as! i64, true;
    }
    let bits = n * 8;
    let sign_bit: u64 = (1 as u64) << ((bits - 1) as u32);
    let signed_val = if (raw & sign_bit) != 0 {
        raw | (WEBM_MAX_U64 << (bits as u32))
    } else {
        raw
    };
    return signed_val as! i64, true;
}

checkfree fn webm_read_be_u16_signed(buf: const u8[:], off: i64) -> i16 {
    guard off >= 0 && off <= buf.len - 2 else {
        return 0;
    }
    let b0: u16 = buf[off];
    let b1: u16 = buf[off + 1];
    return ((b0 << 8) | b1) as! i16;
}

checkfree inline fn webm_read_be_u32(buf: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= buf.len - 4 else {
        return 0;
    }
    let b0: u32 = buf[off];
    let b1: u32 = buf[off + 1];
    let b2: u32 = buf[off + 2];
    let b3: u32 = buf[off + 3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

checkfree inline fn webm_read_le_u16(buf: const u8[:], off: i64) -> u16 {
    guard off >= 0 && off <= buf.len - 2 else {
        return 0;
    }
    let b0: u16 = buf[off];
    let b1: u16 = buf[off + 1];
    return b0 | (b1 << 8);
}

checkfree inline fn webm_read_le_u32(buf: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= buf.len - 4 else {
        return 0;
    }
    let b0: u32 = buf[off];
    let b1: u32 = buf[off + 1];
    let b2: u32 = buf[off + 2];
    let b3: u32 = buf[off + 3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

checkfree inline fn webm_match_fourcc(buf: const u8[:], off: i64, c0: u8, c1: u8, c2: u8, c3: u8) -> bool {
    guard off >= 0 && off <= buf.len - 4 else {
        return false;
    }
    return buf[off] == c0 && buf[off + 1] == c1 && buf[off + 2] == c2 && buf[off + 3] == c3;
}

checkfree inline fn webm_match_subformat_tail(buf: const u8[:], off: i64) -> bool {
    guard off >= 0 && off <= buf.len - 14 else {
        return false;
    }
    let win = buf[off..off + 14];
    for i in 14 {
        if win[i] != WEBM_WAV_SUBFORMAT_TAIL[i] {
            return false;
        }
    }
    return true;
}

inline fn webm_scale_pow2_f64(x: f64, exp: i32) -> f64 {
    var val = x;
    if exp > 0 {
        var e = exp;
        while e >= 64 {
            val *= WEBM_POW2_P64;
            e -= 64;
        }
        if (e & 32) != 0 { val *= WEBM_POW2_P32; }
        if (e & 16) != 0 { val *= WEBM_POW2_P16; }
        if (e & 8) != 0 { val *= WEBM_POW2_P8; }
        if (e & 4) != 0 { val *= WEBM_POW2_P4; }
        if (e & 2) != 0 { val *= WEBM_POW2_P2; }
        if (e & 1) != 0 { val *= WEBM_POW2_P1; }
    } else if exp < 0 {
        var e = -exp;
        while e >= 64 {
            val *= WEBM_POW2_N64;
            e -= 64;
        }
        if (e & 32) != 0 { val *= WEBM_POW2_N32; }
        if (e & 16) != 0 { val *= WEBM_POW2_N16; }
        if (e & 8) != 0 { val *= WEBM_POW2_N8; }
        if (e & 4) != 0 { val *= WEBM_POW2_N4; }
        if (e & 2) != 0 { val *= WEBM_POW2_N2; }
        if (e & 1) != 0 { val *= WEBM_POW2_N1; }
    }
    return val;
}

fn webm_read_float(buf: const u8[:], start: i64, end: i64) -> f64, bool {
    guard start >= 0 && end >= start && end <= buf.len else {
        return 0.0, false;
    }
    let n = end - start;
    if n == 0 {
        return 0.0, true;
    }
    if n == 4 {
        let raw, ok = webm_read_uint(buf, start, end);
        guard ok else { return 0.0, false; }
        let u32_bits = raw as! u32;
        let sign = (u32_bits >> 31) & 1;
        let exp_raw: i32 = ((u32_bits >> 23) & 0xFF) as! i32;
        let frac = u32_bits & 0x7F_FFFF;
        guard exp_raw != 0xFF else { return 0.0, false; }
        var mag: f64 = 0.0;
        if exp_raw == 0 {
            if frac == 0 {
                return 0.0, true;
            }
            mag = webm_scale_pow2_f64(frac, -149);
        } else {
            let mant: u32 = (1 << 23) | frac;
            mag = webm_scale_pow2_f64(mant, exp_raw - 150);
        }
        return if sign != 0 { -mag } else { mag }, true;
    }
    if n == 8 {
        let raw, ok = webm_read_uint(buf, start, end);
        guard ok else { return 0.0, false; }
        let sign = (raw >> 63) & 1;
        let exp_raw: i32 = ((raw >> 52) & 0x7FF) as! i32;
        let frac = raw & 0x000F_FFFF_FFFF_FFFF;
        guard exp_raw != 0x7FF else { return 0.0, false; }
        var mag: f64 = 0.0;
        if exp_raw == 0 {
            if frac == 0 {
                return 0.0, true;
            }
            mag = webm_scale_pow2_f64(frac, -1074);
        } else {
            let mant: u64 = ((1 as u64) << 52) | frac;
            mag = webm_scale_pow2_f64(mant, exp_raw - 1075);
        }
        return if sign != 0 { -mag } else { mag }, true;
    }
    return 0.0, false;
}

checkfree fn webm_trim_nul(s: const u8[:]) -> const u8[:] {
    var end = s.len;
    while end > 0 && s[end - 1] == 0 {
        end -= 1;
    }
    return s[0..end];
}

checkfree fn webm_eq_ascii(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else {
        return false;
    }
    for i in 0..a.len {
        if a[i] != b[i] {
            return false;
        }
    }
    return true;
}

checkfree fn webm_starts_with(a: const u8[:], prefix: const u8[:]) -> bool {
    guard a.len >= prefix.len else {
        return false;
    }
    return webm_eq_ascii(a[0..prefix.len], prefix);
}

// Parses a single EBML element header at `pos`, bounded by `container_end`.
// When `allow_eof_trunc` is true (top-level / streaming), truncated headers or payloads
// return `NeedMore`; inside bounded elements, truncation returns `Invalid`.
//
// Example:
//   let elem, st = webm_next_element(buf, 0, buf.len, true, 4, 8);
fn webm_next_element(
    buf:             const u8[:],
    pos:             i64,
    container_end:   i64,
    allow_eof_trunc: bool,
    max_id_len:      i64,
    max_size_len:    i64,
) -> WebmElement, WebmStatus {
    let trunc_st = if allow_eof_trunc { WebmStatus.NeedMore } else { WebmStatus.Invalid };
    guard pos >= 0 && container_end >= pos && container_end <= buf.len else {
        return WebmElement { .. }, WebmStatus.Invalid;
    }
    if pos == container_end {
        return WebmElement { .. }, WebmStatus.End;
    }
    let id, sz_pos, st_id = webm_read_vint_id(buf, pos, container_end, max_id_len, trunc_st);
    if !st_id.ok() {
        return WebmElement { .. }, st_id;
    }
    let sz_u64, is_unk, p_start, st_sz = webm_read_vint_size(buf, sz_pos, container_end, max_size_len, trunc_st);
    if !st_sz.ok() {
        return WebmElement { .. }, st_sz;
    }
    if is_unk {
        guard allow_eof_trunc else {
            return WebmElement { .. }, WebmStatus.Invalid;
        }
        return WebmElement {
            id:              id,
            offset:          pos,
            payload_start:   p_start,
            end:             container_end,
            is_unknown_size: true,
        }, WebmStatus.Ok;
    }
    guard sz_u64 <= WEBM_MAX_I64_U64 else {
        return WebmElement { .. }, WebmStatus.Invalid;
    }
    let sz: i64 = sz_u64 as! i64;
    let avail = container_end - p_start;
    guard sz <= avail else {
        return WebmElement { .. }, trunc_st;
    }
    return WebmElement {
        id:              id,
        offset:          pos,
        payload_start:   p_start,
        end:             p_start + sz,
        is_unknown_size: false,
    }, WebmStatus.Ok;
}

// Peeks an EBML header even if its declared payload extends beyond `container_end`.
fn webm_peek_element_header(
    buf:           const u8[:],
    pos:           i64,
    container_end: i64,
    max_id_len:    i64,
    max_size_len:  i64,
) -> WebmElement, i64, WebmStatus {
    guard pos >= 0 && container_end >= pos && container_end <= buf.len else {
        return WebmElement { .. }, pos, WebmStatus.Invalid;
    }
    if pos == container_end {
        return WebmElement { .. }, pos, WebmStatus.End;
    }
    let id, sz_pos, st_id = webm_read_vint_id(buf, pos, container_end, max_id_len, WebmStatus.NeedMore);
    if !st_id.ok() {
        return WebmElement { .. }, pos, st_id;
    }
    let sz_u64, is_unk, p_start, st_sz = webm_read_vint_size(buf, sz_pos, container_end, max_size_len, WebmStatus.NeedMore);
    if !st_sz.ok() {
        return WebmElement { .. }, pos, st_sz;
    }
    if is_unk {
        return WebmElement {
            id:              id,
            offset:          pos,
            payload_start:   p_start,
            end:             container_end,
            is_unknown_size: true,
        }, -1, WebmStatus.Ok;
    }
    guard sz_u64 <= WEBM_MAX_I64_U64 else {
        return WebmElement { .. }, pos, WebmStatus.Invalid;
    }
    let sz: i64 = sz_u64 as! i64;
    guard p_start <= (WEBM_MAX_I64_U64 as! i64) - sz else {
        return WebmElement { .. }, pos, WebmStatus.Invalid;
    }
    let decl_end = p_start + sz;
    return WebmElement {
        id:              id,
        offset:          pos,
        payload_start:   p_start,
        end:             min(decl_end, container_end),
        is_unknown_size: false,
    }, decl_end, WebmStatus.Ok;
}

// ---- Header & Metadata Parsers ---------------------------------------------

// Splits a Vorbis `CodecPrivate` Xiph-laced 3-packet blob (`ident`, `comment`, `setup`).
// `idx` must be `0`, `1`, or `2`.
//
// Example:
//   let p0, ok0 = kometa::vorbis_header_packet(priv_bytes, 0);
//   let p1, ok1 = kometa::vorbis_header_packet(priv_bytes, 1);
//   let p2, ok2 = kometa::vorbis_header_packet(priv_bytes, 2);
checkfree fn vorbis_header_packet(codec_private: const u8[:], idx: i64) -> const u8[:], bool {
    guard idx >= 0 && idx <= 2 && codec_private.len >= 3 else {
        return codec_private[0..0], false;
    }
    guard codec_private[0] == 2 else {
        return codec_private[0..0], false;
    }

    var pos:  i64 = 1;
    var len0: i64 = 0;
    loop {
        guard pos < codec_private.len else {
            return codec_private[0..0], false;
        }
        let b: i64 = codec_private[pos];
        pos += 1;
        guard len0 <= codec_private.len - pos - b else {
            return codec_private[0..0], false;
        }
        len0 += b;
        if b < 255 {
            break;
        }
    }

    var len1: i64 = 0;
    loop {
        guard pos < codec_private.len else {
            return codec_private[0..0], false;
        }
        let b: i64 = codec_private[pos];
        pos += 1;
        guard len1 <= codec_private.len - pos - b else {
            return codec_private[0..0], false;
        }
        len1 += b;
        if b < 255 {
            break;
        }
    }

    let rem = codec_private.len - pos;
    guard len0 >= 0 && len1 >= 0 && pos >= 0 && len0 <= rem && len1 <= rem - len0 else {
        return codec_private[0..0], false;
    }
    let off0 = pos;
    let off1 = pos + len0;
    let off2 = off1 + len1;
    guard off0 >= 0 && off0 <= off1 && off1 <= off2 && off2 < codec_private.len else {
        return codec_private[0..0], false;
    }

    if idx == 0 {
        return codec_private[off0..off1], true;
    }
    if idx == 1 {
        return codec_private[off1..off2], true;
    }
    return codec_private[off2..codec_private.len], true;
}

// Extracts and validates the 34-byte FLAC `STREAMINFO` span inside `CodecPrivate`.
fn webm_extract_flac_streaminfo(
    src:     const u8[:],
    priv_sp: WebmSpan,
    sr_out:  u32&,
    ch_out:  u8&,
    bps_out: u8&,
) -> WebmSpan, bool {
    let p = priv_sp.slice(src);
    var si_rel: i64 = -1;
    if p.len == 34 && !webm_starts_with(p, "fLaC") {
        si_rel = 0;
    } else if p.len >= 42 && webm_starts_with(p, "fLaC") {
        var pos: i64 = 4;
        var is_last = false;
        var first = true;
        while !is_last {
            guard pos + 4 <= p.len else {
                return WebmSpan { .. }, false;
            }
            let hdr0 = p[pos];
            is_last = (hdr0 & 0x80) != 0;
            let btype: u8  = hdr0 & 0x7F;
            let b1:    i64 = p[pos + 1];
            let b2:    i64 = p[pos + 2];
            let b3:    i64 = p[pos + 3];
            let blen:  i64 = (b1 << 16) | (b2 << 8) | b3;
            pos += 4;
            guard blen >= 0 && blen <= p.len - pos else {
                return WebmSpan { .. }, false;
            }
            if first {
                guard btype == 0 && blen == 34 else {
                    return WebmSpan { .. }, false;
                }
                si_rel = pos;
                first = false;
            } else if btype == 0 || btype == 127 {
                return WebmSpan { .. }, false;
            }
            pos += blen;
        }
    }
    guard si_rel >= 0 && si_rel + 34 <= p.len else {
        return WebmSpan { .. }, false;
    }
    let min_bs_hi: u16 = p[si_rel];
    let min_bs_lo: u16 = p[si_rel + 1];
    let max_bs_hi: u16 = p[si_rel + 2];
    let max_bs_lo: u16 = p[si_rel + 3];
    let min_bs:    u16 = (min_bs_hi << 8) | min_bs_lo;
    let max_bs:    u16 = (max_bs_hi << 8) | max_bs_lo;
    let sr0:       u32 = p[si_rel + 10];
    let sr1:       u32 = p[si_rel + 11];
    let sr2:       u32 = p[si_rel + 12];
    let sr = (sr0 << 12) | (sr1 << 4) | (sr2 >> 4);
    let ch_b = p[si_rel + 12];
    let bps_b = p[si_rel + 13];
    let ch:  u8 = ((ch_b >> 1) & 0x07) + 1;
    let bps: u8 = (((ch_b & 0x01) << 4) | (bps_b >> 4)) + 1;
    guard min_bs >= 16 && max_bs >= min_bs && sr > 0 else {
        return WebmSpan { .. }, false;
    }
    sr_out = sr;
    ch_out = ch;
    bps_out = bps;
    return WebmSpan { start: priv_sp.start + si_rel, end: priv_sp.start + si_rel + 34 }, true;
}

// Reads `n` MSB-first bits (`0..32`) from `raw` starting at `bit_pos`.
checkfree fn webm_asc_read_bits(raw: const u8[:], bit_pos: i64&, n: i64) -> u32, bool {
    guard n >= 0 && n <= 32 && raw.len <= WEBM_MAX_AAC_ASC_BYTES else {
        return 0, false;
    }
    let total_bits = raw.len * 8;
    guard bit_pos >= 0 && n <= total_bits - bit_pos else {
        return 0, false;
    }
    var val: u32 = 0;
    var bp = bit_pos;
    for i in 0..n {
        let byte_idx = bp / 8;
        guard byte_idx >= 0 && byte_idx < raw.len else {
            return 0, false;
        }
        let bit_shift = 7 - (bp & 7);
        let bit: u32 = (raw[byte_idx] >> bit_shift) & 1;
        val = (val << 1) | bit;
        bp += 1;
    }
    bit_pos = bp;
    return val, true;
}

// Writes `n` MSB-first bits (`0..32`) from `val` into zero-initialized `dst` starting at `bit_pos`.
checkfree fn webm_asc_write_bits(dst: u8[:], bit_pos: i64&, val: u32, n: i64) -> bool {
    guard n >= 0 && n <= 32 && dst.len <= WEBM_MAX_AAC_ASC_BYTES else {
        return false;
    }
    let total_bits = dst.len * 8;
    guard bit_pos >= 0 && n <= total_bits - bit_pos else {
        return false;
    }
    var bp = bit_pos;
    for i in 0..n {
        let shift = n - 1 - i;
        let bit: u8 = ((val >> (shift as! u32)) & 1) as! u8;
        let byte_idx = bp / 8;
        guard byte_idx >= 0 && byte_idx < dst.len else {
            return false;
        }
        let bit_shift = 7 - (bp & 7);
        dst[byte_idx] = dst[byte_idx] | (bit << (bit_shift as! u32));
        bp += 1;
    }
    bit_pos = bp;
    return true;
}

fn webm_asc_read_aot(raw: const u8[:], bit_pos: i64&) -> u8, bool {
    let aot, ok = webm_asc_read_bits(raw, bit_pos, 5);
    guard ok else {
        return 0, false;
    }
    if aot == 31 {
        let ext, ext_ok = webm_asc_read_bits(raw, bit_pos, 6);
        guard ext_ok else {
            return 0, false;
        }
        return (32 + ext) as! u8, true;
    }
    guard aot > 0 else {
        return 0, false;
    }
    return aot as! u8, true;
}

fn webm_asc_read_freq(raw: const u8[:], bit_pos: i64&) -> u8, u32, bool {
    let idx_u32, ok = webm_asc_read_bits(raw, bit_pos, 4);
    guard ok else {
        return 0, 0, false;
    }
    let idx: u8 = idx_u32 as! u8;
    if idx == 15 {
        let hz, hz_ok = webm_asc_read_bits(raw, bit_pos, 24);
        guard hz_ok && hz > 0 else {
            return 0, 0, false;
        }
        return idx, hz, true;
    }
    guard idx < 13 else {
        return 0, 0, false;
    }
    let idx_i64: i64 = idx;
    let sr = WEBM_AAC_SAMPLE_RATES[idx_i64 % 13];
    guard sr > 0 else {
        return 0, 0, false;
    }
    return idx, sr, true;
}

checkfree fn webm_find_aac_sr_idx(sr: u32) -> u8 {
    for i in 13 {
        if WEBM_AAC_SAMPLE_RATES[i] == sr {
            return i as! u8;
        }
    }
    return 15;
}

// Parses a raw MPEG-4 `AudioSpecificConfig` (ISO/IEC 14496-3) into `WebmAacConfig`.
// Supports explicit `AOT 5` (SBR) / `AOT 29` (PS) and backward-compatible `0x2B7` / `0x548` extensions.
//
// Example:
//   let asc, ok = kometa::webm_parse_aac_asc([0x12, 0x10]);
//   // ok == true, asc.object_type == 2, asc.sample_rate == 44100, asc.channels == 2
fn webm_parse_aac_asc(raw: const u8[:]) -> WebmAacConfig, bool {
    guard raw.len >= 2 && raw.len <= WEBM_MAX_AAC_ASC_BYTES else {
        return WebmAacConfig { .. }, false;
    }
    var bit_pos: i64 = 0;
    let total_bits = raw.len * 8;
    let aot, ok_aot = webm_asc_read_aot(raw, bit_pos);
    guard ok_aot else {
        return WebmAacConfig { .. }, false;
    }
    let core_sr_idx, core_sr, ok_sr = webm_asc_read_freq(raw, bit_pos);
    guard ok_sr else {
        return WebmAacConfig { .. }, false;
    }
    let ch_cfg_u32, ok_ch = webm_asc_read_bits(raw, bit_pos, 4);
    guard ok_ch && (ch_cfg_u32 < 8 || ch_cfg_u32 == 12) else {
        return WebmAacConfig { .. }, false;
    }
    let ch_cfg:   u8  = ch_cfg_u32 as! u8;
    let ch_i64:   i64 = ch_cfg;
    let channels: u8  = if ch_cfg == 12 { 8 } else { WEBM_ASC_CHANNEL_COUNTS[ch_i64 % 8] };

    var out_sr: u32  = core_sr;
    var ext_sr: u32  = 0;
    var is_sbr: bool = false;
    var is_ps:  bool = false;

    if aot == 5 || aot == 29 {
        is_sbr = true;
        if aot == 29 {
            is_ps = true;
        }
        let _, parsed_ext_sr, ok_ext = webm_asc_read_freq(raw, bit_pos);
        guard ok_ext else {
            return WebmAacConfig { .. }, false;
        }
        ext_sr = parsed_ext_sr;
        out_sr = parsed_ext_sr;
        let _, ok_core = webm_asc_read_aot(raw, bit_pos);
        guard ok_core else {
            return WebmAacConfig { .. }, false;
        }
    }

    var frame_len_flag: u8 = 0;
    if total_bits - bit_pos >= 2 {
        let fl, ok_fl = webm_asc_read_bits(raw, bit_pos, 1);
        let dep, ok_dep = webm_asc_read_bits(raw, bit_pos, 1);
        guard ok_fl && ok_dep else {
            return WebmAacConfig { .. }, false;
        }
        frame_len_flag = fl as! u8;
        if dep != 0 {
            let _, ok_cd = webm_asc_read_bits(raw, bit_pos, 14);
            guard ok_cd else {
                return WebmAacConfig { .. }, false;
            }
        }
        if total_bits - bit_pos >= 1 {
            let _, ok_ef = webm_asc_read_bits(raw, bit_pos, 1);
            guard ok_ef else {
                return WebmAacConfig { .. }, false;
            }
        } else if aot != 5 && aot != 29 {
            return WebmAacConfig { .. }, false;
        }
    } else if aot != 5 && aot != 29 {
        return WebmAacConfig { .. }, false;
    }

    // Backward-compatible explicit SBR / PS sync extensions (`0x2B7` / `0x548`).
    if aot == 2 && ch_cfg > 0 && (total_bits - bit_pos) >= 16 {
        let sync1, ok_s1 = webm_asc_read_bits(raw, bit_pos, 11);
        if ok_s1 && sync1 == 0x2B7 {
            let e_aot, ok_ea = webm_asc_read_aot(raw, bit_pos);
            guard ok_ea else {
                return WebmAacConfig { .. }, false;
            }
            if e_aot == 5 {
                let sbr_f, ok_sf = webm_asc_read_bits(raw, bit_pos, 1);
                guard ok_sf else {
                    return WebmAacConfig { .. }, false;
                }
                if sbr_f != 0 {
                    is_sbr = true;
                    let _, parsed_ext_sr, ok_ext = webm_asc_read_freq(raw, bit_pos);
                    guard ok_ext else {
                        return WebmAacConfig { .. }, false;
                    }
                    ext_sr = parsed_ext_sr;
                    out_sr = parsed_ext_sr;
                    if (total_bits - bit_pos) >= 12 {
                        let sync2, ok_s2 = webm_asc_read_bits(raw, bit_pos, 11);
                        if ok_s2 && sync2 == 0x548 {
                            let ps_f, ok_pf = webm_asc_read_bits(raw, bit_pos, 1);
                            guard ok_pf else {
                                return WebmAacConfig { .. }, false;
                            }
                            if ps_f != 0 {
                                is_ps = true;
                            }
                        }
                    }
                }
            }
        }
    }

    var out = WebmAacConfig {
        object_type:         aot,
        sampling_freq_index: core_sr_idx,
        sample_rate:         out_sr,
        ext_sample_rate:     ext_sr,
        channel_config:      ch_cfg,
        channels:            channels,
        frame_length_flag:   frame_len_flag,
        is_sbr:              is_sbr,
        is_ps:               is_ps,
        is_mpeg2:            false,
        synthesized:         false,
        raw_bytes:           [],
        valid:               true,
    };
    out.raw_bytes.append(raw);
    return out, true;
}

// Synthesizes a valid 2-byte (AAC) or 5-byte (HE-AAC SBR) MPEG-4 `AudioSpecificConfig`
// when a legacy `A_AAC/MPEG4/*` or `A_AAC/MPEG2/*` Matroska track omits `CodecPrivate`.
//
// Example:
//   let asc, ok = kometa::webm_synthesize_aac_asc(2, 24000, 48000, 2, true);
//   assert(ok && asc.raw_bytes.len == 5);
fn webm_synthesize_aac_asc(
    object_type:      u8,
    core_sample_rate: u32,
    ext_sample_rate:  u32,
    channels:         u8,
    is_sbr:           bool,
) -> WebmAacConfig, bool {
    guard object_type >= 1 && object_type <= 30 else {
        return WebmAacConfig { .. }, false;
    }
    guard core_sample_rate > 0 && core_sample_rate <= 0x00FF_FFFF else {
        return WebmAacConfig { .. }, false;
    }
    guard channels >= 1 && channels <= 8 && channels != 7 else {
        return WebmAacConfig { .. }, false;
    }

    let core_aot:    u8 = if object_type == 5 { 2 } else { object_type };
    let core_sr_idx: u8 = webm_find_aac_sr_idx(core_sample_rate);
    let ch_cfg:      u8 = if channels == 8 { 7 } else { channels };

    var eff_ext_sr: u32 = 0;
    var ext_sr_idx: u8  = 15;
    if is_sbr {
        eff_ext_sr = if ext_sample_rate > 0 {
            ext_sample_rate
        } else if core_sample_rate <= 48000 {
            core_sample_rate * 2
        } else {
            core_sample_rate
        };
        guard eff_ext_sr > 0 && eff_ext_sr <= 0x00FF_FFFF else {
            return WebmAacConfig { .. }, false;
        }
        ext_sr_idx = webm_find_aac_sr_idx(eff_ext_sr);
    }

    var buf:     u8[64] = [0; 64];
    var bit_pos: i64    = 0;
    guard webm_asc_write_bits(buf[..], bit_pos, core_aot, 5) else {
        return WebmAacConfig { .. }, false;
    }
    guard webm_asc_write_bits(buf[..], bit_pos, core_sr_idx, 4) else {
        return WebmAacConfig { .. }, false;
    }
    if core_sr_idx == 15 {
        guard webm_asc_write_bits(buf[..], bit_pos, core_sample_rate, 24) else {
            return WebmAacConfig { .. }, false;
        }
    }
    guard webm_asc_write_bits(buf[..], bit_pos, ch_cfg, 4) else {
        return WebmAacConfig { .. }, false;
    }
    // GASpecificConfig: frameLengthFlag = 0, dependsOnCoreCoder = 0, extensionFlag = 0.
    guard webm_asc_write_bits(buf[..], bit_pos, 0, 3) else {
        return WebmAacConfig { .. }, false;
    }

    if is_sbr {
        guard webm_asc_write_bits(buf[..], bit_pos, 0x2B7, 11) else {
            return WebmAacConfig { .. }, false;
        }
        guard webm_asc_write_bits(buf[..], bit_pos, 5, 5) else {
            return WebmAacConfig { .. }, false;
        }
        guard webm_asc_write_bits(buf[..], bit_pos, 1, 1) else {
            return WebmAacConfig { .. }, false;
        }
        guard webm_asc_write_bits(buf[..], bit_pos, ext_sr_idx, 4) else {
            return WebmAacConfig { .. }, false;
        }
        if ext_sr_idx == 15 {
            guard webm_asc_write_bits(buf[..], bit_pos, eff_ext_sr, 24) else {
                return WebmAacConfig { .. }, false;
            }
        }
    }

    let byte_len = (bit_pos + 7) / 8;
    guard byte_len >= 2 && byte_len <= WEBM_MAX_AAC_ASC_BYTES else {
        return WebmAacConfig { .. }, false;
    }

    var out = WebmAacConfig {
        object_type:         core_aot,
        sampling_freq_index: core_sr_idx,
        sample_rate:         if is_sbr { eff_ext_sr } else { core_sample_rate },
        ext_sample_rate:     eff_ext_sr,
        channel_config:      ch_cfg,
        channels:            channels,
        frame_length_flag:   0,
        is_sbr:              is_sbr,
        is_ps:               false,
        is_mpeg2:            false,
        synthesized:         true,
        raw_bytes:           [],
        valid:               true,
    };
    out.raw_bytes.append(buf[0..byte_len]);
    return out, true;
}

// Extracts and validates the 24-byte ALAC magic cookie (`ALACSpecificConfig`) from `CodecPrivate`,
// unwrapping optional QuickTime `wave` / `frma` / `alac` atom headers or 4-byte FullBox version+flags.
fn webm_extract_alac_cookie(
    src:     const u8[:],
    priv_sp: WebmSpan,
    sr_out:  u32&,
    ch_out:  u8&,
    bps_out: u8&,
) -> WebmSpan, bool {
    let p = priv_sp.slice(src);
    guard p.len >= WEBM_ALAC_COOKIE_LEN else {
        return WebmSpan { .. }, false;
    }

    var rel:     i64 = 0;
    var end_rel: i64 = p.len;

    if end_rel - rel >= 12 && webm_match_fourcc(p, rel + 4, 'w', 'a', 'v', 'e') {
        let wave_sz: i64 = webm_read_be_u32(p, rel);
        guard wave_sz >= 12 && wave_sz <= end_rel - rel else {
            return WebmSpan { .. }, false;
        }
        var wp = rel + 8;
        let w_end = rel + wave_sz;
        var found = false;
        while wp + 8 <= w_end {
            let bsz: i64 = webm_read_be_u32(p, wp);
            guard bsz >= 8 && bsz <= w_end - wp else {
                return WebmSpan { .. }, false;
            }
            if webm_match_fourcc(p, wp + 4, 'a', 'l', 'a', 'c') {
                rel = wp;
                end_rel = wp + bsz;
                found = true;
                break;
            }
            wp += bsz;
        }
        guard found else {
            return WebmSpan { .. }, false;
        }
    }

    if end_rel - rel >= 12 && webm_match_fourcc(p, rel + 4, 'f', 'r', 'm', 'a') {
        let frma_sz = webm_read_be_u32(p, rel);
        guard frma_sz == 12 && webm_match_fourcc(p, rel + 8, 'a', 'l', 'a', 'c') else {
            return WebmSpan { .. }, false;
        }
        rel += 12;
    }

    if end_rel - rel >= 12 && webm_match_fourcc(p, rel + 4, 'a', 'l', 'a', 'c') {
        let box_sz: i64 = webm_read_be_u32(p, rel);
        guard box_sz >= 32 && box_sz <= end_rel - rel else {
            return WebmSpan { .. }, false;
        }
        let ver_flags = webm_read_be_u32(p, rel + 8);
        if box_sz >= 36 && ver_flags == 0 {
            rel += 12;
        } else if box_sz == 32 && ver_flags != 0 {
            rel += 8;
        } else {
            return WebmSpan { .. }, false;
        }
    } else if end_rel - rel >= 28 {
        if webm_read_be_u32(p, rel) == 0 {
            rel += 4;
        } else if end_rel - rel == 28 {
            return WebmSpan { .. }, false;
        }
    }

    guard rel >= 0 && end_rel <= p.len && end_rel - rel >= WEBM_ALAC_COOKIE_LEN && rel <= p.len - WEBM_ALAC_COOKIE_LEN else {
        return WebmSpan { .. }, false;
    }

    let cookie = p[rel..rel + WEBM_ALAC_COOKIE_LEN];
    let frame_len = webm_read_be_u32(cookie, 0);
    let compat_ver = cookie[4];
    let bit_depth = cookie[5];
    let num_ch = cookie[9];
    let sample_rate = webm_read_be_u32(cookie, 20);

    guard frame_len > 0 && compat_ver == 0 else {
        return WebmSpan { .. }, false;
    }
    guard bit_depth == 16 || bit_depth == 20 || bit_depth == 24 || bit_depth == 32 else {
        return WebmSpan { .. }, false;
    }
    guard num_ch >= 1 && num_ch <= WEBM_ALAC_MAX_CHANNELS else {
        return WebmSpan { .. }, false;
    }
    guard sample_rate >= 1 && sample_rate <= WEBM_ALAC_MAX_SAMPLE_RATE else {
        return WebmSpan { .. }, false;
    }

    sr_out = sample_rate;
    ch_out = num_ch;
    bps_out = bit_depth;
    return WebmSpan { start: priv_sp.start + rel, end: priv_sp.start + rel + WEBM_ALAC_COOKIE_LEN }, true;
}

// Parses Microsoft `WAVEFORMATEX` / `WAVEFORMATEXTENSIBLE` fields from `A_MS/ACM` `CodecPrivate`.
fn webm_parse_ms_acm(src: const u8[:], priv_sp: WebmSpan) -> WebmWaveFormat, bool {
    let p = priv_sp.slice(src);
    guard p.len >= 16 && p.len != 17 else {
        return WebmWaveFormat { .. }, false;
    }
    let raw_tag = webm_read_le_u16(p, 0);
    let ch = webm_read_le_u16(p, 2);
    let sr = webm_read_le_u32(p, 4);
    let avg_bps = webm_read_le_u32(p, 8);
    let blk_align = webm_read_le_u16(p, 12);
    let bps = webm_read_le_u16(p, 14);
    guard ch > 0 && sr > 0 else {
        return WebmWaveFormat { .. }, false;
    }

    var cb_size: i64 = 0;
    if p.len >= 18 {
        cb_size = webm_read_le_u16(p, 16);
        guard cb_size <= p.len - 18 else {
            return WebmWaveFormat { .. }, false;
        }
    }

    var eff_tag = raw_tag;
    var valid_bps = bps;
    var ch_mask:   u32 = 0;
    var extra_off: i64 = 18;
    var extra_len: i64 = cb_size;

    if raw_tag == WEBM_WFMT_EXTENSIBLE {
        guard p.len >= 40 && cb_size >= 22 else {
            return WebmWaveFormat { .. }, false;
        }
        valid_bps = webm_read_le_u16(p, 18);
        ch_mask = webm_read_le_u32(p, 20);
        guard webm_match_subformat_tail(p, 26) else {
            return WebmWaveFormat { .. }, false;
        }
        eff_tag = webm_read_le_u16(p, 24);
        extra_off = 40;
        extra_len = cb_size - 22;
    }

    var extra_sp = WebmSpan { .. };
    if extra_len > 0 && p.len >= extra_off + extra_len {
        extra_sp = WebmSpan { start: priv_sp.start + extra_off, end: priv_sp.start + extra_off + extra_len };
    }

    return WebmWaveFormat {
        format_tag:            eff_tag,
        raw_format_tag:        raw_tag,
        channels:              ch,
        sample_rate:           sr,
        avg_bytes_per_sec:     avg_bps,
        block_align:           blk_align,
        bits_per_sample:       bps,
        valid_bits_per_sample: valid_bps,
        channel_mask:          ch_mask,
        extra_data:            extra_sp,
        valid:                 true,
    }, true;
}

fn webm_parse_ebml_header(src: const u8[:], elem: WebmElement, info: WebmContainerInfo&, max_id: i64&, max_sz: i64&) -> bool {
    var p = elem.payload_start;
    var saw_doc_type = false;
    var doc_type = WebmDocType.Matroska;
    var ver:      u32 = 1;
    var read_ver: u32 = 1;
    var mid:      i64 = 4;
    var msz:      i64 = 8;

    while p < elem.end {
        let child, st = webm_next_element(src, p, elem.end, false, 4, 8);
        guard st.ok() else {
            return false;
        }
        if child.id == WEBM_ID_EBML_READ_VERSION {
            let rv, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && rv <= 1 else { return false; }
        } else if child.id == WEBM_ID_EBML_MAX_ID_LEN {
            let v, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && v >= 1 && v <= 4 else { return false; }
            mid = v as! i64;
        } else if child.id == WEBM_ID_EBML_MAX_SIZE_LEN {
            let v, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && v >= 1 && v <= 8 else { return false; }
            msz = v as! i64;
        } else if child.id == WEBM_ID_DOC_TYPE {
            let dt = webm_trim_nul(src[child.payload_start..child.end]);
            saw_doc_type = true;
            if webm_eq_ascii(dt, "webm") {
                doc_type = WebmDocType.Webm;
            } else if webm_eq_ascii(dt, "matroska") {
                doc_type = WebmDocType.Matroska;
            } else {
                return false;
            }
        } else if child.id == WEBM_ID_DOC_TYPE_VERSION {
            let v, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && v <= 0xFFFF_FFFF else { return false; }
            ver = v as! u32;
        } else if child.id == WEBM_ID_DOC_TYPE_READ_VERSION {
            let v, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && v <= 0xFFFF_FFFF else { return false; }
            read_ver = v as! u32;
        }
        p = child.end;
    }

    if !saw_doc_type {
        doc_type = WebmDocType.Matroska;
    }
    info.doc_type = doc_type;
    info.doc_type_version = ver;
    info.doc_type_read_ver = read_ver;
    info.has_ebml = true;
    max_id = mid;
    max_sz = msz;
    return true;
}

fn webm_apply_info_timing(
    src:       const u8[:],
    scale_sp:  WebmSpan,
    has_scale: bool,
    dur_ticks: f64,
    has_dur:   bool,
    info:      WebmContainerInfo&,
) {
    let scale_ns: u64 = if has_scale {
        let v, _ = webm_read_uint(src, scale_sp.start, scale_sp.end);
        v
    } else {
        WEBM_DEFAULT_TC_NS
    };
    info.timecode_scale_ns = scale_ns;
    info.duration_ticks = dur_ticks;
    if has_dur {
        let scale_f64: f64 = scale_ns;
        let dur_f64 = dur_ticks * scale_f64;
        if dur_f64 >= 0.0 && dur_f64 < 18446744073709551616.0 {
            info.duration_ns = dur_f64 as! u64;
        } else {
            info.duration_ns = 0;
        }
    }
    info.has_info = true;
}

fn webm_parse_info(src: const u8[:], elem: WebmElement, info: WebmContainerInfo&, max_id: i64, max_sz: i64) -> bool {
    var scale_sp = WebmSpan { .. };
    var has_scale = false;
    var dur_ticks: f64 = 0.0;
    var has_dur = false;

    var p = elem.payload_start;
    while p < elem.end {
        let child, st = webm_next_element(src, p, elem.end, false, max_id, max_sz);
        guard st.ok() else {
            return false;
        }
        if child.id == WEBM_ID_TIMECODE_SCALE {
            let v, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && v > 0 else { return false; }
            scale_sp = WebmSpan { start: child.payload_start, end: child.end };
            has_scale = true;
        } else if child.id == WEBM_ID_DURATION {
            let d, ok = webm_read_float(src, child.payload_start, child.end);
            guard ok && d >= 0.0 else { return false; }
            dur_ticks = d;
            has_dur = true;
        }
        p = child.end;
    }

    webm_apply_info_timing(src, scale_sp, has_scale, dur_ticks, has_dur, info);
    return true;
}

fn webm_parse_audio_sub(
    src:    const u8[:],
    elem:   WebmElement,
    track:  WebmAudioTrack&,
    max_id: i64,
    max_sz: i64,
    depth:  i64,
) -> bool {
    guard depth < WEBM_MAX_NESTING else {
        return false;
    }
    var p = elem.payload_start;
    while p < elem.end {
        let child, st = webm_next_element(src, p, elem.end, false, max_id, max_sz);
        guard st.ok() else {
            return false;
        }
        if child.id == WEBM_ID_SAMPLING_FREQ {
            let sr, ok = webm_read_float(src, child.payload_start, child.end);
            guard ok && sr > 0.0 && sr <= 4294967295.0 else { return false; }
            track.sampling_frequency = sr;
            track.sample_rate = (sr + 0.5) as! u32;
        } else if child.id == WEBM_ID_OUT_SAMPLING_FREQ {
            let sr, ok = webm_read_float(src, child.payload_start, child.end);
            guard ok && sr > 0.0 && sr <= 4294967295.0 else { return false; }
            track.out_sampling_freq = sr;
        } else if child.id == WEBM_ID_CHANNELS {
            let ch, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && ch >= 1 && ch <= 255 else { return false; }
            track.channels = ch as! u8;
        } else if child.id == WEBM_ID_BIT_DEPTH {
            let bd, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && bd >= 1 && bd <= 255 else { return false; }
            track.bit_depth = bd as! u8;
        }
        p = child.end;
    }
    return true;
}

struct WebmCodecIdMatch {
    codec:             WebmAudioCodec = WebmAudioCodec.Unknown,
    is_big_endian:     bool           = false,
    is_float:          bool           = false,
    aac_default_aot:   u8             = 0,
    aac_is_sbr:        bool           = false,
    aac_is_mpeg2:      bool           = false,
    aac_requires_priv: bool           = false,
}

fn webm_match_codec_id(cid: const u8[:]) -> WebmCodecIdMatch {
    if webm_eq_ascii(cid, "A_OPUS") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Opus, .. };
    }
    if webm_eq_ascii(cid, "A_VORBIS") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Vorbis, .. };
    }
    if webm_eq_ascii(cid, "A_FLAC") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Flac, .. };
    }
    if webm_eq_ascii(cid, "A_AC3") || webm_eq_ascii(cid, "A_AC3/BSID9") || webm_eq_ascii(cid, "A_AC3/BSID10") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Ac3, .. };
    }
    if webm_eq_ascii(cid, "A_EAC3") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Eac3, .. };
    }
    if webm_eq_ascii(cid, "A_MPEG/L3") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Mp3, .. };
    }
    if webm_eq_ascii(cid, "A_MPEG/L2") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Mp2, .. };
    }
    if webm_eq_ascii(cid, "A_ALAC") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Alac, .. };
    }
    if webm_eq_ascii(cid, "A_PCM/INT/LIT") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Pcm, .. };
    }
    if webm_eq_ascii(cid, "A_PCM/INT/BIG") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Pcm, is_big_endian: true, .. };
    }
    if webm_eq_ascii(cid, "A_PCM/FLOAT/IEEE") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Pcm, is_float: true, .. };
    }
    if webm_eq_ascii(cid, "A_MS/ACM") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.MsAcm, .. };
    }
    if webm_eq_ascii(cid, "A_AAC") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_requires_priv: true, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG4/LC") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 2, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG4/LC/SBR") || webm_eq_ascii(cid, "A_AAC/MPEG4/SBR") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 2, aac_is_sbr: true, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG2/LC") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 2, aac_is_mpeg2: true, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG2/LC/SBR") {
        return WebmCodecIdMatch {
            codec:           WebmAudioCodec.Aac,
            aac_default_aot: 2,
            aac_is_sbr:      true,
            aac_is_mpeg2:    true,
            ..
        };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG4/MAIN") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 1, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG2/MAIN") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 1, aac_is_mpeg2: true, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG4/SSR") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 3, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG2/SSR") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 3, aac_is_mpeg2: true, .. };
    }
    if webm_eq_ascii(cid, "A_AAC/MPEG4/LTP") {
        return WebmCodecIdMatch { codec: WebmAudioCodec.Aac, aac_default_aot: 4, .. };
    }
    return WebmCodecIdMatch { .. };
}

fn webm_parse_content_compression(
    src:          const u8[:],
    elem:         WebmElement,
    max_id:       i64,
    max_sz:       i64,
    comp_algo:    i64&,
    has_settings: bool&,
    settings_sp:  WebmSpan&,
) -> bool {
    var cp = elem.payload_start;
    while cp < elem.end {
        let cc, st_cc = webm_next_element(src, cp, elem.end, false, max_id, max_sz);
        guard st_cc.ok() else {
            return false;
        }
        if cc.id == WEBM_ID_CONTENT_COMP_ALGO {
            let v, ok = webm_read_uint(src, cc.payload_start, cc.end);
            guard ok else { return false; }
            comp_algo = if v == WEBM_COMP_ALGO_HEADER_STRIP { 3 } else { -1 };
        } else if cc.id == WEBM_ID_CONTENT_COMP_CFG {
            has_settings = true;
            settings_sp = WebmSpan { start: cc.payload_start, end: cc.end };
        }
        cp = cc.end;
    }
    return true;
}

fn webm_parse_single_content_encoding(
    src:             const u8[:],
    elem:            WebmElement,
    max_id:          i64,
    max_sz:          i64,
    strip_len_out:   u8&,
    strip_bytes_out: u8[16]&,
) -> bool, bool {
    var enc_scope:       i64      = 1;
    var enc_type:        i64      = 0;
    var has_compression: bool     = false;
    var dup_compression: bool     = false;
    var has_encryption:  bool     = false;
    var comp_algo:       i64      = 0;
    var has_settings:    bool     = false;
    var settings_sp:     WebmSpan = WebmSpan { .. };

    var ep = elem.payload_start;
    while ep < elem.end {
        let sub, st_sub = webm_next_element(src, ep, elem.end, false, max_id, max_sz);
        guard st_sub.ok() else {
            return false, false;
        }
        if sub.id == WEBM_ID_CONTENT_ENC_ORDER {
            let _, ok = webm_read_uint(src, sub.payload_start, sub.end);
            guard ok else { return false, false; }
        } else if sub.id == WEBM_ID_CONTENT_ENC_SCOPE {
            let v, ok = webm_read_uint(src, sub.payload_start, sub.end);
            guard ok else { return false, false; }
            enc_scope = if v == WEBM_CONTENT_ENC_SCOPE_FRAME { 1 } else { -1 };
        } else if sub.id == WEBM_ID_CONTENT_ENC_TYPE {
            let v, ok = webm_read_uint(src, sub.payload_start, sub.end);
            guard ok else { return false, false; }
            enc_type = if v == WEBM_CONTENT_ENC_COMPRESSION { 0 } else { -1 };
        } else if sub.id == WEBM_ID_CONTENT_ENCRYPTION {
            has_encryption = true;
        } else if sub.id == WEBM_ID_CONTENT_COMPRESSION {
            if has_compression {
                dup_compression = true;
            }
            has_compression = true;
            guard webm_parse_content_compression(
                src, sub, max_id, max_sz, comp_algo, has_settings, settings_sp,
            ) else {
                return false, false;
            }
        }
        ep = sub.end;
    }

    if has_encryption
        || dup_compression
        || enc_type != 0
        || enc_scope != 1
        || !has_compression
        || comp_algo != 3 {
        return true, false;
    }

    let cfg = settings_sp.slice(src);
    guard has_settings && cfg.len >= 1 && cfg.len <= WEBM_MAX_HEADER_STRIP else {
        return true, false;
    }
    for i in 0..cfg.len {
        strip_bytes_out[i] = cfg[i];
    }
    strip_len_out = cfg.len as! u8;
    return true, true;
}

// Parses Matroska `ContentEncodings` (`0x6D80`) -> `ContentEncoding` (`0x6240`) ->
// `ContentCompression` (`0x5034`). Supports only `ContentCompAlgo == 3` (Header Stripping,
// up to 16 bytes) and fails closed on zlib/bzlib/lzo1x compression or `ContentEncryption`.
// Returns `(ebml_ok, encoding_supported)`.
fn webm_parse_content_encodings(
    src:             const u8[:],
    elem:            WebmElement,
    max_id:          i64,
    max_sz:          i64,
    strip_len_out:   u8&,
    strip_bytes_out: u8[16]&,
) -> bool, bool {
    var p = elem.payload_start;
    var saw_encoding = false;
    var supported = true;

    while p < elem.end {
        let child, st = webm_next_element(src, p, elem.end, false, max_id, max_sz);
        guard st.ok() else {
            return false, false;
        }
        if child.id == WEBM_ID_CONTENT_ENCODING {
            if saw_encoding {
                supported = false;
            }
            saw_encoding = true;
            let ebml_ok, single_ok = webm_parse_single_content_encoding(
                src, child, max_id, max_sz, strip_len_out, strip_bytes_out,
            );
            guard ebml_ok else {
                return false, false;
            }
            if !single_ok {
                supported = false;
            }
        }
        p = child.end;
    }

    return true, saw_encoding && supported;
}

fn webm_validate_opus_private(priv_bytes: const u8[:], track: WebmAudioTrack&) -> bool {
    if priv_bytes.len == 0 {
        return true;
    }
    guard priv_bytes.len >= 19 && webm_starts_with(priv_bytes, "OpusHead") else {
        return false;
    }
    if track.channels == 0 {
        track.channels = priv_bytes[9];
    }
    if track.sample_rate == 0 {
        track.sample_rate = 48000;
        track.sampling_frequency = 48000.0;
    }
    return true;
}

fn webm_validate_vorbis_private(priv_bytes: const u8[:], track: WebmAudioTrack&) -> bool {
    guard priv_bytes.len > 0 else {
        return false;
    }
    let p0, ok0 = vorbis_header_packet(priv_bytes, 0);
    let p1, ok1 = vorbis_header_packet(priv_bytes, 1);
    let p2, ok2 = vorbis_header_packet(priv_bytes, 2);
    guard ok0 && ok1 && ok2 else {
        return false;
    }
    guard p0.len >= 30 && webm_starts_with(p0, "\x01vorbis") else {
        return false;
    }
    guard p1.len >= 7 && webm_starts_with(p1, "\x03vorbis") else {
        return false;
    }
    guard p2.len >= 8 && webm_starts_with(p2, "\x05vorbis") else {
        return false;
    }
    if track.channels == 0 {
        track.channels = p0[11];
    }
    if track.sample_rate == 0 {
        let vorbis_sr = webm_read_le_u32(p0, 12);
        if vorbis_sr > 0 {
            track.sample_rate = vorbis_sr;
            track.sampling_frequency = vorbis_sr;
        }
    }
    return true;
}

fn webm_validate_flac_private(src: const u8[:], priv_bytes: const u8[:], track: WebmAudioTrack&) -> bool {
    if priv_bytes.len == 0 {
        return true;
    }
    var si_sr:  u32 = 0;
    var si_ch:  u8  = 0;
    var si_bps: u8  = 0;
    let si_sp, ok_si = webm_extract_flac_streaminfo(src, track.codec_private, si_sr, si_ch, si_bps);
    guard ok_si else {
        return false;
    }
    track.flac_streaminfo = si_sp;
    if track.sample_rate == 0 {
        track.sample_rate = si_sr;
        track.sampling_frequency = si_sr;
    }
    if track.channels == 0 {
        track.channels = si_ch;
    }
    if track.bit_depth == 0 {
        track.bit_depth = si_bps;
    }
    return true;
}

fn webm_validate_aac_private(
    priv_bytes: const u8[:],
    track:      WebmAudioTrack&,
    cid_match:  const WebmCodecIdMatch&,
) -> bool {
    if priv_bytes.len > 0 {
        var aac_cfg, ok_asc = webm_parse_aac_asc(priv_bytes);
        guard ok_asc else {
            return false;
        }
        if cid_match.aac_is_mpeg2 {
            aac_cfg.is_mpeg2 = true;
        }
        if cid_match.aac_is_sbr && !aac_cfg.is_sbr {
            aac_cfg.is_sbr = true;
            if aac_cfg.ext_sample_rate == 0 && track.out_sampling_freq > 0.0 {
                let ext_hz = (track.out_sampling_freq + 0.5) as! u32;
                if ext_hz > 0 {
                    aac_cfg.ext_sample_rate = ext_hz;
                    aac_cfg.sample_rate = ext_hz;
                }
            }
        }
        track.aac = aac_cfg;
        if track.sample_rate == 0 && aac_cfg.sample_rate > 0 {
            track.sample_rate = aac_cfg.sample_rate;
            track.sampling_frequency = aac_cfg.sample_rate;
        }
        if track.channels == 0 && aac_cfg.channels > 0 {
            track.channels = aac_cfg.channels;
        }
        return true;
    }

    guard !cid_match.aac_requires_priv && cid_match.aac_default_aot > 0 else {
        return false;
    }
    let ext_from_elem: u32 = if track.out_sampling_freq > 0.0 {
        (track.out_sampling_freq + 0.5) as! u32
    } else {
        0
    };
    let core_sr: u32 = if track.sample_rate > 0 {
        track.sample_rate
    } else if cid_match.aac_is_sbr && ext_from_elem >= 14700 {
        ext_from_elem / 2
    } else {
        8000
    };
    let ch: u8 = if track.channels > 0 { track.channels } else { 1 };
    var aac_cfg, ok_syn = webm_synthesize_aac_asc(
        cid_match.aac_default_aot, core_sr, ext_from_elem, ch, cid_match.aac_is_sbr,
    );
    guard ok_syn else {
        return false;
    }
    aac_cfg.is_mpeg2 = cid_match.aac_is_mpeg2;
    track.aac = aac_cfg;
    if track.sample_rate == 0 && aac_cfg.sample_rate > 0 {
        track.sample_rate = aac_cfg.sample_rate;
        track.sampling_frequency = aac_cfg.sample_rate;
    }
    return true;
}

fn webm_validate_alac_private(src: const u8[:], track: WebmAudioTrack&) -> bool {
    var alac_sr:  u32 = 0;
    var alac_ch:  u8  = 0;
    var alac_bps: u8  = 0;
    let alac_sp, ok_alac = webm_extract_alac_cookie(src, track.codec_private, alac_sr, alac_ch, alac_bps);
    guard ok_alac else {
        return false;
    }
    track.alac_config = alac_sp;
    if track.sample_rate == 0 {
        track.sample_rate = alac_sr;
        track.sampling_frequency = alac_sr;
    }
    if track.channels == 0 {
        track.channels = alac_ch;
    }
    if track.bit_depth == 0 {
        track.bit_depth = alac_bps;
    }
    return true;
}

fn webm_validate_pcm_params(track: WebmAudioTrack&) -> bool {
    if track.is_float {
        if track.bit_depth == 0 {
            track.bit_depth = 32;
        }
        return track.bit_depth == 32 || track.bit_depth == 64;
    }
    if track.bit_depth == 0 {
        track.bit_depth = 8;
    }
    return track.bit_depth == 8 || track.bit_depth == 16 || track.bit_depth == 24 || track.bit_depth == 32;
}

fn webm_validate_ms_acm_private(src: const u8[:], track: WebmAudioTrack&) -> bool {
    let wf, ok_wf = webm_parse_ms_acm(src, track.codec_private);
    guard ok_wf else {
        return false;
    }
    track.ms_acm = wf;
    if track.sample_rate == 0 {
        track.sample_rate = wf.sample_rate;
        track.sampling_frequency = wf.sample_rate;
    }
    if track.channels == 0 && wf.channels <= 255 {
        track.channels = wf.channels as! u8;
    }
    if track.bit_depth == 0 && wf.bits_per_sample > 0 && wf.bits_per_sample <= 255 {
        track.bit_depth = wf.bits_per_sample as! u8;
    }
    return true;
}

fn webm_validate_audio_codec_private(
    src:       const u8[:],
    track:     WebmAudioTrack&,
    cid_match: const WebmCodecIdMatch&,
) -> bool {
    let priv_bytes = track.codec_private.slice(src);
    match track.codec {
        Opus => { return webm_validate_opus_private(priv_bytes, track); },
        Vorbis => { return webm_validate_vorbis_private(priv_bytes, track); },
        Flac => { return webm_validate_flac_private(src, priv_bytes, track); },
        Aac => { return webm_validate_aac_private(priv_bytes, track, cid_match); },
        Alac => { return webm_validate_alac_private(src, track); },
        Pcm => { return webm_validate_pcm_params(track); },
        MsAcm => { return webm_validate_ms_acm_private(src, track); },
        Ac3, Eac3, Mp3, Mp2, Unknown => { return true; },
    }
}

fn webm_parse_track_entry(
    src:    const u8[:],
    elem:   WebmElement,
    max_id: i64,
    max_sz: i64,
    depth:  i64,
) -> WebmAudioTrack, bool, bool {
    guard depth < WEBM_MAX_NESTING else {
        return WebmAudioTrack { .. }, false, false;
    }
    var track = WebmAudioTrack { .. };
    var track_type:            i64              = 0;
    var cid_match:             WebmCodecIdMatch = WebmCodecIdMatch { .. };
    var has_content_enc:       bool             = false;
    var content_enc_supported: bool             = true;

    var p = elem.payload_start;
    while p < elem.end {
        let child, st = webm_next_element(src, p, elem.end, false, max_id, max_sz);
        guard st.ok() else {
            return WebmAudioTrack { .. }, false, false;
        }
        if child.id == WEBM_ID_TRACK_NUMBER {
            let tn, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok && tn > 0 else { return WebmAudioTrack { .. }, false, false; }
            track.track_number = tn;
        } else if child.id == WEBM_ID_TRACK_UID {
            let uid, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok else { return WebmAudioTrack { .. }, false, false; }
            track.track_uid = uid;
        } else if child.id == WEBM_ID_TRACK_TYPE {
            let tt, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok else { return WebmAudioTrack { .. }, false, false; }
            track_type = if tt == WEBM_TRACK_AUDIO { 2 } else { 0 };
        } else if child.id == WEBM_ID_DEFAULT_DURATION {
            let dd, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok else { return WebmAudioTrack { .. }, false, false; }
            track.default_duration_ns = dd;
        } else if child.id == WEBM_ID_CODEC_DELAY {
            let cd, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok else { return WebmAudioTrack { .. }, false, false; }
            track.codec_delay_ns = cd;
        } else if child.id == WEBM_ID_SEEK_PRE_ROLL {
            let sp, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok else { return WebmAudioTrack { .. }, false, false; }
            track.seek_pre_roll_ns = sp;
        } else if child.id == WEBM_ID_CODEC_ID {
            let cid = webm_trim_nul(src[child.payload_start..child.end]);
            track.codec_id = WebmSpan { start: child.payload_start, end: child.payload_start + cid.len };
            cid_match = webm_match_codec_id(cid);
            track.codec = cid_match.codec;
            track.is_big_endian = cid_match.is_big_endian;
            track.is_float = cid_match.is_float;
        } else if child.id == WEBM_ID_CODEC_PRIVATE {
            track.codec_private = WebmSpan { start: child.payload_start, end: child.end };
        } else if child.id == WEBM_ID_AUDIO {
            guard webm_parse_audio_sub(src, child, track, max_id, max_sz, depth + 1) else {
                return WebmAudioTrack { .. }, false, false;
            }
        } else if child.id == WEBM_ID_CONTENT_ENCODINGS {
            guard !has_content_enc else {
                return WebmAudioTrack { .. }, false, false;
            }
            has_content_enc = true;
            let ebml_ok, enc_ok = webm_parse_content_encodings(
                src, child, max_id, max_sz, track.header_strip_len, track.header_strip_bytes,
            );
            guard ebml_ok else {
                return WebmAudioTrack { .. }, false, false;
            }
            content_enc_supported = enc_ok;
            if !enc_ok {
                track.header_strip_len = 0;
            }
        }
        p = child.end;
    }

    if track_type != 2 {
        return WebmAudioTrack { .. }, false, true;
    }
    guard !has_content_enc || content_enc_supported else {
        return WebmAudioTrack { .. }, false, false;
    }
    guard track.track_number > 0 else {
        return WebmAudioTrack { .. }, false, false;
    }
    guard webm_validate_audio_codec_private(src, track, cid_match) else {
        return WebmAudioTrack { .. }, false, false;
    }
    if track.sample_rate == 0 {
        track.sample_rate = 8000;
        track.sampling_frequency = WEBM_DEFAULT_SR_HZ;
    }
    if track.channels == 0 {
        track.channels = 1;
    }
    track.found = true;
    return track, true, true;
}

fn webm_parse_tracks(src: const u8[:], elem: WebmElement, info: WebmContainerInfo&, max_id: i64, max_sz: i64) -> bool {
    var p = elem.payload_start;
    while p < elem.end {
        let child, st = webm_next_element(src, p, elem.end, false, max_id, max_sz);
        guard st.ok() else {
            return false;
        }
        if child.id == WEBM_ID_TRACK_ENTRY {
            let trk, is_audio, ok_trk = webm_parse_track_entry(src, child, max_id, max_sz, 2);
            guard ok_trk else {
                return false;
            }
            if is_audio {
                if !info.audio.found || (info.audio.codec == WebmAudioCodec.Unknown && trk.codec != WebmAudioCodec.Unknown) {
                    info.audio = trk;
                }
            }
        }
        p = child.end;
    }
    info.has_tracks = true;
    return true;
}

// Probes leading bytes to detect an EBML / WebM / Matroska container (`0x1A45DFA3`).
//
// Example:
//   if kometa::webm_probe(chunk) { ... }
fn webm_probe(src: const u8[:]) -> bool {
    let elem, st = webm_next_element(src, 0, src.len, true, 4, 8);
    guard st.ok() && elem.id == WEBM_ID_EBML && !elem.is_unknown_size else {
        return false;
    }
    var info = WebmContainerInfo { .. };
    var max_id: i64 = 4;
    var max_sz: i64 = 8;
    return webm_parse_ebml_header(src, elem, info, max_id, max_sz);
}

fn webm_is_cues_seek_id(src: const u8[:], start: i64, end: i64) -> bool, bool {
    let v, ok = webm_read_uint(src, start, end);
    guard ok else {
        return false, false;
    }
    let cues_id: u64 = WEBM_ID_CUES;
    return v == cues_id, true;
}

fn webm_parse_seek_head(
    src:    const u8[:],
    elem:   WebmElement,
    info:   WebmContainerInfo&,
    max_id: i64,
    max_sz: i64,
) -> bool {
    var p = elem.payload_start;
    while p < elem.end {
        let child, st = webm_next_element(src, p, elem.end, false, max_id, max_sz);
        guard st.ok() else {
            return false;
        }
        if child.id == WEBM_ID_SEEK {
            var is_cues_id: bool = false;
            var seek_pos:   i64  = 0;
            var has_pos:    bool = false;
            var sp = child.payload_start;
            while sp < child.end {
                let sub, st_sub = webm_next_element(src, sp, child.end, false, max_id, max_sz);
                guard st_sub.ok() else { break; }
                if sub.id == WEBM_ID_SEEK_ID {
                    let match_cues, ok = webm_is_cues_seek_id(src, sub.payload_start, sub.end);
                    if ok {
                        is_cues_id = match_cues;
                    }
                } else if sub.id == WEBM_ID_SEEK_POS {
                    let v, ok = webm_read_uint(src, sub.payload_start, sub.end);
                    if ok && v <= WEBM_MAX_I64_U64 {
                        seek_pos = v as! i64;
                        has_pos = true;
                    }
                }
                sp = sub.end;
            }
            if is_cues_id && has_pos && info.segment_data_start >= 0 && info.cues_seek_offset < 0 {
                let max_rel = (WEBM_MAX_I64_U64 as! i64) - info.segment_data_start;
                if seek_pos <= max_rel {
                    info.cues_seek_offset = info.segment_data_start + seek_pos;
                }
            }
        }
        p = child.end;
    }
    return true;
}

// Parses EBML header, `Segment`, `Info`, `Tracks` (extracting audio `TrackEntry` metadata,
// `ContentEncodings` header-stripping settings, and `CodecPrivate` configs for Opus, Vorbis, FLAC,
// AC-3/E-AC-3, AAC, MP3/MP2, ALAC, PCM, and MS ACM), `Cues` span, and the first `Cluster` offset.
// Supports both complete files and streaming/unknown-size `Segment` prefixes.
//
// Example:
//   let info, st = kometa::webm_parse(webm_bytes);
//   if st.ok() && info.audio.found { ... }
fn webm_parse(src: const u8[:]) -> WebmContainerInfo, WebmStatus {
    guard src.len > 0 else {
        return WebmContainerInfo { .. }, WebmStatus.NeedMore;
    }
    var info = WebmContainerInfo { .. };
    var max_id: i64 = 4;
    var max_sz: i64 = 8;

    let ebml, st_ebml = webm_next_element(src, 0, src.len, true, 4, 8);
    if !st_ebml.ok() {
        return WebmContainerInfo { .. }, if st_ebml == WebmStatus.End { WebmStatus.NeedMore } else { st_ebml };
    }
    guard ebml.id == WEBM_ID_EBML && !ebml.is_unknown_size else {
        return WebmContainerInfo { .. }, WebmStatus.Invalid;
    }
    guard webm_parse_ebml_header(src, ebml, info, max_id, max_sz) else {
        return WebmContainerInfo { .. }, WebmStatus.Invalid;
    }

    var pos = ebml.end;
    var found_seg = false;
    var seg = WebmElement { .. };
    var seg_decl_end: i64 = -1;

    let src_len = src.len;
    while pos < src_len {
        let top, decl_end, st_top = webm_peek_element_header(src, pos, src.len, max_id, max_sz);
        if st_top == WebmStatus.End {
            break;
        }
        if !st_top.ok() {
            return WebmContainerInfo { .. }, st_top;
        }
        if top.id == WEBM_ID_SEGMENT {
            seg = top;
            seg_decl_end = decl_end;
            found_seg = true;
            break;
        }
        guard !top.is_unknown_size && decl_end <= src.len else {
            return WebmContainerInfo { .. }, if top.is_unknown_size { WebmStatus.Invalid } else { WebmStatus.NeedMore };
        }
        pos = decl_end;
    }

    guard found_seg else {
        return WebmContainerInfo { .. }, WebmStatus.NeedMore;
    }
    info.has_segment = true;
    info.segment_data_start = seg.payload_start;
    info.segment_unknown_size = seg.is_unknown_size;
    info.segment_end = seg_decl_end;

    let scan_end = if seg.is_unknown_size || seg_decl_end > src.len { src.len } else { seg_decl_end };
    var sp = seg.payload_start;
    while sp < scan_end {
        let child, decl_end, st_c = webm_peek_element_header(src, sp, scan_end, max_id, max_sz);
        if st_c == WebmStatus.End {
            break;
        }
        if !st_c.ok() {
            if info.has_tracks && info.audio.found && info.first_cluster_offset >= 0 {
                return info, WebmStatus.Ok;
            }
            return WebmContainerInfo { .. }, st_c;
        }
        if child.id == WEBM_ID_INFO {
            guard !child.is_unknown_size && (seg.is_unknown_size || decl_end <= seg_decl_end) else {
                return WebmContainerInfo { .. }, WebmStatus.Invalid;
            }
            guard decl_end <= scan_end else {
                return WebmContainerInfo { .. }, WebmStatus.NeedMore;
            }
            guard webm_parse_info(src, child, info, max_id, max_sz) else {
                return WebmContainerInfo { .. }, WebmStatus.Invalid;
            }
        } else if child.id == WEBM_ID_TRACKS {
            guard !child.is_unknown_size && (seg.is_unknown_size || decl_end <= seg_decl_end) else {
                return WebmContainerInfo { .. }, WebmStatus.Invalid;
            }
            guard decl_end <= scan_end else {
                return WebmContainerInfo { .. }, WebmStatus.NeedMore;
            }
            guard webm_parse_tracks(src, child, info, max_id, max_sz) else {
                return WebmContainerInfo { .. }, WebmStatus.Invalid;
            }
        } else if child.id == WEBM_ID_SEEK_HEAD {
            if !child.is_unknown_size && decl_end <= scan_end {
                let _ = webm_parse_seek_head(src, child, info, max_id, max_sz);
            }
        } else if child.id == WEBM_ID_CUES {
            if !child.is_unknown_size && decl_end <= scan_end {
                info.cues_span = WebmSpan { start: child.payload_start, end: decl_end };
                info.has_cues = true;
            }
        } else if child.id == WEBM_ID_CLUSTER {
            if info.first_cluster_offset < 0 {
                info.first_cluster_offset = child.offset;
            }
            if child.is_unknown_size || decl_end > scan_end {
                break;
            }
        } else if child.is_unknown_size || (!seg.is_unknown_size && decl_end > seg_decl_end) {
            if info.has_tracks && info.audio.found && info.first_cluster_offset >= 0 {
                return info, WebmStatus.Ok;
            }
            return WebmContainerInfo { .. }, WebmStatus.Invalid;
        } else if decl_end > scan_end {
            if info.has_tracks && info.audio.found && info.first_cluster_offset >= 0 {
                return info, WebmStatus.Ok;
            }
            return WebmContainerInfo { .. }, WebmStatus.NeedMore;
        }
        if child.is_unknown_size {
            break;
        }
        sp = decl_end;
    }

    guard info.has_tracks && info.audio.found else {
        if seg.is_unknown_size || seg_decl_end > src.len {
            return WebmContainerInfo { .. }, WebmStatus.NeedMore;
        }
        return WebmContainerInfo { .. }, WebmStatus.Invalid;
    }
    return info, WebmStatus.Ok;
}

// Opens a zero-allocation `WebmClusterCursor` over parsed `WebmContainerInfo`.
//
// Example:
//   var cur, ok = kometa::webm_open_clusters(webm_bytes, info);
//   assert(ok);
fn webm_open_clusters(src: const u8[:], info: const WebmContainerInfo&) -> WebmClusterCursor, bool {
    guard src.len >= 0 && info.has_segment && info.audio.found else {
        return WebmClusterCursor { .. }, false;
    }
    let start_pos = if info.first_cluster_offset >= 0 {
        info.first_cluster_offset
    } else {
        info.segment_data_start
    };
    return WebmClusterCursor {
        track_number:         info.audio.track_number,
        timecode_scale_ns:    if info.timecode_scale_ns > 0 { info.timecode_scale_ns } else { WEBM_DEFAULT_TC_NS },
        default_duration_ns:  info.audio.default_duration_ns,
        duration_ns:          info.duration_ns,
        segment_data_start:   info.segment_data_start,
        segment_end:          info.segment_end,
        segment_unknown_size: info.segment_unknown_size,
        scan_pos:             start_pos,
        ..
    }, true;
}

// Opens a cursor directly over a standalone WebM `Cluster` fragment (for MSE streaming)
// using `track` metadata from an init segment.
//
// Example:
//   var cur, ok = kometa::webm_open_cluster_fragment(cluster_bytes, init_info.audio, init_info.timecode_scale_ns);
fn webm_open_cluster_fragment(
    seg:               const u8[:],
    track:             const WebmAudioTrack&,
    timecode_scale_ns: u64,
) -> WebmClusterCursor, bool {
    guard seg.len > 0 else {
        return WebmClusterCursor { .. }, false;
    }
    return WebmClusterCursor {
        track_number:         if track.found { track.track_number } else { 0 },
        timecode_scale_ns:    if timecode_scale_ns > 0 { timecode_scale_ns } else { WEBM_DEFAULT_TC_NS },
        default_duration_ns:  track.default_duration_ns,
        segment_data_start:   0,
        segment_end:          -1,
        segment_unknown_size: true,
        scan_pos:             0,
        ..
    }, true;
}

// ---- Block Lacing & Cluster Cursor Stepping --------------------------------

inline fn webm_is_segment_child_element(id: u32) -> bool {
    return id == WEBM_ID_CLUSTER
        || id == WEBM_ID_CUES
        || id == WEBM_ID_TAGS
        || id == WEBM_ID_INFO
        || id == WEBM_ID_TRACKS
        || id == WEBM_ID_SEEK_HEAD
        || id == WEBM_ID_CHAPTERS
        || id == WEBM_ID_ATTACHMENTS
        || id == WEBM_ID_SEGMENT
        || id == WEBM_ID_EBML;
}

fn webm_compute_block_time_ns(cluster_tc: u64, rel_tc: i16, scale_ns: u64) -> u64, bool {
    let rel_i64: i64 = rel_tc;
    let ticks: u64 = if rel_i64 >= 0 {
        let add_u64: u64 = rel_i64 as! u64;
        if cluster_tc > WEBM_MAX_U64 - add_u64 {
            return 0, false;
        }
        cluster_tc + add_u64
    } else {
        let neg_u64: u64 = (-rel_i64) as! u64;
        if neg_u64 >= cluster_tc { 0 } else { cluster_tc - neg_u64 }
    };
    if scale_ns == 0 || ticks == 0 {
        return 0, true;
    }
    guard ticks <= WEBM_MAX_U64 / scale_ns else {
        return 0, false;
    }
    return ticks * scale_ns, true;
}

fn webm_validate_block_lacing(
    src:          const u8[:],
    lacing:       WebmLacing,
    hdr_pos:      i64,
    block_end:    i64,
    n_frames_out: u32&,
    data_pos_out: i64&,
    fixed_sz_out: i64&,
) -> bool {
    if lacing == WebmLacing.None {
        n_frames_out = 1;
        data_pos_out = hdr_pos;
        fixed_sz_out = 0;
        return true;
    }
    guard hdr_pos < block_end else {
        return false;
    }
    let n_frames: i64 = (src[hdr_pos] as i64) + 1;
    var p = hdr_pos + 1;
    n_frames_out = n_frames as! u32;

    if lacing == WebmLacing.Fixed {
        let payload = block_end - p;
        guard payload >= 0 && payload % n_frames == 0 else {
            return false;
        }
        data_pos_out = p;
        fixed_sz_out = payload / n_frames;
        return true;
    }

    if n_frames == 1 {
        data_pos_out = p;
        fixed_sz_out = 0;
        return true;
    }

    var total_laced: i64 = 0;
    if lacing == WebmLacing.Xiph {
        for _ in 0..(n_frames - 1) {
            var fsz: i64 = 0;
            loop {
                guard p < block_end else {
                    return false;
                }
                let b: i64 = src[p];
                p += 1;
                guard fsz <= (block_end - p) - b else {
                    return false;
                }
                fsz += b;
                if b < 255 {
                    break;
                }
            }
            guard total_laced <= (block_end - p) - fsz else {
                return false;
            }
            total_laced += fsz;
        }
    } else {
        // EBML lacing: first size is unsigned VINT, subsequent (n_frames - 2) sizes are signed VINT deltas.
        let sz0_u, unk0, p0, st0 = webm_read_vint_size(src, p, block_end, 8, WebmStatus.Invalid);
        guard st0.ok() && !unk0 && sz0_u <= WEBM_MAX_I64_U64 else {
            return false;
        }
        p = p0;
        var prev_sz: i64 = sz0_u as! i64;
        guard prev_sz <= block_end - p else {
            return false;
        }
        total_laced = prev_sz;
        for _ in 1..(n_frames - 1) {
            let delta, p_next, ok_d = webm_read_vint_signed(src, p, block_end);
            guard ok_d else {
                return false;
            }
            p = p_next;
            let sz = prev_sz + delta;
            guard sz >= 0 && total_laced <= (block_end - p) - sz else {
                return false;
            }
            prev_sz = sz;
            total_laced += sz;
        }
    }

    guard p + total_laced <= block_end else {
        return false;
    }
    data_pos_out = p;
    fixed_sz_out = 0;
    return true;
}

fn webm_enter_block(
    cur:            WebmClusterCursor&,
    src:            const u8[:],
    block_start:    i64,
    block_end:      i64,
    is_simple:      bool,
    duration_ticks: u64,
    discard_ns:     i64,
    group_keyframe: bool,
) -> bool, bool {
    guard block_start >= 0 && block_end >= block_start && block_end <= src.len else {
        return false, false;
    }
    let trk_u64, unk, tc_pos, st_trk = webm_read_vint_size(src, block_start, block_end, 8, WebmStatus.Invalid);
    guard st_trk.ok() && !unk && trk_u64 > 0 else {
        return false, false;
    }
    guard block_end - tc_pos >= 3 else {
        return false, false;
    }
    let rel_tc = webm_read_be_u16_signed(src, tc_pos);
    let flags = src[tc_pos + 2];
    let hdr_pos = tc_pos + 3;

    if cur.track_number != 0 && trk_u64 != cur.track_number {
        return false, true;
    }

    let time_ns, ok_tm = webm_compute_block_time_ns(cur.cluster_timecode, rel_tc, cur.timecode_scale_ns);
    guard ok_tm else {
        return false, false;
    }

    let lace_bits = (flags & WEBM_BLOCK_FLAG_LACING_MASK) >> 1;
    let lacing = if lace_bits == 0 {
        WebmLacing.None
    } else if lace_bits == 1 {
        WebmLacing.Xiph
    } else if lace_bits == 2 {
        WebmLacing.Fixed
    } else {
        WebmLacing.Ebml
    };

    var n_frames: u32 = 1;
    var data_pos: i64 = hdr_pos;
    var fixed_sz: i64 = 0;
    guard webm_validate_block_lacing(src, lacing, hdr_pos, block_end, n_frames, data_pos, fixed_sz) else {
        return false, false;
    }

    let total_dur_ns: u64 = if duration_ticks > 0 {
        if cur.timecode_scale_ns != 0 && duration_ticks > WEBM_MAX_U64 / cur.timecode_scale_ns {
            return false, false;
        }
        duration_ticks * cur.timecode_scale_ns
    } else {
        0
    };
    let frame_dur_ns: u64 = if total_dur_ns > 0 {
        total_dur_ns / n_frames
    } else {
        cur.default_duration_ns
    };

    cur.in_block = true;
    cur.lacing = lacing;
    cur.lacing_pos = if lacing == WebmLacing.None { data_pos } else { hdr_pos + 1 };
    cur.lacing_hdr_end = data_pos;
    cur.frame_data_pos = data_pos;
    cur.block_end = block_end;
    cur.prev_ebml_size = 0;
    cur.fixed_frame_size = fixed_sz;
    cur.frame_idx = 0;
    cur.frame_count = n_frames;
    cur.block_time_ns = time_ns;
    cur.block_dur_ns = total_dur_ns;
    cur.block_frame_dur_ns = frame_dur_ns;
    cur.block_discard_ns = discard_ns;
    cur.block_track = trk_u64;
    cur.block_keyframe = if is_simple { (flags & WEBM_BLOCK_FLAG_KEYFRAME) != 0 } else { group_keyframe };
    cur.block_discardable = if is_simple { (flags & WEBM_BLOCK_FLAG_DISCARDABLE) != 0 } else { false };
    cur.block_invisible = (flags & WEBM_BLOCK_FLAG_INVISIBLE) != 0;
    return true, true;
}

fn webm_finish_block_group(
    cur:        WebmClusterCursor&,
    src:        const u8[:],
    blk_start:  i64,
    blk_end:    i64,
    dur_sp:     WebmSpan,
    has_dur:    bool,
    discard_ns: i64,
    has_ref:    bool,
) -> bool, bool {
    let dur_ticks: u64 = if has_dur {
        let d, _ = webm_read_uint(src, dur_sp.start, dur_sp.end);
        d
    } else {
        0
    };
    return webm_enter_block(cur, src, blk_start, blk_end, false, dur_ticks, discard_ns, !has_ref);
}

fn webm_enter_block_group(cur: WebmClusterCursor&, src: const u8[:], group: WebmElement) -> bool, bool {
    var has_block = false;
    var blk_start: i64 = 0;
    var blk_end:   i64 = 0;
    var dur_sp = WebmSpan { .. };
    var has_dur = false;
    var discard_ns: i64 = 0;
    var has_ref = false;

    var p = group.payload_start;
    while p < group.end {
        let child, st = webm_next_element(src, p, group.end, false, 4, 8);
        guard st.ok() else {
            return false, false;
        }
        if child.id == WEBM_ID_BLOCK {
            blk_start = child.payload_start;
            blk_end = child.end;
            has_block = true;
        } else if child.id == WEBM_ID_BLOCK_DURATION {
            let _, ok = webm_read_uint(src, child.payload_start, child.end);
            guard ok else { return false, false; }
            dur_sp = WebmSpan { start: child.payload_start, end: child.end };
            has_dur = true;
        } else if child.id == WEBM_ID_DISCARD_PADDING {
            let dp, ok = webm_read_sint(src, child.payload_start, child.end);
            guard ok else { return false, false; }
            discard_ns = dp;
        } else if child.id == WEBM_ID_REFERENCE_BLOCK {
            has_ref = true;
        }
        p = child.end;
    }

    if !has_block {
        return false, true;
    }
    return webm_finish_block_group(cur, src, blk_start, blk_end, dur_sp, has_dur, discard_ns, has_ref);
}

fn webm_xiph_frame_size(src: const u8[:], lp: i64&, hdr_end: i64) -> i64, bool {
    var fsz: i64 = 0;
    loop {
        guard lp < hdr_end else {
            return 0, false;
        }
        let b: i64 = src[lp];
        lp += 1;
        fsz += b;
        if b < 255 {
            break;
        }
    }
    return fsz, true;
}

fn webm_emit_block_frame(cur: WebmClusterCursor&, src: const u8[:]) -> WebmSample, WebmStatus {
    let idx = cur.frame_idx;
    let cnt = cur.frame_count;
    guard idx < cnt else {
        cur.in_block = false;
        return WebmSample { .. }, WebmStatus.Invalid;
    }

    var frame_end = cur.block_end;
    if cur.lacing == WebmLacing.Fixed {
        frame_end = cur.frame_data_pos + cur.fixed_frame_size;
    } else if cur.lacing == WebmLacing.Xiph && idx + 1 < cnt {
        var lp = cur.lacing_pos;
        let fsz, ok_x = webm_xiph_frame_size(src, lp, cur.lacing_hdr_end);
        guard ok_x else {
            return WebmSample { .. }, WebmStatus.Invalid;
        }
        cur.lacing_pos = lp;
        frame_end = cur.frame_data_pos + fsz;
    } else if cur.lacing == WebmLacing.Ebml && idx + 1 < cnt {
        if idx == 0 {
            let sz0_u, unk, next_lp, st0 = webm_read_vint_size(src, cur.lacing_pos, cur.lacing_hdr_end, 8, WebmStatus.Invalid);
            guard st0.ok() && !unk else {
                return WebmSample { .. }, WebmStatus.Invalid;
            }
            let sz0: i64 = sz0_u as! i64;
            cur.lacing_pos = next_lp;
            cur.prev_ebml_size = sz0;
            frame_end = cur.frame_data_pos + sz0;
        } else {
            let delta, next_lp, ok_d = webm_read_vint_signed(src, cur.lacing_pos, cur.lacing_hdr_end);
            guard ok_d else {
                return WebmSample { .. }, WebmStatus.Invalid;
            }
            let sz = cur.prev_ebml_size + delta;
            guard sz >= 0 else {
                return WebmSample { .. }, WebmStatus.Invalid;
            }
            cur.lacing_pos = next_lp;
            cur.prev_ebml_size = sz;
            frame_end = cur.frame_data_pos + sz;
        }
    }

    guard frame_end >= cur.frame_data_pos && frame_end <= cur.block_end && frame_end <= src.len else {
        return WebmSample { .. }, WebmStatus.Invalid;
    }

    let idx_u64: u64 = idx;
    var frame_time_ns = cur.block_time_ns;
    if idx_u64 > 0 && cur.block_frame_dur_ns > 0 {
        guard idx_u64 <= (WEBM_MAX_U64 - cur.block_time_ns) / cur.block_frame_dur_ns else {
            return WebmSample { .. }, WebmStatus.Invalid;
        }
        frame_time_ns = cur.block_time_ns + idx_u64 * cur.block_frame_dur_ns;
    }
    let sample = WebmSample {
        data:               WebmSpan { start: cur.frame_data_pos, end: frame_end },
        time_ns:            frame_time_ns,
        block_time_ns:      cur.block_time_ns,
        duration_ns:        cur.block_frame_dur_ns,
        discard_padding_ns: if idx + 1 == cnt { cur.block_discard_ns } else { 0 },
        track_number:       cur.block_track,
        frame_index:        idx,
        frame_count:        cnt,
        lacing:             cur.lacing,
        keyframe:           cur.block_keyframe,
        discardable:        cur.block_discardable,
        invisible:          cur.block_invisible,
    };

    cur.frame_data_pos = frame_end;
    cur.frame_idx += 1;
    if cur.frame_idx >= cur.frame_count {
        cur.in_block = false;
    }
    return sample, WebmStatus.Ok;
}

fn webm_step_clusters(cur: WebmClusterCursor&, src: const u8[:]) -> WebmSample, WebmStatus {
    let seg_limit = if cur.segment_unknown_size || cur.segment_end < 0 {
        src.len
    } else {
        min(cur.segment_end, src.len)
    };

    loop {
        if cur.in_block {
            return webm_emit_block_frame(cur, src);
        }

        if cur.in_cluster {
            let cl_limit = if cur.cluster_unknown_size {
                seg_limit
            } else {
                min(cur.cluster_end, seg_limit)
            };
            if cur.scan_pos >= cl_limit {
                if !cur.cluster_unknown_size && cur.cluster_end > seg_limit {
                    return WebmSample { .. }, WebmStatus.NeedMore;
                }
                cur.in_cluster = false;
                continue;
            }

            let elem, decl_end, st = webm_peek_element_header(src, cur.scan_pos, cl_limit, 4, 8);
            if st == WebmStatus.End {
                if !cur.cluster_unknown_size && cur.cluster_end > seg_limit {
                    return WebmSample { .. }, WebmStatus.NeedMore;
                }
                cur.in_cluster = false;
                continue;
            }
            if !st.ok() {
                return WebmSample { .. }, st;
            }
            if cur.cluster_unknown_size && webm_is_segment_child_element(elem.id) {
                cur.in_cluster = false;
                continue;
            }
            guard !elem.is_unknown_size else {
                return WebmSample { .. }, WebmStatus.Invalid;
            }
            if !cur.cluster_unknown_size && decl_end > cur.cluster_end {
                return WebmSample { .. }, WebmStatus.Invalid;
            }
            guard decl_end <= cl_limit else {
                return WebmSample { .. }, WebmStatus.NeedMore;
            }
            cur.scan_pos = decl_end;

            if elem.id == WEBM_ID_TIMECODE {
                let tc, ok = webm_read_uint(src, elem.payload_start, elem.end);
                guard ok else { return WebmSample { .. }, WebmStatus.Invalid; }
                cur.cluster_timecode = tc;
            } else if elem.id == WEBM_ID_SIMPLE_BLOCK {
                let _, ok = webm_enter_block(cur, src, elem.payload_start, elem.end, true, 0, 0, false);
                guard ok else { return WebmSample { .. }, WebmStatus.Invalid; }
            } else if elem.id == WEBM_ID_BLOCK_GROUP {
                let _, ok = webm_enter_block_group(cur, src, elem);
                guard ok else { return WebmSample { .. }, WebmStatus.Invalid; }
            }
            continue;
        }

        if cur.scan_pos >= seg_limit {
            if !cur.segment_unknown_size && cur.segment_end > src.len {
                return WebmSample { .. }, WebmStatus.NeedMore;
            }
            cur.done = true;
            return WebmSample { .. }, WebmStatus.End;
        }

        let top, decl_end, st_top = webm_peek_element_header(src, cur.scan_pos, seg_limit, 4, 8);
        if st_top == WebmStatus.End {
            if !cur.segment_unknown_size && cur.segment_end > src.len {
                return WebmSample { .. }, WebmStatus.NeedMore;
            }
            cur.done = true;
            return WebmSample { .. }, WebmStatus.End;
        }
        if !st_top.ok() {
            return WebmSample { .. }, st_top;
        }

        if top.id == WEBM_ID_CLUSTER {
            if !top.is_unknown_size && !cur.segment_unknown_size && cur.segment_end >= 0 && decl_end > cur.segment_end {
                return WebmSample { .. }, WebmStatus.Invalid;
            }
            cur.in_cluster = true;
            cur.cluster_unknown_size = top.is_unknown_size;
            cur.cluster_end = if top.is_unknown_size { -1 } else { decl_end };
            cur.cluster_timecode = 0;
            cur.scan_pos = top.payload_start;
            continue;
        }

        if top.is_unknown_size {
            return WebmSample { .. }, WebmStatus.Invalid;
        }
        if !cur.segment_unknown_size && cur.segment_end >= 0 && decl_end > cur.segment_end {
            return WebmSample { .. }, WebmStatus.Invalid;
        }
        guard decl_end <= seg_limit else {
            return WebmSample { .. }, WebmStatus.NeedMore;
        }
        cur.scan_pos = decl_end;
    }
}

// Advances `cur` to the next audio frame in `src`, yielding a zero-copy `WebmSample`
// (`sample.slice(src)`) and timestamp metadata.
// Rolls `cur` back transactionally on `NeedMore` or `Invalid`.
//
// Example:
//   loop {
//       let sample, st = cur.next(webm_bytes);
//       if st == kometa::WebmStatus.End { break; }
//       guard st.ok() else { break; }
//       let pkt = sample.slice(webm_bytes);
//   }
fn next(cur: WebmClusterCursor&, src: const u8[:]) -> WebmSample, WebmStatus {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    if cur.done {
        committed = true;
        return WebmSample { .. }, WebmStatus.End;
    }

    let sample, st = webm_step_clusters(cur, src);
    if st == WebmStatus.Ok || st == WebmStatus.End {
        committed = true;
    }
    return sample, st;
}

// Advances `cur` like `next`, preserving completed-element scan progress across `NeedMore`
// for streaming chunk callers that compact consumed bytes between reads.
fn next_incremental(cur: WebmClusterCursor&, src: const u8[:]) -> WebmSample, WebmStatus {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    if cur.done {
        committed = true;
        return WebmSample { .. }, WebmStatus.End;
    }

    let sample, st = webm_step_clusters(cur, src);
    if st != WebmStatus.Invalid {
        committed = true;
    }
    return sample, st;
}

// ---- Cues Index & Time-Based Seeking ---------------------------------------

fn webm_cue_is_le(src: const u8[:], sp: WebmSpan, target_ticks: u64) -> bool {
    let t, ok = webm_read_uint(src, sp.start, sp.end);
    return ok && t <= target_ticks;
}

fn webm_cue_track_ok(src: const u8[:], start: i64, end: i64, track_number: u64) -> bool, bool {
    let tv, ok = webm_read_uint(src, start, end);
    guard ok else { return true, false; }
    return track_number == 0 || tv == 0 || tv == track_number, true;
}

fn webm_read_pos_i64(src: const u8[:], start: i64, end: i64) -> i64, bool {
    let pv, ok = webm_read_uint(src, start, end);
    guard ok && pv <= WEBM_MAX_I64_U64 else { return 0, false; }
    return pv as! i64, true;
}

fn webm_scan_cues_range(
    src:                const u8[:],
    cues_start:         i64,
    cues_end:           i64,
    segment_data_start: i64,
    track_number:       u64,
    target_ticks:       u64,
    extent_end:         i64,
) -> i64, bool {
    guard cues_start >= 0 && cues_end > cues_start && cues_end <= src.len && segment_data_start >= 0 else {
        return 0, false;
    }

    var best_off: i64 = 0;
    var found = false;
    var p = cues_start;

    while p < cues_end {
        let cp, st_cp = webm_next_element(src, p, cues_end, false, 4, 8);
        guard st_cp.ok() else {
            break;
        }
        if cp.id == WEBM_ID_CUE_POINT {
            var cue_time_sp = WebmSpan { .. };
            var has_time = false;
            var matched_pos: i64 = -1;
            var cpp = cp.payload_start;
            while cpp < cp.end {
                let sub, st_sub = webm_next_element(src, cpp, cp.end, false, 4, 8);
                guard st_sub.ok() else { break; }
                if sub.id == WEBM_ID_CUE_TIME {
                    let _, ok_t = webm_read_uint(src, sub.payload_start, sub.end);
                    if ok_t {
                        cue_time_sp = WebmSpan { start: sub.payload_start, end: sub.end };
                        has_time = true;
                    }
                } else if sub.id == WEBM_ID_CUE_TRACK_POSITIONS {
                    var track_ok: bool = true;
                    var cpos:     i64  = 0;
                    var has_cpos = false;
                    var tp = sub.payload_start;
                    while tp < sub.end {
                        let leaf, st_l = webm_next_element(src, tp, sub.end, false, 4, 8);
                        guard st_l.ok() else { break; }
                        if leaf.id == WEBM_ID_CUE_TRACK {
                            let tok, ok_tv = webm_cue_track_ok(src, leaf.payload_start, leaf.end, track_number);
                            if ok_tv {
                                track_ok = tok;
                            }
                        } else if leaf.id == WEBM_ID_CUE_CLUSTER_POS {
                            let pv, ok_pv = webm_read_pos_i64(src, leaf.payload_start, leaf.end);
                            if ok_pv {
                                cpos = pv;
                                has_cpos = true;
                            }
                        }
                        tp = leaf.end;
                    }
                    if has_cpos && track_ok {
                        if cpos <= (WEBM_MAX_I64_U64 as! i64) - segment_data_start {
                            matched_pos = segment_data_start + cpos;
                        }
                    }
                }
                cpp = sub.end;
            }
            if has_time && matched_pos >= segment_data_start && matched_pos < extent_end {
                if webm_cue_is_le(src, cue_time_sp, target_ticks) {
                    best_off = matched_pos;
                    found = true;
                } else if found {
                    break;
                }
            }
        }
        p = cp.end;
    }

    return best_off, found;
}

fn webm_find_cue_cluster_offset(
    src:          const u8[:],
    info:         const WebmContainerInfo&,
    target_ticks: u64,
) -> i64, bool {
    guard info.has_cues && info.cues_span.len() > 0 else {
        return 0, false;
    }
    let best_off, found = webm_scan_cues_range(
        src,
        info.cues_span.start,
        min(info.cues_span.end, src.len),
        info.segment_data_start,
        info.audio.track_number,
        target_ticks,
        src.len,
    );
    guard found else {
        return 0, false;
    }
    let elem, _, st_cl = webm_peek_element_header(src, best_off, src.len, 4, 8);
    guard st_cl.ok() && elem.id == WEBM_ID_CLUSTER else {
        return 0, false;
    }
    return best_off, true;
}

// Finds the absolute file offset `[segment_data_start, file_size)` of the WebM `Cluster` covering
// `target_ticks` from an isolated `Cues` element or raw `CuePoint` payload buffer.
//
// Example:
//   let cluster_off, ok = kometa::webm_find_cue_cluster_offset_in_file(cues_buf, 1, seg_start, 5000, file_size);
fn webm_find_cue_cluster_offset_in_file(
    cues_src:           const u8[:],
    track_number:       u64,
    segment_data_start: i64,
    target_ticks:       u64,
    file_size:          i64,
) -> i64, bool {
    guard file_size >= 0 && segment_data_start >= 0 && file_size > segment_data_start && cues_src.len > 0 else {
        return 0, false;
    }
    var scan_start: i64 = 0;
    var scan_end = cues_src.len;
    let elem, st = webm_next_element(cues_src, 0, cues_src.len, false, 4, 8);
    if st.ok() && elem.id == WEBM_ID_CUES {
        scan_start = elem.payload_start;
        scan_end = elem.end;
    }
    return webm_scan_cues_range(
        cues_src,
        scan_start,
        scan_end,
        segment_data_start,
        track_number,
        target_ticks,
        file_size,
    );
}

struct WebmSeekBest {
    cur:     WebmClusterCursor = WebmClusterCursor { .. },
    time_ns: u64               = 0,
    has:     bool              = false,
}

fn webm_seek_step_best(sample_ns: u64, target_ns: u64, best: WebmSeekBest&) -> i64 {
    if sample_ns <= target_ns {
        if !best.has || sample_ns > best.time_ns {
            best.time_ns = sample_ns;
            best.has = true;
            return 1;
        }
        return 0;
    }
    return -1;
}

// Seeks `cur` to the WebM audio frame covering `target_ns` (using `Cues` index when
// present, followed by block-level scanning inside the target `Cluster`).
// Rolls `cur` back on error.
//
// Example:
//   assert(kometa::webm_seek_time_ns(cur, webm_bytes, info, 25_000_000));
//   let sample, st = cur.next(webm_bytes);
fn webm_seek_time_ns(
    cur:       WebmClusterCursor&,
    src:       const u8[:],
    info:      const WebmContainerInfo&,
    target_ns: u64,
) -> bool {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    var work, ok_open = webm_open_clusters(src, info);
    guard ok_open else {
        return false;
    }

    if info.duration_ns > 0 && target_ns >= info.duration_ns {
        work.done = true;
        cur = work;
        committed = true;
        return true;
    }

    let scale_ns = work.timecode_scale_ns;
    let target_ticks = if scale_ns > 0 { target_ns / scale_ns } else { 0 };
    let cue_off, has_cue = webm_find_cue_cluster_offset(src, info, target_ticks);
    if has_cue {
        work.scan_pos = cue_off;
    }

    if target_ns == 0 && (!has_cue || cue_off == info.first_cluster_offset) {
        cur = work;
        committed = true;
        return true;
    }

    var best = WebmSeekBest { cur: work, .. };
    var prev_cur = work;

    loop {
        prev_cur = work;
        let sample, st = webm_step_clusters(work, src);
        if st == WebmStatus.End {
            if best.has {
                cur = best.cur;
            } else {
                cur = work;
            }
            committed = true;
            return true;
        }
        guard st.ok() else {
            if st == WebmStatus.NeedMore && best.has {
                cur = best.cur;
                committed = true;
                return true;
            }
            return false;
        }
        let act = webm_seek_step_best(sample.time_ns, target_ns, best);
        if act > 0 {
            best.cur = prev_cur;
        } else if act < 0 {
            if best.has {
                cur = best.cur;
            } else {
                cur = prev_cur;
            }
            committed = true;
            return true;
        }
    }
}

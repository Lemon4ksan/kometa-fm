// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation ISO BMFF (MP4 / M4A / fragmented MP4 for HLS)
// audio demuxer, AudioSpecificConfig extractor, and sample-span cursor.
namespace kometa;

import std;

// ISO BMFF box and header sizes.
const MP4_BOX_HEADER_SIZE:       i64 = 8;
const MP4_LARGE_BOX_HEADER_SIZE: i64 = 16;
const MP4_UUID_EXT_SIZE:         i64 = 16;
const MP4_FULLBOX_HEADER_SIZE:   i64 = 4;
const MP4_MAX_ASC_BYTES:         i64 = 64;
const MP4_MAX_OPUS_HEAD_BYTES:   i64 = 64;
const MP4_MAX_TREX_ENTRIES:      i64 = 8;
const MP4_MAX_I64_U64:           u64 = 9_223_372_036_854_775_807;
const MP4_MAX_U64:               u64 = 0xFFFF_FFFF_FFFF_FFFF;
const MP4_USEC_PER_SEC:          u64 = 1_000_000;

// FourCC box type constants (big-endian u32).
const MP4_BOX_FTYP:    u32 = 0x66747970; // "ftyp"
const MP4_BOX_STYP:    u32 = 0x73747970; // "styp"
const MP4_BOX_MOOV:    u32 = 0x6D6F6F76; // "moov"
const MP4_BOX_MVHD:    u32 = 0x6D766864; // "mvhd"
const MP4_BOX_TRAK:    u32 = 0x7472616B; // "trak"
const MP4_BOX_TKHD:    u32 = 0x746B6864; // "tkhd"
const MP4_BOX_MDIA:    u32 = 0x6D646961; // "mdia"
const MP4_BOX_MDHD:    u32 = 0x6D646864; // "mdhd"
const MP4_BOX_HDLR:    u32 = 0x68646C72; // "hdlr"
const MP4_BOX_MINF:    u32 = 0x6D696E66; // "minf"
const MP4_BOX_STBL:    u32 = 0x7374626C; // "stbl"
const MP4_BOX_STSD:    u32 = 0x73747364; // "stsd"
const MP4_BOX_MP4A:    u32 = 0x6D703461; // "mp4a"
const MP4_BOX_OPUS:    u32 = 0x4F707573; // "Opus"
const MP4_BOX_DOPS:    u32 = 0x644F7073; // "dOps"
const MP4_BOX_FLAC:    u32 = 0x664C6143; // "fLaC"
const MP4_BOX_DFLA:    u32 = 0x64664C61; // "dfLa"
const MP4_BOX_DOT_MP3: u32 = 0x2E6D7033; // ".mp3"
const MP4_BOX_BTRT:    u32 = 0x62747274; // "btrt"
const MP4_BOX_WAVE:    u32 = 0x77617665; // "wave"
const MP4_BOX_ESDS:    u32 = 0x65736473; // "esds"
const MP4_BOX_STTS:    u32 = 0x73747473; // "stts"
const MP4_BOX_STSC:    u32 = 0x73747363; // "stsc"
const MP4_BOX_STSZ:    u32 = 0x7374737A; // "stsz"
const MP4_BOX_STZ2:    u32 = 0x73747A32; // "stz2"
const MP4_BOX_STCO:    u32 = 0x7374636F; // "stco"
const MP4_BOX_CO64:    u32 = 0x636F3634; // "co64"
const MP4_BOX_MVEX:    u32 = 0x6D766578; // "mvex"
const MP4_BOX_TREX:    u32 = 0x74726578; // "trex"
const MP4_BOX_MOOF:    u32 = 0x6D6F6F66; // "moof"
const MP4_BOX_MFHD:    u32 = 0x6D666864; // "mfhd"
const MP4_BOX_TRAF:    u32 = 0x74726166; // "traf"
const MP4_BOX_TFHD:    u32 = 0x74666864; // "tfhd"
const MP4_BOX_TFDT:    u32 = 0x74666474; // "tfdt"
const MP4_BOX_TRUN:    u32 = 0x7472756E; // "trun"
const MP4_BOX_MDAT:    u32 = 0x6D646174; // "mdat"
const MP4_BOX_FREE:    u32 = 0x66726565; // "free"
const MP4_BOX_SKIP:    u32 = 0x736B6970; // "skip"
const MP4_BOX_UDTA:    u32 = 0x75647461; // "udta"
const MP4_BOX_META:    u32 = 0x6D657461; // "meta"
const MP4_BOX_SIDX:    u32 = 0x73696478; // "sidx"
const MP4_BOX_UUID:    u32 = 0x75756964; // "uuid"

// Handler and common major/compatible brand constants.
const MP4_HANDLER_SOUN: u32 = 0x736F756E; // "soun"
const MP4_BRAND_ISOM:   u32 = 0x69736F6D; // "isom"
const MP4_BRAND_ISO2:   u32 = 0x69736F32; // "iso2"
const MP4_BRAND_ISO5:   u32 = 0x69736F35; // "iso5"
const MP4_BRAND_ISO6:   u32 = 0x69736F36; // "iso6"
const MP4_BRAND_MP41:   u32 = 0x6D703431; // "mp41"
const MP4_BRAND_MP42:   u32 = 0x6D703432; // "mp42"
const MP4_BRAND_M4A:    u32 = 0x4D344120; // "M4A "
const MP4_BRAND_M4B:    u32 = 0x4D344220; // "M4B "
const MP4_BRAND_QT:     u32 = 0x71742020; // "qt  "
const MP4_BRAND_DASH:   u32 = 0x64617368; // "dash"
const MP4_BRAND_MSDH:   u32 = 0x6D736468; // "msdh"
const MP4_BRAND_CMFC:   u32 = 0x636D6663; // "cmfc"

// `esds` descriptor tags and MPEG objectTypeIndication values.
const MP4_ESDS_TAG_ES_DESCR:     u8 = 0x03;
const MP4_ESDS_TAG_DECODER_CFG:  u8 = 0x04;
const MP4_ESDS_TAG_DEC_SPEC_INF: u8 = 0x05;

const MP4_ESDS_FLAG_STREAM_DEP: u8 = 0x80;
const MP4_ESDS_FLAG_URL:        u8 = 0x40;
const MP4_ESDS_FLAG_OCR:        u8 = 0x20;

const MP4_OTI_MPEG4_AUDIO:    u8 = 0x40;
const MP4_OTI_MPEG2_AAC_MAIN: u8 = 0x66;
const MP4_OTI_MPEG2_AAC_LC:   u8 = 0x67;
const MP4_OTI_MPEG2_AAC_SSR:  u8 = 0x68;
const MP4_OTI_MPEG2_AUDIO:    u8 = 0x69;
const MP4_OTI_MPEG1_AUDIO:    u8 = 0x6B;

// `tfhd` flags (ISO/IEC 14496-12 Section 8.8.7).
const MP4_TFHD_BASE_DATA_OFFSET:     u32 = 0x000001;
const MP4_TFHD_SAMPLE_DESC_INDEX:    u32 = 0x000002;
const MP4_TFHD_DEFAULT_DURATION:     u32 = 0x000008;
const MP4_TFHD_DEFAULT_SIZE:         u32 = 0x000010;
const MP4_TFHD_DEFAULT_FLAGS:        u32 = 0x000020;
const MP4_TFHD_DURATION_IS_EMPTY:    u32 = 0x010000;
const MP4_TFHD_DEFAULT_BASE_IS_MOOF: u32 = 0x020000;

// `trun` flags (ISO/IEC 14496-12 Section 8.8.8).
const MP4_TRUN_DATA_OFFSET:        u32 = 0x000001;
const MP4_TRUN_FIRST_SAMPLE_FLAGS: u32 = 0x000004;
const MP4_TRUN_SAMPLE_DURATION:    u32 = 0x000100;
const MP4_TRUN_SAMPLE_SIZE:        u32 = 0x000200;
const MP4_TRUN_SAMPLE_FLAGS:       u32 = 0x000400;
const MP4_TRUN_SAMPLE_CTO:         u32 = 0x000800;

// AudioSampleEntry fixed payload sizes by version.
const MP4_AUDIO_ENTRY_V0_LEN: i64 = 28;
const MP4_AUDIO_ENTRY_V1_LEN: i64 = 44;
const MP4_AUDIO_ENTRY_V2_LEN: i64 = 64;

// ISO/IEC 14496-3 sampling frequency index table (entries 0..12 valid).
const MP4_ASC_SAMPLE_RATES: u32[16] = [
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
    16000, 12000, 11025, 8000, 7350, 0, 0, 0,
];

// ISO/IEC 14496-3 channel configuration lookup (0 = PCE-defined, 7 = 7.1 -> 8 ch).
const MP4_ASC_CHANNEL_COUNTS: u8[8] = [0, 1, 2, 3, 4, 5, 6, 8];

// Byte span `[start, end)` inside the source MP4 buffer.
struct Mp4Span {
    start: i64 = 0,
    end:   i64 = 0,
}

// Outcome status for MP4 box, container, and sample cursor operations.
enum Mp4Status {
    Ok,
    End,
    NeedMore,
    Invalid,
}

// Parsed ISO BMFF box header and payload bounds.
struct Mp4Box {
    box_type:      u32  = 0,
    offset:        i64  = 0,
    payload_start: i64  = 0,
    end:           i64  = 0,
    is_large:      bool = false,
    has_uuid:      bool = false,
}

// `ftyp` or `styp` box metadata and compatible-brands range.
struct Mp4FtypInfo {
    major_brand:   u32  = 0,
    minor_version: u32  = 0,
    brands_start:  i64  = 0,
    brands_end:    i64  = 0,
    is_segment:    bool = false,
    valid:         bool = false,
}

// Identified audio codec carried by an ISO BMFF sound track.
enum Mp4AudioCodec {
    Unknown,
    Aac,
    Opus,
    Flac,
    Mp3,
}

// Location outcome produced by `mp4_probe_moov_location` for progressive / Range streaming.
enum Mp4MoovLocation {
    Unknown,
    Found,
    AfterMdat,
    MoovTruncated,
    NeedMore,
    Invalid,
}

// `moov` / `mdat` layout probe result guiding Range requests when `mdat` precedes `moov`.
struct Mp4MoovProbe {
    location:           Mp4MoovLocation = Mp4MoovLocation.Unknown,
    moov_offset:        i64             = -1,
    moov_size:          i64             = 0,
    mdat_offset:        i64             = -1,
    mdat_size:          i64             = 0,
    hint_offset:        i64             = 0,
    hint_size:          i64             = 0,
    mdat_precedes_moov: bool            = false,
}

// Parsed MPEG-4 AudioSpecificConfig plus raw `DecoderSpecificInfo` bytes.
struct Mp4AudioSpecificConfig {
    object_type:         u8       = 0,
    sampling_freq_index: u8       = 0,
    sample_rate:         u32      = 0,
    channel_config:      u8       = 0,
    channels:            u8       = 0,
    frame_length_flag:   u8       = 0,
    raw_bytes:           u8[..64] = [],
    valid:               bool     = false,
}

// Parsed ISO BMFF `dOps` box plus synthesized RFC 7845 `OpusHead` bytes.
struct Mp4OpusConfig {
    version:           u8       = 0,
    channels:          u8       = 0,
    pre_skip:          u16      = 0,
    input_sample_rate: u32      = 0,
    output_gain_q8:    i16      = 0,
    mapping_family:    u8       = 0,
    stream_count:      u8       = 0,
    coupled_count:     u8       = 0,
    opus_head_bytes:   u8[..64] = [],
    valid:             bool     = false,
}

// Parsed ISO BMFF `dfLa` box exposing the 34-byte FLAC `STREAMINFO` span.
struct Mp4FlacConfig {
    min_block_size:  u16     = 0,
    max_block_size:  u16     = 0,
    sample_rate:     u32     = 0,
    channels:        u8      = 0,
    bits_per_sample: u8      = 0,
    total_samples:   u64     = 0,
    streaminfo_span: Mp4Span = Mp4Span { .. },
    valid:           bool    = false,
}

// Audio track metadata, codec configs (`asc`/`dops`/`flac`), `stbl` spans, and optional `mvex/trex` defaults.
struct Mp4AudioTrack {
    track_id:               u32                    = 0,
    timescale:              u32                    = 0,
    duration:               u64                    = 0,
    codec:                  Mp4AudioCodec          = Mp4AudioCodec.Unknown,
    sample_entry_type:      u32                    = 0,
    object_type_indication: u8                     = 0,
    channels:               u8                     = 0,
    sample_rate:            u32                    = 0,
    avg_bitrate:            u32                    = 0,
    max_bitrate:            u32                    = 0,
    asc:                    Mp4AudioSpecificConfig = Mp4AudioSpecificConfig { .. },
    dops:                   Mp4OpusConfig          = Mp4OpusConfig { .. },
    flac:                   Mp4FlacConfig          = Mp4FlacConfig { .. },
    stts_entries:           Mp4Span                = Mp4Span { .. },
    stts_count:             u32                    = 0,
    stsc_entries:           Mp4Span                = Mp4Span { .. },
    stsc_count:             u32                    = 0,
    stsz_entries:           Mp4Span                = Mp4Span { .. },
    stsz_constant_size:     u32                    = 0,
    stsz_sample_count:      u32                    = 0,
    stsz_field_size:        u8                     = 32,
    stco_entries:           Mp4Span                = Mp4Span { .. },
    stco_count:             u32                    = 0,
    stco_is_64:             bool                   = false,
    trex_default_desc_idx:  u32                    = 1,
    trex_default_duration:  u32                    = 0,
    trex_default_size:      u32                    = 0,
    trex_default_flags:     u32                    = 0,
    has_trex:               bool                   = false,
    is_fragmented:          bool                   = false,
    found:                  bool                   = false,
}

// Top-level summary produced by `mp4_parse`.
struct Mp4ContainerInfo {
    ftyp:            Mp4FtypInfo   = Mp4FtypInfo { .. },
    movie_timescale: u32           = 0,
    movie_duration:  u64           = 0,
    audio:           Mp4AudioTrack = Mp4AudioTrack { .. },
    has_moov:        bool          = false,
    has_moof:        bool          = false,
    has_mdat:        bool          = false,
    mdat_span:       Mp4Span       = Mp4Span { .. },
    moov_end:        i64           = 0,
}

// Single demuxed audio sample span and timing metadata.
struct Mp4Sample {
    data:       Mp4Span = Mp4Span { .. },
    dts:        u64     = 0,
    duration:   u32     = 0,
    pts_offset: i32     = 0,
    sample_idx: u32     = 0,
    desc_index: u32     = 1,
    flags:      u32     = 0,
}

// Cursor iteration mode across `stbl` tables or `moof`/`traf`/`trun` fragments.
enum Mp4CursorKind {
    None,
    Table,
    Fragment,
}

// Zero-allocation cursor yielding `Mp4Sample` spans in `src`.
struct Mp4SampleCursor {
    kind:             Mp4CursorKind = Mp4CursorKind.None,
    done:             bool          = false,
    track_id:         u32           = 0,
    timescale:        u32           = 0,
    sample_idx:       u32           = 0,
    dts:              u64           = 0,
    stts_entries:     Mp4Span       = Mp4Span { .. },
    stts_count:       u32           = 0,
    stts_idx:         u32           = 0,
    stts_rem:         u32           = 0,
    stts_delta:       u32           = 0,
    stsc_entries:     Mp4Span       = Mp4Span { .. },
    stsc_count:       u32           = 0,
    stsc_idx:         u32           = 0,
    stsc_chunk_rem:   u32           = 0,
    stsc_next_chunk:  u32           = 0,
    stsc_samples_pc:  u32           = 0,
    stsc_desc_idx:    u32           = 1,
    stsz_entries:     Mp4Span       = Mp4Span { .. },
    stsz_const_size:  u32           = 0,
    stsz_count:       u32           = 0,
    stsz_field_size:  u8            = 32,
    stco_entries:     Mp4Span       = Mp4Span { .. },
    stco_count:       u32           = 0,
    stco_is_64:       bool          = false,
    chunk_idx:        u32           = 0,
    cur_byte_offset:  i64           = 0,
    moof_scan_pos:    i64           = 0,
    cur_moof_start:   i64           = 0,
    cur_moof_end:     i64           = 0,
    traf_scan_pos:    i64           = 0,
    cur_traf_end:     i64           = 0,
    trun_scan_pos:    i64           = 0,
    in_moof:          bool          = false,
    in_traf:          bool          = false,
    in_trun:          bool          = false,
    base_data_offset: i64           = 0,
    data_cursor_off:  i64           = 0,
    trex_def_desc:    u32           = 1,
    trex_def_dur:     u32           = 0,
    trex_def_size:    u32           = 0,
    trex_def_flags:   u32           = 0,
    tfhd_desc_idx:    u32           = 1,
    tfhd_def_dur:     u32           = 0,
    tfhd_def_size:    u32           = 0,
    tfhd_def_flags:   u32           = 0,
    trun_entries:     Mp4Span       = Mp4Span { .. },
    trun_flags:       u32           = 0,
    trun_version:     u8            = 0,
    trun_first_flags: u32           = 0,
    trun_idx:         u32           = 0,
    trun_count:       u32           = 0,
    trun_stride:      i64           = 0,
}

// Internal `mvex/trex` default record.
struct Mp4Trex {
    track_id:         u32 = 0,
    default_desc_idx: u32 = 1,
    default_duration: u32 = 0,
    default_size:     u32 = 0,
    default_flags:    u32 = 0,
}

// Internal `traf/tfhd` parsed header.
struct Mp4Tfhd {
    track_id:         u32  = 0,
    flags:            u32  = 0,
    base_data_offset: i64  = 0,
    has_base_offset:  bool = false,
    desc_idx:         u32  = 1,
    has_desc_idx:     bool = false,
    default_duration: u32  = 0,
    has_def_dur:      bool = false,
    default_size:     u32  = 0,
    has_def_size:     bool = false,
    default_flags:    u32  = 0,
    has_def_flags:    bool = false,
}

// Returns true when `st` is `Mp4Status.Ok`.
inline fn ok(st: Mp4Status) -> bool {
    return st == Mp4Status.Ok;
}

// Clamps `sp` to `src` bounds and returns the zero-copy byte slice.
checkfree inline fn slice(sp: Mp4Span, src: const u8[:]) -> const u8[:] {
    let n = src.len;
    let lo = clamp(sp.start, 0, n);
    let hi = clamp(sp.end, lo, n);
    guard lo >= 0 && lo <= hi && hi <= n else {
        return src[0..0];
    }
    return src[lo..hi];
}

// Returns the byte length of `sp`.
inline fn len(sp: Mp4Span) -> i64 {
    if sp.end <= sp.start {
        return 0;
    }
    return sp.end - sp.start;
}

// Returns the payload byte span of `box`.
inline fn payload_span(box: Mp4Box) -> Mp4Span {
    return Mp4Span { start: box.payload_start, end: box.end };
}

// Returns a zero-copy slice of `box`'s payload inside `src`.
inline fn payload(box: Mp4Box, src: const u8[:]) -> const u8[:] {
    return box.payload_span().slice(src);
}

// Returns a zero-copy slice of the raw `AudioSpecificConfig` bytes.
fn bytes(asc: const Mp4AudioSpecificConfig&) -> const u8[:] {
    return asc.raw_bytes[..];
}

// Returns a zero-copy slice of the synthesized RFC 7845 `OpusHead` bytes from `dOps`.
fn bytes(dops: const Mp4OpusConfig&) -> const u8[:] {
    return dops.opus_head_bytes[..];
}

// Returns a zero-copy slice of the track's raw `AudioSpecificConfig` bytes.
fn asc_bytes(track: const Mp4AudioTrack&) -> const u8[:] {
    return track.asc.raw_bytes[..];
}

// Returns a zero-copy slice of the synthesized RFC 7845 `OpusHead` bytes (`empty` if not Opus).
fn opus_head_bytes(track: const Mp4AudioTrack&) -> const u8[:] {
    return track.dops.opus_head_bytes[..];
}

// Returns a zero-copy slice of the 34-byte FLAC `STREAMINFO` inside `src` (`empty` if not FLAC).
fn flac_streaminfo(track: const Mp4AudioTrack&, src: const u8[:]) -> const u8[:] {
    return track.flac.streaminfo_span.slice(src);
}

// Returns true when `track` is an `mp4a` AAC track with a valid `AudioSpecificConfig`.
fn is_aac(track: const Mp4AudioTrack&) -> bool {
    guard track.found && track.sample_entry_type == MP4_BOX_MP4A && track.asc.valid else {
        return false;
    }
    let oti = track.object_type_indication;
    return oti == MP4_OTI_MPEG4_AUDIO
        || oti == MP4_OTI_MPEG2_AAC_MAIN
        || oti == MP4_OTI_MPEG2_AAC_LC
        || oti == MP4_OTI_MPEG2_AAC_SSR;
}

// Returns a zero-copy slice of `sample`'s encoded audio payload inside `src`.
inline fn slice(sample: Mp4Sample, src: const u8[:]) -> const u8[:] {
    return sample.data.slice(src);
}

// Converts `sample.dts` into microseconds using `timescale`.
inline fn time_us(sample: Mp4Sample, timescale: u32) -> u64 {
    guard timescale > 0 else {
        return 0;
    }
    let ts: u64 = timescale;
    let q = sample.dts / ts;
    let r = sample.dts % ts;
    return q * MP4_USEC_PER_SEC + (r * MP4_USEC_PER_SEC) / ts;
}

// Converts a 4-byte ASCII tag into a big-endian FourCC `u32`, or `0` if `tag.len != 4`.
checkfree fn mp4_fourcc(tag: const u8[:]) -> u32 {
    guard tag.len == 4 else {
        return 0;
    }
    let b0: u32 = tag[0];
    let b1: u32 = tag[1];
    let b2: u32 = tag[2];
    let b3: u32 = tag[3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

checkfree fn mp4_read_be_u16(buf: const u8[:], off: i64) -> u16 {
    guard off >= 0 && off <= buf.len - 2 else {
        return 0;
    }
    let b0: u16 = buf[off];
    let b1: u16 = buf[off + 1];
    return (b0 << 8) | b1;
}

checkfree fn mp4_read_be_u32(buf: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= buf.len - 4 else {
        return 0;
    }
    let b0: u32 = buf[off];
    let b1: u32 = buf[off + 1];
    let b2: u32 = buf[off + 2];
    let b3: u32 = buf[off + 3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

checkfree fn mp4_read_be_i32(buf: const u8[:], off: i64) -> i32 {
    let raw = mp4_read_be_u32(buf, off);
    return raw as! i32;
}

checkfree fn mp4_read_be_u64(buf: const u8[:], off: i64) -> u64 {
    guard off >= 0 && off <= buf.len - 8 else {
        return 0;
    }
    let b0: u64 = buf[off];
    let b1: u64 = buf[off + 1];
    let b2: u64 = buf[off + 2];
    let b3: u64 = buf[off + 3];
    let b4: u64 = buf[off + 4];
    let b5: u64 = buf[off + 5];
    let b6: u64 = buf[off + 6];
    let b7: u64 = buf[off + 7];
    return (b0 << 56)
        | (b1 << 48)
        | (b2 << 40)
        | (b3 << 32)
        | (b4 << 24)
        | (b5 << 16)
        | (b6 << 8)
        | b7;
}

// Decodes a positive integer IEEE 754 `f64` from big-endian bytes without `libm`.
fn mp4_decode_f64_u32(buf: const u8[:], off: i64) -> u32 {
    let bits = mp4_read_be_u64(buf, off);
    let sign = bits >> 63;
    let exp_raw: i64 = ((bits >> 52) & 0x7FF) as! i64;
    let exp = exp_raw - 1023;
    guard sign == 0 && exp >= 0 && exp <= 31 else {
        return 0;
    }
    let mant:  u64 = (1 << 52) | (bits & 0x000F_FFFF_FFFF_FFFF);
    let shift: u64 = (52 - exp) as! u64;
    return (mant >> shift) as! u32;
}

fn mp4_peek_box_header(
    buf:           const u8[:],
    pos:           i64,
    container_end: i64,
    is_top_level:  bool,
) -> Mp4Box, i64, bool, Mp4Status {
    let trunc_st = if is_top_level { Mp4Status.NeedMore } else { Mp4Status.Invalid };
    guard pos >= 0 && container_end >= pos && container_end <= buf.len else {
        return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
    }
    if pos == container_end {
        return Mp4Box { .. }, 0, false, Mp4Status.End;
    }
    let avail = container_end - pos;
    guard avail >= MP4_BOX_HEADER_SIZE else {
        return Mp4Box { .. }, 0, false, trunc_st;
    }

    let size32 = mp4_read_be_u32(buf, pos);
    let box_type = mp4_read_be_u32(buf, pos + 4);
    guard box_type != 0 else {
        return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
    }

    var header_size = MP4_BOX_HEADER_SIZE;
    var box_size: i64 = 0;
    var is_large = false;
    var is_eof_sized = false;

    if size32 == 1 {
        is_large = true;
        header_size = MP4_LARGE_BOX_HEADER_SIZE;
        guard avail >= MP4_LARGE_BOX_HEADER_SIZE else {
            return Mp4Box { .. }, 0, false, trunc_st;
        }
        let large = mp4_read_be_u64(buf, pos + MP4_BOX_HEADER_SIZE);
        guard large >= (MP4_LARGE_BOX_HEADER_SIZE as! u64) && large <= MP4_MAX_I64_U64 else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        box_size = large as! i64;
    } else if size32 == 0 {
        guard is_top_level else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        is_eof_sized = true;
        box_size = avail;
    } else {
        let s64: i64 = size32;
        guard s64 >= MP4_BOX_HEADER_SIZE else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        box_size = s64;
    }

    var has_uuid = false;
    if box_type == MP4_BOX_UUID {
        has_uuid = true;
        guard box_size >= header_size + MP4_UUID_EXT_SIZE else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        header_size += MP4_UUID_EXT_SIZE;
    }

    let clamped_end = if box_size <= avail { pos + box_size } else { container_end };
    return Mp4Box {
        box_type:      box_type,
        offset:        pos,
        payload_start: pos + header_size,
        end:           clamped_end,
        is_large:      is_large,
        has_uuid:      has_uuid,
    }, box_size, is_eof_sized, Mp4Status.Ok;
}

// Parses a single ISO BMFF box header at `pos`, bounded by `container_end`.
// When `is_top_level` is true, truncated boxes return `NeedMore` and `size == 0`
// extends to `container_end`; inside bounded parent boxes, truncation or
// overflow returns `Invalid`.
//
// Example:
//   let box, st = kometa::mp4_next_box(buf, 0, buf.len, true);
//   if st.ok() && box.box_type == kometa::MP4_BOX_FTYP { ... }
fn mp4_next_box(buf: const u8[:], pos: i64, container_end: i64, is_top_level: bool) -> Mp4Box, Mp4Status {
    let box, box_size, _, st = mp4_peek_box_header(buf, pos, container_end, is_top_level);
    if !st.ok() {
        return Mp4Box { .. }, st;
    }
    let avail = container_end - pos;
    guard box_size <= avail else {
        let trunc_st = if is_top_level { Mp4Status.NeedMore } else { Mp4Status.Invalid };
        return Mp4Box { .. }, trunc_st;
    }
    return box, Mp4Status.Ok;
}

// Parses an `ftyp` or `styp` box payload into `Mp4FtypInfo`.
//
// Example:
//   let ftyp, ok = kometa::mp4_parse_ftyp_box(src, box);
//   // ok == true, ftyp.major_brand == kometa::MP4_BRAND_M4A
fn mp4_parse_ftyp_box(src: const u8[:], box: Mp4Box) -> Mp4FtypInfo, bool {
    let is_seg = box.box_type == MP4_BOX_STYP;
    guard box.box_type == MP4_BOX_FTYP || is_seg else {
        return Mp4FtypInfo { .. }, false;
    }
    let payload_len = box.end - box.payload_start;
    guard payload_len >= 8 && (payload_len - 8) % 4 == 0 else {
        return Mp4FtypInfo { .. }, false;
    }
    return Mp4FtypInfo {
        major_brand:   mp4_read_be_u32(src, box.payload_start),
        minor_version: mp4_read_be_u32(src, box.payload_start + 4),
        brands_start:  box.payload_start + 8,
        brands_end:    box.end,
        is_segment:    is_seg,
        valid:         true,
    }, true;
}

// Returns true when `brand` matches `ftyp.major_brand` or any compatible brand.
checkfree fn has_brand(ftyp: Mp4FtypInfo, src: const u8[:], brand: u32) -> bool {
    guard ftyp.valid else {
        return false;
    }
    if ftyp.major_brand == brand {
        return true;
    }
    guard ftyp.brands_start >= 0 && ftyp.brands_end >= ftyp.brands_start && ftyp.brands_end <= src.len else {
        return false;
    }
    let count = (ftyp.brands_end - ftyp.brands_start) / 4;
    var off = ftyp.brands_start;
    for i in 0..count {
        if mp4_read_be_u32(src, off) == brand {
            return true;
        }
        off += 4;
    }
    return false;
}

// Probes leading bytes to detect an ISO BMFF container or fMP4 segment (`ftyp`/`styp`/`moov`/`moof`).
//
// Example:
//   if kometa::mp4_probe(chunk) { ... }
fn mp4_probe(src: const u8[:]) -> bool {
    let box, st = mp4_next_box(src, 0, src.len, true);
    if !st.ok() {
        return false;
    }
    if box.box_type == MP4_BOX_FTYP || box.box_type == MP4_BOX_STYP {
        let _, ok = mp4_parse_ftyp_box(src, box);
        return ok;
    }
    return box.box_type == MP4_BOX_MOOV
        || box.box_type == MP4_BOX_MOOF
        || box.box_type == MP4_BOX_SIDX;
}

// Probes top-level ISO BMFF boxes in a prefix `src` to locate `moov` or report
// the byte offset/size hint for HTTP Range requests when `mdat` precedes `moov`.
//
// Example:
//   let probe = kometa::mp4_probe_moov_location(prefix_bytes);
//   if probe.location == kometa::Mp4MoovLocation.AfterMdat {
//       // fetch Range starting at probe.hint_offset
//   }
fn mp4_probe_moov_location(src: const u8[:]) -> Mp4MoovProbe {
    guard src.len > 0 else {
        return Mp4MoovProbe { location: Mp4MoovLocation.NeedMore, .. };
    }
    var pos: i64 = 0;
    var has_mdat = false;
    var mdat_off: i64 = -1;
    var mdat_sz:  i64 = 0;

    while pos < src.len {
        let box, box_size, is_eof_sized, st = mp4_peek_box_header(src, pos, src.len, true);
        if st == Mp4Status.End {
            break;
        }
        if st == Mp4Status.NeedMore {
            if has_mdat {
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.AfterMdat,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos,
                    mdat_precedes_moov: true,
                    ..
                };
            }
            return Mp4MoovProbe { location: Mp4MoovLocation.NeedMore, hint_offset: pos, .. };
        }
        if !st.ok() {
            return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
        }

        if box.box_type == MP4_BOX_MOOV {
            if !is_eof_sized && box_size > src.len - pos {
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.MoovTruncated,
                    moov_offset:        pos,
                    moov_size:          box_size,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos,
                    hint_size:          box_size,
                    mdat_precedes_moov: has_mdat,
                };
            }
            return Mp4MoovProbe {
                location:           Mp4MoovLocation.Found,
                moov_offset:        pos,
                moov_size:          box_size,
                mdat_offset:        mdat_off,
                mdat_size:          mdat_sz,
                hint_offset:        pos,
                hint_size:          box_size,
                mdat_precedes_moov: has_mdat,
            };
        }

        if box.box_type == MP4_BOX_MDAT {
            has_mdat = true;
            mdat_off = pos;
            mdat_sz = box_size;
            if is_eof_sized {
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.Invalid,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    mdat_precedes_moov: true,
                    ..
                };
            }
            if box_size > src.len - pos {
                guard pos <= (MP4_MAX_I64_U64 as! i64) - box_size else {
                    return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
                }
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.AfterMdat,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos + box_size,
                    hint_size:          0,
                    mdat_precedes_moov: true,
                    ..
                };
            }
        } else {
            if is_eof_sized {
                return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
            }
            if box_size > src.len - pos {
                guard pos <= (MP4_MAX_I64_U64 as! i64) - box_size else {
                    return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
                }
                return Mp4MoovProbe {
                    location:           if has_mdat { Mp4MoovLocation.AfterMdat } else { Mp4MoovLocation.NeedMore },
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos + box_size,
                    hint_size:          0,
                    mdat_precedes_moov: has_mdat,
                    ..
                };
            }
        }

        pos += box_size;
    }

    if has_mdat {
        return Mp4MoovProbe {
            location:           Mp4MoovLocation.AfterMdat,
            mdat_offset:        mdat_off,
            mdat_size:          mdat_sz,
            hint_offset:        pos,
            hint_size:          0,
            mdat_precedes_moov: true,
            ..
        };
    }
    return Mp4MoovProbe { location: Mp4MoovLocation.NeedMore, hint_offset: pos, .. };
}

// Reads `n` MSB-first bits (0..32) from `raw` starting at `bit_pos`.
checkfree fn mp4_asc_read_bits(raw: const u8[:], bit_pos: i64&, n: i64) -> u32, bool {
    guard n >= 0 && n <= 32 else {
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

fn mp4_asc_read_aot(raw: const u8[:], bit_pos: i64&) -> u8, bool {
    let aot, ok = mp4_asc_read_bits(raw, bit_pos, 5);
    guard ok else {
        return 0, false;
    }
    if aot == 31 {
        let ext, ext_ok = mp4_asc_read_bits(raw, bit_pos, 6);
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

fn mp4_asc_read_freq(raw: const u8[:], bit_pos: i64&) -> u8, u32, bool {
    let idx_u32, ok = mp4_asc_read_bits(raw, bit_pos, 4);
    guard ok else {
        return 0, 0, false;
    }
    let idx: u8 = idx_u32 as! u8;
    if idx == 15 {
        let hz, hz_ok = mp4_asc_read_bits(raw, bit_pos, 24);
        guard hz_ok && hz > 0 else {
            return 0, 0, false;
        }
        return idx, hz, true;
    }
    guard idx < 13 else {
        return 0, 0, false;
    }
    let idx_i64: i64 = idx;
    let sr = MP4_ASC_SAMPLE_RATES[idx_i64 % 16];
    guard sr > 0 else {
        return 0, 0, false;
    }
    return idx, sr, true;
}

// Parses a raw MPEG-4 `AudioSpecificConfig` (ISO/IEC 14496-3) into `Mp4AudioSpecificConfig`.
//
// Example:
//   let asc_raw: u8[2] = [0x12, 0x10];
//   let asc, ok = kometa::mp4_parse_asc(asc_raw);
//   // ok == true, asc.object_type == 2, asc.sample_rate == 44100, asc.channels == 2
fn mp4_parse_asc(raw: const u8[:]) -> Mp4AudioSpecificConfig, bool {
    guard raw.len >= 2 && raw.len <= MP4_MAX_ASC_BYTES else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    var bit_pos: i64 = 0;
    let aot, ok_aot = mp4_asc_read_aot(raw, bit_pos);
    guard ok_aot else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    var sr_idx, sr, ok_sr = mp4_asc_read_freq(raw, bit_pos);
    guard ok_sr else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    let ch_cfg_u32, ok_ch = mp4_asc_read_bits(raw, bit_pos, 4);
    guard ok_ch && ch_cfg_u32 < 8 else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    let ch_cfg: u8  = ch_cfg_u32 as! u8;
    let ch_i64: i64 = ch_cfg;
    let channels = MP4_ASC_CHANNEL_COUNTS[ch_i64 % 8];

    // Handle explicit SBR (5) or PS (29) extension sampling rate if present.
    if (aot == 5 || aot == 29) && (raw.len * 8 - bit_pos) >= 9 {
        let ext_idx, ext_sr, ok_ext = mp4_asc_read_freq(raw, bit_pos);
        guard ok_ext else {
            return Mp4AudioSpecificConfig { .. }, false;
        }
        sr_idx = ext_idx;
        sr = ext_sr;
        let _, ok_core = mp4_asc_read_aot(raw, bit_pos);
        guard ok_core else {
            return Mp4AudioSpecificConfig { .. }, false;
        }
    }

    var frame_len_flag: u8 = 0;
    if raw.len * 8 - bit_pos >= 1 {
        let fl, ok_fl = mp4_asc_read_bits(raw, bit_pos, 1);
        if ok_fl {
            frame_len_flag = fl as! u8;
        }
    }

    var out = Mp4AudioSpecificConfig {
        object_type:         aot,
        sampling_freq_index: sr_idx,
        sample_rate:         sr,
        channel_config:      ch_cfg,
        channels:            channels,
        frame_length_flag:   frame_len_flag,
        raw_bytes:           [],
        valid:               true,
    };
    out.raw_bytes.append(raw);
    return out, true;
}

// Reads an ISO/IEC 14496-1 expandable descriptor length (1..4 bytes).
checkfree fn mp4_read_descr_len(buf: const u8[:], pos: i64, end: i64) -> i64, i64, bool {
    guard pos >= 0 && end <= buf.len else {
        return 0, pos, false;
    }
    var p = pos;
    var total: i64 = 0;
    for i in 0..4 {
        guard p < end else {
            return 0, pos, false;
        }
        let b = buf[p];
        p += 1;
        let low: i64 = b & 0x7F;
        total = (total << 7) | low;
        if (b & 0x80) == 0 {
            return total, p, true;
        }
    }
    return 0, pos, false;
}

fn mp4_read_descr_header(buf: const u8[:], pos: i64, end: i64) -> u8, i64, i64, bool {
    guard pos >= 0 && pos < end && end <= buf.len else {
        return 0, 0, pos, false;
    }
    let tag = buf[pos];
    let dlen, next_pos, ok = mp4_read_descr_len(buf, pos + 1, end);
    guard ok && dlen >= 0 && dlen <= end - next_pos else {
        return 0, 0, pos, false;
    }
    return tag, next_pos, next_pos + dlen, true;
}

fn mp4_parse_decoder_cfg_descr(
    src:   const u8[:],
    start: i64,
    end:   i64,
    track: Mp4AudioTrack&,
) -> bool {
    guard start >= 0 && end <= src.len && end - start >= 13 else {
        return false;
    }
    let oti = src[start];
    track.object_type_indication = oti;
    track.max_bitrate = mp4_read_be_u32(src, start + 5);
    track.avg_bitrate = mp4_read_be_u32(src, start + 9);

    if oti == MP4_OTI_MPEG1_AUDIO || oti == MP4_OTI_MPEG2_AUDIO {
        track.codec = Mp4AudioCodec.Mp3;
    }

    var p = start + 13;
    while p < end {
        let sub_tag, sub_start, sub_end, ok = mp4_read_descr_header(src, p, end);
        guard ok && sub_start >= p && sub_end <= end else {
            return false;
        }
        if sub_tag == MP4_ESDS_TAG_DEC_SPEC_INF {
            let asc, ok_asc = mp4_parse_asc(src[sub_start..sub_end]);
            guard ok_asc else {
                return false;
            }
            track.asc = asc;
            if asc.sample_rate > 0 {
                track.sample_rate = asc.sample_rate;
            }
            if asc.channels > 0 {
                track.channels = asc.channels;
            }
            if oti == MP4_OTI_MPEG4_AUDIO
                || oti == MP4_OTI_MPEG2_AAC_MAIN
                || oti == MP4_OTI_MPEG2_AAC_LC
                || oti == MP4_OTI_MPEG2_AAC_SSR {
                track.codec = Mp4AudioCodec.Aac;
            }
            return true;
        }
        p = sub_end;
    }
    return true;
}

// Parses an `esds` FullBox payload to extract `DecoderConfigDescriptor` and `AudioSpecificConfig`.
//
// Example:
//   let ok = kometa::mp4_parse_esds_box(src, esds_box, track);
fn mp4_parse_esds_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let saved = track;
    var committed = false;
    defer if !committed {
        track = saved;
    }

    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= MP4_FULLBOX_HEADER_SIZE else {
        return false;
    }
    var p = box.payload_start + MP4_FULLBOX_HEADER_SIZE;
    let end = box.end;

    let es_tag, es_start, es_end, ok_es = mp4_read_descr_header(src, p, end);
    guard ok_es && es_tag == MP4_ESDS_TAG_ES_DESCR else {
        return false;
    }
    guard es_start >= p && es_end <= end && es_end - es_start >= 3 else {
        return false;
    }

    let es_flags = src[es_start + 2];
    p = es_start + 3;
    if (es_flags & MP4_ESDS_FLAG_STREAM_DEP) != 0 {
        guard es_end - p >= 2 else {
            return false;
        }
        p += 2;
    }
    if (es_flags & MP4_ESDS_FLAG_URL) != 0 {
        guard p >= 0 && p < es_end else {
            return false;
        }
        let url_len: i64 = src[p];
        p += 1;
        guard es_end - p >= url_len else {
            return false;
        }
        p += url_len;
    }
    if (es_flags & MP4_ESDS_FLAG_OCR) != 0 {
        guard es_end - p >= 2 else {
            return false;
        }
        p += 2;
    }

    while p < es_end {
        let sub_tag, sub_start, sub_end, ok_sub = mp4_read_descr_header(src, p, es_end);
        guard ok_sub else {
            return false;
        }
        if sub_tag == MP4_ESDS_TAG_DECODER_CFG {
            guard mp4_parse_decoder_cfg_descr(src, sub_start, sub_end, track) else {
                return false;
            }
            committed = true;
            return true;
        }
        p = sub_end;
    }
    return false;
}

fn mp4_scan_wave_for_esds(src: const u8[:], start: i64, end: i64, track: Mp4AudioTrack&) -> bool {
    var p = start;
    while p < end {
        if end - p == MP4_BOX_HEADER_SIZE && mp4_read_be_u32(src, p) == 8 && mp4_read_be_u32(src, p + 4) == 0 {
            return true;
        }
        let child, st = mp4_next_box(src, p, end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_ESDS {
            return mp4_parse_esds_box(src, child, track);
        }
        p = child.end;
    }
    return true;
}

fn mp4_write_le_u16<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
}

fn mp4_write_le_u32<B>(out: B&, v: u32) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
}

// Parses an ISO BMFF `dOps` box inside an `Opus` sample entry and synthesizes
// RFC 7845 `OpusHead` bytes into `track.dops.opus_head_bytes`.
fn mp4_parse_dops_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_start = box.payload_start;
    let p_len = box.end - p_start;
    guard p_start >= 0 && box.end <= src.len && p_len >= 11 else {
        return false;
    }
    let ver = src[p_start];
    let ch = src[p_start + 1];
    guard ver == 0 && ch >= 1 else {
        return false;
    }
    let pre_skip = mp4_read_be_u16(src, p_start + 2);
    let in_sr = mp4_read_be_u32(src, p_start + 4);
    let gain_q8 = mp4_read_be_u16(src, p_start + 8) as! i16;
    let map_fam = src[p_start + 10];

    var sc: u8 = if map_fam == 0 { 1 } else { 0 };
    var cc: u8 = if map_fam == 0 && ch == 2 { 1 } else { 0 };
    let ch_i64: i64 = ch;
    if map_fam != 0 {
        guard p_len >= 13 + ch_i64 else {
            return false;
        }
        sc = src[p_start + 11];
        cc = src[p_start + 12];
        guard sc >= 1 && cc <= sc else {
            return false;
        }
    }

    var cfg = Mp4OpusConfig {
        version:           ver,
        channels:          ch,
        pre_skip:          pre_skip,
        input_sample_rate: in_sr,
        output_gain_q8:    gain_q8,
        mapping_family:    map_fam,
        stream_count:      sc,
        coupled_count:     cc,
        opus_head_bytes:   [],
        valid:             true,
    };

    let head_len: i64 = if map_fam == 0 { 19 } else { 21 + ch_i64 };
    guard head_len <= MP4_MAX_OPUS_HEAD_BYTES else {
        return false;
    }
    cfg.opus_head_bytes.append("OpusHead");
    cfg.opus_head_bytes.push(1);
    cfg.opus_head_bytes.push(ch);
    mp4_write_le_u16(cfg.opus_head_bytes, pre_skip);
    mp4_write_le_u32(cfg.opus_head_bytes, in_sr);
    mp4_write_le_u16(cfg.opus_head_bytes, gain_q8 as! u16);
    cfg.opus_head_bytes.push(map_fam);
    if map_fam != 0 {
        cfg.opus_head_bytes.push(sc);
        cfg.opus_head_bytes.push(cc);
        for i in 0..ch_i64 {
            cfg.opus_head_bytes.push(src[p_start + 13 + i]);
        }
    }

    track.dops = cfg;
    track.channels = ch;
    track.sample_rate = 48000;
    track.codec = Mp4AudioCodec.Opus;
    return true;
}

// Parses an ISO BMFF `dfLa` FullBox inside an `fLaC` sample entry, extracting
// the 34-byte FLAC `STREAMINFO` span and stream parameters.
fn mp4_parse_dfla_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE + 4 + 34 else {
        return false;
    }
    var p = box.payload_start + MP4_FULLBOX_HEADER_SIZE;
    var is_last = false;
    var first_block = true;
    var cfg = Mp4FlacConfig { .. };

    while !is_last {
        guard box.end - p >= 4 else {
            return false;
        }
        let hdr0 = src[p];
        is_last = (hdr0 & 0x80) != 0;
        let btype: u8  = hdr0 & 0x7F;
        let b1:    i64 = src[p + 1];
        let b2:    i64 = src[p + 2];
        let b3:    i64 = src[p + 3];
        let blen:  i64 = (b1 << 16) | (b2 << 8) | b3;
        p += 4;
        guard blen >= 0 && blen <= box.end - p else {
            return false;
        }
        if first_block {
            guard btype == 0 && blen == 34 else {
                return false;
            }
            let min_bs = mp4_read_be_u16(src, p);
            let max_bs = mp4_read_be_u16(src, p + 2);
            let sr0: u32 = src[p + 10];
            let sr1: u32 = src[p + 11];
            let sr2: u32 = src[p + 12];
            let sr = (sr0 << 12) | (sr1 << 4) | (sr2 >> 4);
            let ch_b = src[p + 12];
            let bps_b = src[p + 13];
            let ch:     u8  = ((ch_b >> 1) & 0x07) + 1;
            let bps:    u8  = (((ch_b & 0x01) << 4) | (bps_b >> 4)) + 1;
            let tot_hi: u64 = bps_b & 0x0F;
            let tot_lo: u64 = mp4_read_be_u32(src, p + 14);
            let total_samples = (tot_hi << 32) | tot_lo;
            guard min_bs >= 16 && max_bs >= min_bs && sr > 0 else {
                return false;
            }
            cfg = Mp4FlacConfig {
                min_block_size:  min_bs,
                max_block_size:  max_bs,
                sample_rate:     sr,
                channels:        ch,
                bits_per_sample: bps,
                total_samples:   total_samples,
                streaminfo_span: Mp4Span { start: p, end: p + 34 },
                valid:           true,
            };
            first_block = false;
        } else if btype == 0 || btype == 127 {
            return false;
        }
        p += blen;
    }

    guard cfg.valid else {
        return false;
    }
    track.flac = cfg;
    track.sample_rate = cfg.sample_rate;
    track.channels = cfg.channels;
    track.codec = Mp4AudioCodec.Flac;
    return true;
}

fn mp4_parse_btrt_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= 12 else {
        return false;
    }
    let max_br = mp4_read_be_u32(src, box.payload_start + 4);
    let avg_br = mp4_read_be_u32(src, box.payload_start + 8);
    if track.max_bitrate == 0 {
        track.max_bitrate = max_br;
    }
    if track.avg_bitrate == 0 {
        track.avg_bitrate = avg_br;
    }
    return true;
}

fn mp4_parse_audio_sample_entry(src: const u8[:], entry: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_start = entry.payload_start;
    let p_len = entry.end - p_start;
    guard p_len >= MP4_AUDIO_ENTRY_V0_LEN else {
        return false;
    }

    let version = mp4_read_be_u16(src, p_start + 8);
    var hdr_len = MP4_AUDIO_ENTRY_V0_LEN;
    if version == 0 {
        track.channels = mp4_read_be_u16(src, p_start + 16) as! u8;
        track.sample_rate = mp4_read_be_u32(src, p_start + 24) >> 16;
    } else if version == 1 {
        guard p_len >= MP4_AUDIO_ENTRY_V1_LEN else {
            return false;
        }
        hdr_len = MP4_AUDIO_ENTRY_V1_LEN;
        track.channels = mp4_read_be_u16(src, p_start + 16) as! u8;
        track.sample_rate = mp4_read_be_u32(src, p_start + 24) >> 16;
    } else if version == 2 {
        guard p_len >= MP4_AUDIO_ENTRY_V2_LEN else {
            return false;
        }
        hdr_len = MP4_AUDIO_ENTRY_V2_LEN;
        track.sample_rate = mp4_decode_f64_u32(src, p_start + 32);
        track.channels = mp4_read_be_u32(src, p_start + 40) as! u8;
    } else {
        return false;
    }

    var p = p_start + hdr_len;
    while p < entry.end {
        let child, st = mp4_next_box(src, p, entry.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_ESDS {
            guard mp4_parse_esds_box(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_WAVE {
            guard mp4_scan_wave_for_esds(src, child.payload_start, child.end, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_DOPS {
            guard mp4_parse_dops_box(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_DFLA {
            guard mp4_parse_dfla_box(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_BTRT {
            guard mp4_parse_btrt_box(src, child, track) else {
                return false;
            }
        }
        p = child.end;
    }

    if entry.box_type == MP4_BOX_OPUS {
        return track.dops.valid;
    }
    if entry.box_type == MP4_BOX_FLAC {
        return track.flac.valid;
    }
    if entry.box_type == MP4_BOX_DOT_MP3 {
        track.codec = Mp4AudioCodec.Mp3;
    }
    return true;
}

fn mp4_parse_stsd(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= 8 else {
        return false;
    }
    let entry_count = mp4_read_be_u32(src, box.payload_start + 4);
    let count_i64: i64 = entry_count;
    guard entry_count > 0 && count_i64 <= (box.end - (box.payload_start + 8)) / 8 else {
        return false;
    }

    var p = box.payload_start + 8;
    for i in 0..count_i64 {
        let entry, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if i == 0 {
            track.sample_entry_type = entry.box_type;
            if entry.box_type == MP4_BOX_MP4A
                || entry.box_type == MP4_BOX_OPUS
                || entry.box_type == MP4_BOX_FLAC
                || entry.box_type == MP4_BOX_DOT_MP3 {
                guard mp4_parse_audio_sample_entry(src, entry, track) else {
                    return false;
                }
            }
        }
        p = entry.end;
    }
    return true;
}

fn mp4_parse_stts(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 8 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 4);
    let entries_start = box.payload_start + 8;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;
    guard count_i64 <= avail / 8 else {
        return false;
    }
    track.stts_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * 8 };
    track.stts_count = count;
    return true;
}

fn mp4_parse_stsc(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 8 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 4);
    let entries_start = box.payload_start + 8;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;
    guard count_i64 <= avail / 12 else {
        return false;
    }
    track.stsc_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * 12 };
    track.stsc_count = count;
    return true;
}

fn mp4_parse_stsz(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 12 else {
        return false;
    }
    let const_size = mp4_read_be_u32(src, box.payload_start + 4);
    let count = mp4_read_be_u32(src, box.payload_start + 8);
    let entries_start = box.payload_start + 12;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;

    track.stsz_constant_size = const_size;
    track.stsz_sample_count = count;
    track.stsz_field_size = 32;
    if const_size == 0 {
        guard count_i64 <= avail / 4 else {
            return false;
        }
        track.stsz_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * 4 };
    } else {
        track.stsz_entries = Mp4Span { .. };
    }
    return true;
}

fn mp4_parse_stz2(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= 12 else {
        return false;
    }
    let field_size = src[box.payload_start + 7];
    guard field_size == 4 || field_size == 8 || field_size == 16 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 8);
    let entries_start = box.payload_start + 12;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;

    var needed: i64 = 0;
    if field_size == 16 {
        guard count_i64 <= avail / 2 else {
            return false;
        }
        needed = count_i64 * 2;
    } else if field_size == 8 {
        guard count_i64 <= avail else {
            return false;
        }
        needed = count_i64;
    } else {
        let pairs = (count_i64 + 1) / 2;
        guard pairs <= avail else {
            return false;
        }
        needed = pairs;
    }

    track.stsz_constant_size = 0;
    track.stsz_sample_count = count;
    track.stsz_field_size = field_size;
    track.stsz_entries = Mp4Span { start: entries_start, end: entries_start + needed };
    return true;
}

fn mp4_parse_stco(src: const u8[:], box: Mp4Box, is_64: bool, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 8 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 4);
    let entries_start = box.payload_start + 8;
    let avail = box.end - entries_start;
    let stride:    i64 = if is_64 { 8 } else { 4 };
    let count_i64: i64 = count;
    guard count_i64 <= avail / stride else {
        return false;
    }
    track.stco_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * stride };
    track.stco_count = count;
    track.stco_is_64 = is_64;
    return true;
}

fn mp4_parse_stbl(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_STSD {
            guard mp4_parse_stsd(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STTS {
            guard mp4_parse_stts(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STSC {
            guard mp4_parse_stsc(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STSZ {
            guard mp4_parse_stsz(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STZ2 {
            guard mp4_parse_stz2(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STCO {
            guard mp4_parse_stco(src, child, false, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_CO64 {
            guard mp4_parse_stco(src, child, true, track) else {
                return false;
            }
        }
        p = child.end;
    }
    return true;
}

fn mp4_parse_tkhd(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE else {
        return false;
    }
    let ver = src[box.payload_start];
    if ver == 0 {
        guard p_len >= 24 else {
            return false;
        }
        track.track_id = mp4_read_be_u32(src, box.payload_start + 12);
        return true;
    }
    if ver == 1 {
        guard p_len >= 36 else {
            return false;
        }
        track.track_id = mp4_read_be_u32(src, box.payload_start + 20);
        return true;
    }
    return false;
}

fn mp4_read_versioned_timescale_duration(src: const u8[:], box: Mp4Box) -> u32, u64, bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE else {
        return 0, 0, false;
    }
    let ver = src[box.payload_start];
    if ver == 0 {
        guard p_len >= 20 else {
            return 0, 0, false;
        }
        return mp4_read_be_u32(src, box.payload_start + 12),
            mp4_read_be_u32(src, box.payload_start + 16),
            true;
    }
    if ver == 1 {
        guard p_len >= 32 else {
            return 0, 0, false;
        }
        return mp4_read_be_u32(src, box.payload_start + 20),
            mp4_read_be_u64(src, box.payload_start + 24),
            true;
    }
    return 0, 0, false;
}

fn mp4_parse_mdhd(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let ts, dur, ok = mp4_read_versioned_timescale_duration(src, box);
    guard ok else {
        return false;
    }
    track.timescale = ts;
    track.duration = dur;
    return true;
}

fn mp4_parse_hdlr(src: const u8[:], box: Mp4Box) -> u32, bool {
    let p_len = box.end - box.payload_start;
    guard p_len >= 24 else {
        return 0, false;
    }
    return mp4_read_be_u32(src, box.payload_start + 8), true;
}

fn mp4_parse_minf(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_STBL {
            guard mp4_parse_stbl(src, child, track) else {
                return false;
            }
        }
        p = child.end;
    }
    return true;
}

fn mp4_parse_mdia(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool, bool {
    var is_sound = false;
    var has_hdlr = false;
    var has_minf = false;
    var minf_box = Mp4Box { .. };

    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false, false;
        }
        if child.box_type == MP4_BOX_MDHD {
            guard mp4_parse_mdhd(src, child, track) else {
                return false, false;
            }
        } else if child.box_type == MP4_BOX_HDLR {
            let htype, ok_h = mp4_parse_hdlr(src, child);
            guard ok_h else {
                return false, false;
            }
            has_hdlr = true;
            is_sound = htype == MP4_HANDLER_SOUN;
        } else if child.box_type == MP4_BOX_MINF {
            has_minf = true;
            minf_box = child;
        }
        p = child.end;
    }

    guard has_hdlr else {
        return false, false;
    }
    if !is_sound {
        return false, true;
    }
    if has_minf {
        guard mp4_parse_minf(src, minf_box, track) else {
            return false, false;
        }
    }
    return true, true;
}

fn mp4_parse_trak(src: const u8[:], box: Mp4Box) -> Mp4AudioTrack, bool, bool {
    var track = Mp4AudioTrack { .. };
    var is_sound = false;
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return Mp4AudioTrack { .. }, false, false;
        }
        if child.box_type == MP4_BOX_TKHD {
            guard mp4_parse_tkhd(src, child, track) else {
                return Mp4AudioTrack { .. }, false, false;
            }
        } else if child.box_type == MP4_BOX_MDIA {
            let snd, ok_mdia = mp4_parse_mdia(src, child, track);
            guard ok_mdia else {
                return Mp4AudioTrack { .. }, false, false;
            }
            is_sound = snd;
        }
        p = child.end;
    }
    if is_sound {
        track.found = true;
    }
    return track, is_sound, true;
}

fn mp4_parse_mvhd(src: const u8[:], box: Mp4Box, info: Mp4ContainerInfo&) -> bool {
    let ts, dur, ok = mp4_read_versioned_timescale_duration(src, box);
    guard ok else {
        return false;
    }
    info.movie_timescale = ts;
    info.movie_duration = dur;
    return true;
}

fn mp4_parse_mvex(src: const u8[:], box: Mp4Box, trexs: Mp4Trex[..8]&) -> bool {
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_TREX {
            guard child.end - child.payload_start >= 24 else {
                return false;
            }
            if trexs.len < trexs.cap {
                let ps = child.payload_start;
                trexs.push(
                    Mp4Trex {
                        track_id:         mp4_read_be_u32(src, ps + 4),
                        default_desc_idx: mp4_read_be_u32(src, ps + 8),
                        default_duration: mp4_read_be_u32(src, ps + 12),
                        default_size:     mp4_read_be_u32(src, ps + 16),
                        default_flags:    mp4_read_be_u32(src, ps + 20),
                    },
                );
            }
        }
        p = child.end;
    }
    return true;
}

fn mp4_apply_trex(trexs: const Mp4Trex[:], track: Mp4AudioTrack&) {
    guard track.found else {
        return;
    }
    for &t in trexs {
        if t.track_id == track.track_id {
            track.trex_default_desc_idx = t.default_desc_idx;
            track.trex_default_duration = t.default_duration;
            track.trex_default_size = t.default_size;
            track.trex_default_flags = t.default_flags;
            track.has_trex = true;
            track.is_fragmented = true;
            return;
        }
    }
}

fn mp4_track_priority(trk: const Mp4AudioTrack&) -> i64 {
    var score: i64 = 0;
    if trk.found {
        score += 1;
    }
    if trk.codec != Mp4AudioCodec.Unknown {
        score += 2;
    }
    if trk.asc.valid || trk.dops.valid || trk.flac.valid {
        score += 4;
    }
    if trk.stsz_sample_count > 0 {
        score += 8;
    }
    return score;
}

fn mp4_parse_moov(src: const u8[:], box: Mp4Box, info: Mp4ContainerInfo&) -> bool {
    var trexs: Mp4Trex[..8] = [];
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_MVHD {
            guard mp4_parse_mvhd(src, child, info) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_TRAK {
            let trk, is_snd, ok_trk = mp4_parse_trak(src, child);
            guard ok_trk else {
                return false;
            }
            if is_snd {
                if !info.audio.found || mp4_track_priority(trk) > mp4_track_priority(info.audio) {
                    info.audio = trk;
                }
            }
        } else if child.box_type == MP4_BOX_MVEX {
            guard mp4_parse_mvex(src, child, trexs) else {
                return false;
            }
        }
        p = child.end;
    }
    mp4_apply_trex(trexs, info.audio);
    info.has_moov = true;
    info.moov_end = box.end;
    return true;
}

// Parses top-level ISO BMFF boxes in `src`, discovering `ftyp`/`styp`, `moov`
// audio track metadata (`mp4a` + `esds`/`AudioSpecificConfig`), `stbl` spans,
// `mvex/trex` defaults, `moof`, and `mdat` bounds.
//
// Example:
//   let info, st = kometa::mp4_parse(m4a_bytes);
//   if st.ok() && info.audio.is_aac() {
//       // info.audio.asc.sample_rate, info.audio.asc_bytes()
//   }
fn mp4_parse(src: const u8[:]) -> Mp4ContainerInfo, Mp4Status {
    guard src.len > 0 else {
        return Mp4ContainerInfo { .. }, Mp4Status.NeedMore;
    }
    var info = Mp4ContainerInfo { .. };
    var pos: i64 = 0;
    var recognized = false;

    while pos < src.len {
        let box, st = mp4_next_box(src, pos, src.len, true);
        if st == Mp4Status.End {
            break;
        }
        if !st.ok() {
            return Mp4ContainerInfo { .. }, st;
        }
        if box.box_type == MP4_BOX_FTYP || box.box_type == MP4_BOX_STYP {
            let ftyp, ok = mp4_parse_ftyp_box(src, box);
            guard ok else {
                return Mp4ContainerInfo { .. }, Mp4Status.Invalid;
            }
            info.ftyp = ftyp;
            recognized = true;
        } else if box.box_type == MP4_BOX_MOOV {
            guard mp4_parse_moov(src, box, info) else {
                return Mp4ContainerInfo { .. }, Mp4Status.Invalid;
            }
            recognized = true;
        } else if box.box_type == MP4_BOX_MOOF {
            info.has_moof = true;
            if info.audio.found {
                info.audio.is_fragmented = true;
            }
            recognized = true;
        } else if box.box_type == MP4_BOX_MDAT {
            info.has_mdat = true;
            info.mdat_span = box.payload_span();
            recognized = true;
        } else if box.box_type == MP4_BOX_SIDX {
            recognized = true;
        }
        pos = box.end;
    }

    guard recognized else {
        return Mp4ContainerInfo { .. }, Mp4Status.Invalid;
    }
    return info, Mp4Status.Ok;
}

// Opens a zero-allocation `Mp4SampleCursor` from parsed `Mp4ContainerInfo`.
// Selects `stbl` table playback for regular `.m4a`/`.mp4` or `moof`/`mdat`
// iteration for fragmented MP4.
//
// Example:
//   var cur, ok = kometa::mp4_open_samples(src, info);
//   assert(ok);
fn mp4_open_samples(src: const u8[:], info: const Mp4ContainerInfo&) -> Mp4SampleCursor, bool {
    guard src.len >= 0 else {
        return Mp4SampleCursor { .. }, false;
    }
    let trk .= info.audio;
    if trk.found && trk.stsz_sample_count > 0 {
        guard trk.stsc_count > 0 && trk.stco_count > 0 else {
            return Mp4SampleCursor { .. }, false;
        }
        return Mp4SampleCursor {
            kind:            Mp4CursorKind.Table,
            track_id:        trk.track_id,
            timescale:       trk.timescale,
            stts_entries:    trk.stts_entries,
            stts_count:      trk.stts_count,
            stsc_entries:    trk.stsc_entries,
            stsc_count:      trk.stsc_count,
            stsz_entries:    trk.stsz_entries,
            stsz_const_size: trk.stsz_constant_size,
            stsz_count:      trk.stsz_sample_count,
            stsz_field_size: trk.stsz_field_size,
            stco_entries:    trk.stco_entries,
            stco_count:      trk.stco_count,
            stco_is_64:      trk.stco_is_64,
            ..
        }, true;
    }

    if info.has_moof {
        return Mp4SampleCursor {
            kind:           Mp4CursorKind.Fragment,
            track_id:       if trk.found { trk.track_id } else { 0 },
            timescale:      trk.timescale,
            trex_def_desc:  trk.trex_default_desc_idx,
            trex_def_dur:   trk.trex_default_duration,
            trex_def_size:  trk.trex_default_size,
            trex_def_flags: trk.trex_default_flags,
            ..
        }, true;
    }

    if trk.found {
        return Mp4SampleCursor {
            kind:     Mp4CursorKind.Table,
            done:     true,
            track_id: trk.track_id,
            ..
        }, true;
    }

    return Mp4SampleCursor { .. }, false;
}

// Opens a fragment cursor over an HLS `.m4s` media segment using `track`
// metadata (`track_id`, `timescale`, and `trex` defaults) from an init segment.
// Pass an empty `Mp4AudioTrack {}` (`track_id == 0`) to demux the first `traf`.
//
// Example:
//   var cur, ok = kometa::mp4_open_fragment_cursor(seg_bytes, init_info.audio);
//   assert(ok);
fn mp4_open_fragment_cursor(seg: const u8[:], track: const Mp4AudioTrack&) -> Mp4SampleCursor, bool {
    guard seg.len > 0 else {
        return Mp4SampleCursor { .. }, false;
    }
    return Mp4SampleCursor {
        kind:           Mp4CursorKind.Fragment,
        track_id:       if track.found { track.track_id } else { 0 },
        timescale:      track.timescale,
        trex_def_desc:  if track.found { track.trex_default_desc_idx } else { 1 },
        trex_def_dur:   track.trex_default_duration,
        trex_def_size:  track.trex_default_size,
        trex_def_flags: track.trex_default_flags,
        ..
    }, true;
}

checkfree fn mp4_table_advance_chunk_ext(cur: Mp4SampleCursor&, src: const u8[:], payload_extent: i64) -> bool {
    guard cur.chunk_idx < cur.stco_count else {
        return false;
    }
    cur.chunk_idx += 1;

    if cur.chunk_idx == 1 || (cur.stsc_idx + 1 < cur.stsc_count && cur.chunk_idx >= cur.stsc_next_chunk) {
        if cur.chunk_idx > 1 {
            cur.stsc_idx += 1;
        }
        guard cur.stsc_idx < cur.stsc_count else {
            return false;
        }
        let rec_off = cur.stsc_entries.start + (cur.stsc_idx as! i64) * 12;
        guard rec_off >= 0 && rec_off <= cur.stsc_entries.end - 12 else {
            return false;
        }
        let first_chunk = mp4_read_be_u32(src, rec_off);
        let samples_pc = mp4_read_be_u32(src, rec_off + 4);
        let desc_idx = mp4_read_be_u32(src, rec_off + 8);
        guard first_chunk > 0 && first_chunk <= cur.chunk_idx && samples_pc > 0 else {
            return false;
        }
        cur.stsc_samples_pc = samples_pc;
        cur.stsc_desc_idx = desc_idx;

        if cur.stsc_idx + 1 < cur.stsc_count {
            let next_off = rec_off + 12;
            let nf = mp4_read_be_u32(src, next_off);
            guard nf > first_chunk else {
                return false;
            }
            cur.stsc_next_chunk = nf;
        }
    }

    cur.stsc_chunk_rem = cur.stsc_samples_pc;
    let c_idx: i64 = cur.chunk_idx - 1;
    if cur.stco_is_64 {
        let off_pos = cur.stco_entries.start + c_idx * 8;
        guard off_pos >= 0 && off_pos <= cur.stco_entries.end - 8 else {
            return false;
        }
        let off_u64 = mp4_read_be_u64(src, off_pos);
        guard off_u64 <= MP4_MAX_I64_U64 else {
            return false;
        }
        cur.cur_byte_offset = off_u64 as! i64;
    } else {
        let off_pos = cur.stco_entries.start + c_idx * 4;
        guard off_pos >= 0 && off_pos <= cur.stco_entries.end - 4 else {
            return false;
        }
        cur.cur_byte_offset = mp4_read_be_u32(src, off_pos);
    }
    guard cur.cur_byte_offset >= 0 && cur.cur_byte_offset <= payload_extent else {
        return false;
    }
    return true;
}

checkfree fn mp4_table_read_size(cur: const Mp4SampleCursor&, src: const u8[:]) -> i64, bool {
    if cur.stsz_const_size != 0 {
        return cur.stsz_const_size, true;
    }
    let idx: i64 = cur.sample_idx;
    if cur.stsz_field_size == 32 {
        let off = cur.stsz_entries.start + idx * 4;
        guard off >= 0 && off <= cur.stsz_entries.end - 4 && off <= src.len - 4 else {
            return 0, false;
        }
        return mp4_read_be_u32(src, off), true;
    }
    if cur.stsz_field_size == 16 {
        let off = cur.stsz_entries.start + idx * 2;
        guard off >= 0 && off <= cur.stsz_entries.end - 2 && off <= src.len - 2 else {
            return 0, false;
        }
        return mp4_read_be_u16(src, off), true;
    }
    if cur.stsz_field_size == 8 {
        let off = cur.stsz_entries.start + idx;
        guard off >= 0 && off < cur.stsz_entries.end && off < src.len else {
            return 0, false;
        }
        return src[off], true;
    }
    if cur.stsz_field_size == 4 {
        let off = cur.stsz_entries.start + (idx / 2);
        guard off >= 0 && off < cur.stsz_entries.end && off < src.len else {
            return 0, false;
        }
        let b = src[off];
        let nib = if (idx & 1) == 0 { (b >> 4) & 0x0F } else { b & 0x0F };
        return nib, true;
    }
    return 0, false;
}

checkfree fn mp4_table_next_duration(cur: Mp4SampleCursor&, src: const u8[:]) -> u32, bool {
    if cur.stts_count == 0 {
        return 0, true;
    }
    while cur.stts_rem == 0 {
        guard cur.stts_idx < cur.stts_count else {
            return 0, true;
        }
        let off = cur.stts_entries.start + (cur.stts_idx as! i64) * 8;
        guard off >= 0 && off <= cur.stts_entries.end - 8 && off <= src.len - 8 else {
            return 0, false;
        }
        cur.stts_rem = mp4_read_be_u32(src, off);
        cur.stts_delta = mp4_read_be_u32(src, off + 4);
        cur.stts_idx += 1;
    }
    cur.stts_rem -= 1;
    return cur.stts_delta, true;
}

checkfree fn mp4_step_table_ext(cur: Mp4SampleCursor&, src: const u8[:], payload_extent: i64) -> Mp4Sample, Mp4Status {
    if cur.sample_idx >= cur.stsz_count {
        cur.done = true;
        return Mp4Sample { .. }, Mp4Status.End;
    }
    if cur.stsc_chunk_rem == 0 {
        guard mp4_table_advance_chunk_ext(cur, src, payload_extent) else {
            return Mp4Sample { .. }, Mp4Status.Invalid;
        }
    }
    let sz, ok_sz = mp4_table_read_size(cur, src);
    guard ok_sz && sz >= 0 && sz <= payload_extent - cur.cur_byte_offset else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }
    let dur, ok_dur = mp4_table_next_duration(cur, src);
    guard ok_dur else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }

    let sample = Mp4Sample {
        data:       Mp4Span { start: cur.cur_byte_offset, end: cur.cur_byte_offset + sz },
        dts:        cur.dts,
        duration:   dur,
        pts_offset: 0,
        sample_idx: cur.sample_idx,
        desc_index: cur.stsc_desc_idx,
        flags:      0,
    };
    cur.cur_byte_offset += sz;
    cur.stsc_chunk_rem -= 1;
    cur.dts += dur;
    cur.sample_idx += 1;
    return sample, Mp4Status.Ok;
}

fn mp4_parse_tfhd(src: const u8[:], box: Mp4Box) -> Mp4Tfhd, bool {
    let p_len = box.end - box.payload_start;
    guard p_len >= 8 else {
        return Mp4Tfhd { .. }, false;
    }
    let flags = mp4_read_be_u32(src, box.payload_start) & 0x00FF_FFFF;
    var out = Mp4Tfhd {
        track_id: mp4_read_be_u32(src, box.payload_start + 4),
        flags:    flags,
        ..
    };
    var p = box.payload_start + 8;

    if (flags & MP4_TFHD_BASE_DATA_OFFSET) != 0 {
        guard box.end - p >= 8 else {
            return Mp4Tfhd { .. }, false;
        }
        let off_u64 = mp4_read_be_u64(src, p);
        guard off_u64 <= MP4_MAX_I64_U64 else {
            return Mp4Tfhd { .. }, false;
        }
        out.base_data_offset = off_u64 as! i64;
        out.has_base_offset = true;
        p += 8;
    }
    if (flags & MP4_TFHD_SAMPLE_DESC_INDEX) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.desc_idx = mp4_read_be_u32(src, p);
        out.has_desc_idx = true;
        p += 4;
    }
    if (flags & MP4_TFHD_DEFAULT_DURATION) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.default_duration = mp4_read_be_u32(src, p);
        out.has_def_dur = true;
        p += 4;
    }
    if (flags & MP4_TFHD_DEFAULT_SIZE) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.default_size = mp4_read_be_u32(src, p);
        out.has_def_size = true;
        p += 4;
    }
    if (flags & MP4_TFHD_DEFAULT_FLAGS) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.default_flags = mp4_read_be_u32(src, p);
        out.has_def_flags = true;
    }
    return out, true;
}

fn mp4_parse_tfdt(src: const u8[:], box: Mp4Box) -> u64, bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE else {
        return 0, false;
    }
    let ver = src[box.payload_start];
    if ver == 0 {
        guard p_len >= 8 else {
            return 0, false;
        }
        return mp4_read_be_u32(src, box.payload_start + 4), true;
    }
    if ver == 1 {
        guard p_len >= 12 else {
            return 0, false;
        }
        return mp4_read_be_u64(src, box.payload_start + 4), true;
    }
    return 0, false;
}

fn mp4_enter_traf(cur: Mp4SampleCursor&, src: const u8[:], traf_box: Mp4Box) -> bool, bool {
    var has_tfhd = false;
    var tfhd = Mp4Tfhd { .. };
    var has_tfdt = false;
    var base_dts: u64 = 0;

    var p = traf_box.payload_start;
    while p < traf_box.end {
        let child, st = mp4_next_box(src, p, traf_box.end, false);
        guard st.ok() else {
            return false, false;
        }
        if child.box_type == MP4_BOX_TFHD {
            let parsed, ok = mp4_parse_tfhd(src, child);
            guard ok else {
                return false, false;
            }
            tfhd = parsed;
            has_tfhd = true;
        } else if child.box_type == MP4_BOX_TFDT {
            let dts, ok = mp4_parse_tfdt(src, child);
            guard ok else {
                return false, false;
            }
            base_dts = dts;
            has_tfdt = true;
        }
        p = child.end;
    }

    guard has_tfhd else {
        return false, false;
    }
    if cur.track_id != 0 && tfhd.track_id != cur.track_id {
        return false, true;
    }
    if cur.track_id == 0 && tfhd.track_id != 0 {
        cur.track_id = tfhd.track_id;
    }

    cur.base_data_offset = if tfhd.has_base_offset { tfhd.base_data_offset } else { cur.cur_moof_start };
    cur.data_cursor_off = cur.base_data_offset;
    cur.tfhd_desc_idx = if tfhd.has_desc_idx { tfhd.desc_idx } else { cur.trex_def_desc };
    cur.tfhd_def_dur = if tfhd.has_def_dur { tfhd.default_duration } else { cur.trex_def_dur };
    cur.tfhd_def_size = if tfhd.has_def_size { tfhd.default_size } else { cur.trex_def_size };
    cur.tfhd_def_flags = if tfhd.has_def_flags { tfhd.default_flags } else { cur.trex_def_flags };
    if has_tfdt {
        cur.dts = base_dts;
    }
    cur.cur_traf_end = traf_box.end;
    cur.trun_scan_pos = traf_box.payload_start;
    cur.in_traf = true;
    return true, true;
}

fn mp4_enter_trun(cur: Mp4SampleCursor&, src: const u8[:], trun_box: Mp4Box) -> bool {
    let p_len = trun_box.end - trun_box.payload_start;
    guard trun_box.payload_start >= 0 && trun_box.end <= src.len && p_len >= 8 else {
        return false;
    }
    let ver = src[trun_box.payload_start];
    let flags = mp4_read_be_u32(src, trun_box.payload_start) & 0x00FF_FFFF;
    let sample_count = mp4_read_be_u32(src, trun_box.payload_start + 4);
    var p = trun_box.payload_start + 8;

    if (flags & MP4_TRUN_DATA_OFFSET) != 0 {
        guard trun_box.end - p >= 4 else {
            return false;
        }
        let rel_off: i64 = mp4_read_be_i32(src, p);
        p += 4;
        if rel_off < 0 {
            guard cur.base_data_offset >= -rel_off else {
                return false;
            }
            let target = cur.base_data_offset + rel_off;
            guard target <= src.len else {
                return false;
            }
            cur.data_cursor_off = target;
        } else {
            guard cur.base_data_offset >= 0 && cur.base_data_offset <= src.len && rel_off <= src.len - cur.base_data_offset else {
                return false;
            }
            cur.data_cursor_off = cur.base_data_offset + rel_off;
        }
    }

    var first_flags = cur.tfhd_def_flags;
    if (flags & MP4_TRUN_FIRST_SAMPLE_FLAGS) != 0 {
        guard trun_box.end - p >= 4 else {
            return false;
        }
        first_flags = mp4_read_be_u32(src, p);
        p += 4;
    }

    var stride: i64 = 0;
    if (flags & MP4_TRUN_SAMPLE_DURATION) != 0 { stride += 4; }
    if (flags & MP4_TRUN_SAMPLE_SIZE) != 0 { stride += 4; }
    if (flags & MP4_TRUN_SAMPLE_FLAGS) != 0 { stride += 4; }
    if (flags & MP4_TRUN_SAMPLE_CTO) != 0 { stride += 4; }

    let count_i64: i64 = sample_count;
    let avail = trun_box.end - p;
    guard stride == 0 || count_i64 <= avail / stride else {
        return false;
    }

    cur.trun_entries = Mp4Span { start: p, end: p + count_i64 * stride };
    cur.trun_flags = flags;
    cur.trun_version = ver;
    cur.trun_first_flags = first_flags;
    cur.trun_idx = 0;
    cur.trun_count = sample_count;
    cur.trun_stride = stride;
    cur.in_trun = sample_count > 0;
    return true;
}

checkfree fn mp4_emit_trun_sample(cur: Mp4SampleCursor&, src: const u8[:]) -> Mp4Sample, Mp4Status {
    let trun_idx_i64: i64 = cur.trun_idx;
    var p = cur.trun_entries.start + trun_idx_i64 * cur.trun_stride;
    guard p >= 0 && p + cur.trun_stride <= cur.trun_entries.end && p + cur.trun_stride <= src.len else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }

    var dur = cur.tfhd_def_dur;
    if (cur.trun_flags & MP4_TRUN_SAMPLE_DURATION) != 0 {
        dur = mp4_read_be_u32(src, p);
        p += 4;
    }
    var sz_u32 = cur.tfhd_def_size;
    if (cur.trun_flags & MP4_TRUN_SAMPLE_SIZE) != 0 {
        sz_u32 = mp4_read_be_u32(src, p);
        p += 4;
    }
    var sflags = if cur.trun_idx == 0 && (cur.trun_flags & MP4_TRUN_FIRST_SAMPLE_FLAGS) != 0 {
        cur.trun_first_flags
    } else {
        cur.tfhd_def_flags
    };
    if (cur.trun_flags & MP4_TRUN_SAMPLE_FLAGS) != 0 {
        sflags = mp4_read_be_u32(src, p);
        p += 4;
    }
    var pts_off: i32 = 0;
    if (cur.trun_flags & MP4_TRUN_SAMPLE_CTO) != 0 {
        if cur.trun_version == 0 {
            let cto_u = mp4_read_be_u32(src, p);
            guard cto_u <= 0x7FFF_FFFF else {
                return Mp4Sample { .. }, Mp4Status.Invalid;
            }
            pts_off = cto_u as! i32;
        } else {
            pts_off = mp4_read_be_i32(src, p);
        }
    }

    let sz: i64 = sz_u32;
    guard cur.data_cursor_off >= 0 && sz <= src.len - cur.data_cursor_off else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }

    let sample = Mp4Sample {
        data:       Mp4Span { start: cur.data_cursor_off, end: cur.data_cursor_off + sz },
        dts:        cur.dts,
        duration:   dur,
        pts_offset: pts_off,
        sample_idx: cur.sample_idx,
        desc_index: cur.tfhd_desc_idx,
        flags:      sflags,
    };
    cur.data_cursor_off += sz;
    cur.dts += dur;
    cur.sample_idx += 1;
    cur.trun_idx += 1;
    if cur.trun_idx >= cur.trun_count {
        cur.in_trun = false;
    }
    return sample, Mp4Status.Ok;
}

fn mp4_step_fragment(cur: Mp4SampleCursor&, src: const u8[:]) -> Mp4Sample, Mp4Status {
    loop {
        if cur.in_trun {
            return mp4_emit_trun_sample(cur, src);
        }
        if cur.in_traf {
            let child, st = mp4_next_box(src, cur.trun_scan_pos, cur.cur_traf_end, false);
            if st == Mp4Status.End {
                cur.in_traf = false;
                continue;
            }
            guard st.ok() else {
                return Mp4Sample { .. }, st;
            }
            cur.trun_scan_pos = child.end;
            if child.box_type == MP4_BOX_TRUN {
                guard mp4_enter_trun(cur, src, child) else {
                    return Mp4Sample { .. }, Mp4Status.Invalid;
                }
            }
            continue;
        }
        if cur.in_moof {
            let child, st = mp4_next_box(src, cur.traf_scan_pos, cur.cur_moof_end, false);
            if st == Mp4Status.End {
                cur.in_moof = false;
                continue;
            }
            guard st.ok() else {
                return Mp4Sample { .. }, st;
            }
            cur.traf_scan_pos = child.end;
            if child.box_type == MP4_BOX_TRAF {
                let _, ok = mp4_enter_traf(cur, src, child);
                guard ok else {
                    return Mp4Sample { .. }, Mp4Status.Invalid;
                }
            }
            continue;
        }

        let top, st = mp4_next_box(src, cur.moof_scan_pos, src.len, true);
        if st == Mp4Status.End {
            cur.done = true;
            return Mp4Sample { .. }, Mp4Status.End;
        }
        guard st.ok() else {
            return Mp4Sample { .. }, st;
        }
        cur.moof_scan_pos = top.end;
        if top.box_type == MP4_BOX_MOOF {
            cur.cur_moof_start = top.offset;
            cur.cur_moof_end = top.end;
            cur.traf_scan_pos = top.payload_start;
            cur.in_moof = true;
        }
    }
}

fn mp4_next_bounded(cur: Mp4SampleCursor&, src: const u8[:], payload_extent: i64) -> Mp4Sample, Mp4Status {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    if cur.done || cur.kind == Mp4CursorKind.None {
        committed = true;
        return Mp4Sample { .. }, Mp4Status.End;
    }

    if cur.kind == Mp4CursorKind.Table {
        let sample, st = mp4_step_table_ext(cur, src, payload_extent);
        if st == Mp4Status.Ok || st == Mp4Status.End {
            committed = true;
        }
        return sample, st;
    }

    let sample, st = mp4_step_fragment(cur, src);
    if st == Mp4Status.Ok || st == Mp4Status.End {
        committed = true;
    }
    return sample, st;
}

// Advances `cur` to the next audio sample in `src`, yielding a zero-copy
// `Mp4Sample` byte span (`data.slice(src)`) and timing metadata.
// Rolls `cur` back to its pre-call state on `NeedMore` or `Invalid`.
//
// Example:
//   loop {
//       let sample, st = cur.next(src);
//       if st == kometa::Mp4Status.End { break; }
//       guard st.ok() else { break; }
//       let raw_frame = sample.slice(src);
//   }
fn next(cur: Mp4SampleCursor&, src: const u8[:]) -> Mp4Sample, Mp4Status {
    return mp4_next_bounded(cur, src, src.len);
}

// Advances `cur` using isolated `moov`/`stbl` table bytes `table_src` for a file of
// total byte length `file_size`, returning file-offset spans in `[0, file_size]`.
//
// Example:
//   let sample, st = kometa::mp4_next_sample_in_file(cur, moov_buf, file_size);
fn mp4_next_sample_in_file(cur: Mp4SampleCursor&, table_src: const u8[:], file_size: i64) -> Mp4Sample, Mp4Status {
    guard file_size >= 0 else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }
    return mp4_next_bounded(cur, table_src, file_size);
}

fn mp4_us_to_ticks(target_us: u64, timescale: u32) -> u64 {
    guard timescale > 0 else {
        return 0;
    }
    let ts: u64 = timescale;
    let sec = target_us / MP4_USEC_PER_SEC;
    let rem_us = target_us % MP4_USEC_PER_SEC;
    let rem_ticks = (rem_us * ts) / MP4_USEC_PER_SEC;
    let max_sec = (MP4_MAX_U64 - rem_ticks) / ts;
    if sec > max_sec {
        return MP4_MAX_U64;
    }
    return sec * ts + rem_ticks;
}

fn mp4_seek_table_ticks_ext(work: Mp4SampleCursor&, src: const u8[:], target_ticks: u64, payload_extent: i64) -> bool {
    if work.stsz_count == 0 {
        work.done = true;
        return true;
    }

    var target_sample_idx: u32 = 0;
    var found = false;
    var cur_dts: u64 = 0;

    if work.stts_count == 0 {
        if target_ticks == 0 {
            target_sample_idx = 0;
            found = true;
        }
    } else {
        let stts_cnt_i64: i64 = work.stts_count;
        var s_idx: u32 = 0;
        for i in 0..stts_cnt_i64 {
            let off = work.stts_entries.start + i * 8;
            guard off >= 0 && off <= work.stts_entries.end - 8 && off <= src.len - 8 else {
                return false;
            }
            let cnt = mp4_read_be_u32(src, off);
            let delta = mp4_read_be_u32(src, off + 4);
            if cnt == 0 {
                continue;
            }
            let rem_samples = work.stsz_count - s_idx;
            let used_cnt = if cnt <= rem_samples { cnt } else { rem_samples };
            if used_cnt == 0 {
                break;
            }
            let u64_cnt:   u64 = used_cnt;
            let u64_delta: u64 = delta;
            if u64_delta == 0 {
                if target_ticks == cur_dts {
                    target_sample_idx = s_idx;
                    work.dts = cur_dts;
                    work.stts_idx = (i as! u32) + 1;
                    work.stts_rem = cnt;
                    work.stts_delta = 0;
                    found = true;
                    break;
                }
                s_idx += used_cnt;
                continue;
            }
            let diff = target_ticks - cur_dts;
            let in_run = diff / u64_delta;
            if in_run < u64_cnt {
                let off_run = in_run as! u32;
                target_sample_idx = s_idx + off_run;
                work.dts = cur_dts + in_run * u64_delta;
                work.stts_idx = (i as! u32) + 1;
                work.stts_rem = cnt - off_run;
                work.stts_delta = delta;
                found = true;
                break;
            }
            cur_dts += u64_cnt * u64_delta;
            s_idx += used_cnt;
            if s_idx >= work.stsz_count {
                break;
            }
        }
    }

    if !found || target_sample_idx >= work.stsz_count {
        work.sample_idx = work.stsz_count;
        work.dts = cur_dts;
        work.done = true;
        return true;
    }

    var rem_in_stsc: u64 = target_sample_idx;
    let stsc_cnt_i64: i64 = work.stsc_count;
    var located_chunk = false;

    for i in 0..stsc_cnt_i64 {
        let rec_off = work.stsc_entries.start + i * 12;
        guard rec_off >= 0 && rec_off <= work.stsc_entries.end - 12 && rec_off <= src.len - 12 else {
            return false;
        }
        let first_chunk = mp4_read_be_u32(src, rec_off);
        let samples_pc = mp4_read_be_u32(src, rec_off + 4);
        let desc_idx = mp4_read_be_u32(src, rec_off + 8);
        guard first_chunk > 0 && samples_pc > 0 else {
            return false;
        }
        if i == 0 && first_chunk != 1 {
            return false;
        }

        var has_next_chunk = false;
        var next_first_chunk: u32 = 0;
        if i + 1 < stsc_cnt_i64 {
            let next_off = rec_off + 12;
            guard next_off <= work.stsc_entries.end - 12 && next_off <= src.len - 12 else {
                return false;
            }
            next_first_chunk = mp4_read_be_u32(src, next_off);
            guard next_first_chunk > first_chunk else {
                return false;
            }
            has_next_chunk = true;
        }

        guard first_chunk <= work.stco_count else {
            return false;
        }
        let max_end_chunk: u64 = (work.stco_count as u64) + 1;
        let end_chunk: u64 = if has_next_chunk {
            min(next_first_chunk as u64, max_end_chunk)
        } else {
            max_end_chunk
        };
        let chunks_in_run: u64 = end_chunk - first_chunk;
        let run_samples:   u64 = chunks_in_run * samples_pc;

        if rem_in_stsc >= run_samples {
            rem_in_stsc -= run_samples;
            continue;
        }

        let spc_u64: u64 = samples_pc;
        let chunk_off_in_run = (rem_in_stsc / spc_u64) as! u32;
        let sample_in_chunk = (rem_in_stsc % spc_u64) as! u32;
        work.chunk_idx = first_chunk + chunk_off_in_run;
        work.stsc_idx = i as! u32;
        work.stsc_samples_pc = samples_pc;
        work.stsc_desc_idx = desc_idx;
        work.stsc_next_chunk = if i + 1 < stsc_cnt_i64 { next_first_chunk } else { 0 };
        work.stsc_chunk_rem = samples_pc - sample_in_chunk;

        let c_idx: i64 = work.chunk_idx - 1;
        if work.stco_is_64 {
            let off_pos = work.stco_entries.start + c_idx * 8;
            guard off_pos >= 0 && off_pos <= work.stco_entries.end - 8 && off_pos <= src.len - 8 else {
                return false;
            }
            let off_u64 = mp4_read_be_u64(src, off_pos);
            guard off_u64 <= MP4_MAX_I64_U64 else {
                return false;
            }
            work.cur_byte_offset = off_u64 as! i64;
        } else {
            let off_pos = work.stco_entries.start + c_idx * 4;
            guard off_pos >= 0 && off_pos <= work.stco_entries.end - 4 && off_pos <= src.len - 4 else {
                return false;
            }
            work.cur_byte_offset = mp4_read_be_u32(src, off_pos);
        }
        guard work.cur_byte_offset >= 0 && work.cur_byte_offset <= payload_extent else {
            return false;
        }

        let chunk_start_sample = target_sample_idx - sample_in_chunk;
        let sic_i64: i64 = sample_in_chunk;
        for j in 0..sic_i64 {
            work.sample_idx = chunk_start_sample + (j as! u32);
            let sz, ok_sz = mp4_table_read_size(work, src);
            guard ok_sz && sz >= 0 && sz <= payload_extent - work.cur_byte_offset else {
                return false;
            }
            work.cur_byte_offset += sz;
        }
        work.sample_idx = target_sample_idx;
        let target_sz, ok_target_sz = mp4_table_read_size(work, src);
        guard ok_target_sz && target_sz >= 0 && target_sz <= payload_extent - work.cur_byte_offset else {
            return false;
        }
        located_chunk = true;
        break;
    }

    return located_chunk;
}

fn mp4_seek_fragment_ticks(work: Mp4SampleCursor&, src: const u8[:], target_ticks: u64) -> bool {
    var best_cur = work;
    var best_dts:     u64 = 0;
    var best_end_dts: u64 = 0;
    var has_best = false;

    loop {
        let prev = work;
        let sample, st = mp4_step_fragment(work, src);
        if st == Mp4Status.End {
            if has_best && (target_ticks < best_end_dts || best_end_dts == best_dts) {
                work = best_cur;
            } else {
                work.done = true;
            }
            return true;
        }
        guard st.ok() else {
            return false;
        }
        if sample.dts <= target_ticks {
            if !has_best || sample.dts > best_dts {
                best_cur = prev;
                best_dts = sample.dts;
                let dur_u64: u64 = sample.duration;
                best_end_dts = if dur_u64 <= MP4_MAX_U64 - sample.dts {
                    sample.dts + dur_u64
                } else {
                    MP4_MAX_U64
                };
                has_best = true;
            }
        } else {
            work = if has_best && target_ticks < best_end_dts { best_cur } else { prev };
            return true;
        }
    }
}

fn mp4_seek_time_us_ext(
    cur:            Mp4SampleCursor&,
    src:            const u8[:],
    info:           const Mp4ContainerInfo&,
    target_us:      u64,
    payload_extent: i64,
) -> bool {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    let was_frag = cur.kind == Mp4CursorKind.Fragment;
    var work = Mp4SampleCursor { .. };
    var ok_open = false;
    if was_frag && !info.has_moof {
        work, ok_open = mp4_open_fragment_cursor(src, info.audio);
    } else {
        work, ok_open = mp4_open_samples(src, info);
    }
    guard ok_open else {
        return false;
    }

    let eff_ts = if work.timescale > 0 { work.timescale } else { info.movie_timescale };
    if eff_ts == 0 && target_us > 0 {
        return false;
    }
    let target_ticks = if target_us == 0 { 0 } else { mp4_us_to_ticks(target_us, eff_ts) };

    if work.kind == Mp4CursorKind.Table {
        guard mp4_seek_table_ticks_ext(work, src, target_ticks, payload_extent) else {
            return false;
        }
        cur = work;
        committed = true;
        return true;
    }

    if work.kind == Mp4CursorKind.Fragment {
        guard mp4_seek_fragment_ticks(work, src, target_ticks) else {
            return false;
        }
        cur = work;
        committed = true;
        return true;
    }

    return false;
}

// Seeks `cur` to the MP4/fMP4 audio sample covering `target_us` using `stts`/`stsc`/`stco`/`co64`
// for regular containers or `moof`/`traf`/`trun` timestamps for fragmented streams.
// Rolls `cur` back on invalid tables or missing track timing.
//
// Example:
//   assert(kometa::mp4_seek_time_us(cur, m4a_bytes, info, 25_000));
//   let sample, st = cur.next(m4a_bytes);
fn mp4_seek_time_us(
    cur:       Mp4SampleCursor&,
    src:       const u8[:],
    info:      const Mp4ContainerInfo&,
    target_us: u64,
) -> bool {
    return mp4_seek_time_us_ext(cur, src, info, target_us, src.len);
}

// Seeks `cur` over isolated `moov`/`stbl` table bytes `table_src` with file length `file_size`.
//
// Example:
//   assert(kometa::mp4_seek_time_us_in_file(cur, moov_buf, info, 43_000, file_size));
fn mp4_seek_time_us_in_file(
    cur:       Mp4SampleCursor&,
    table_src: const u8[:],
    info:      const Mp4ContainerInfo&,
    target_us: u64,
    file_size: i64,
) -> bool {
    guard file_size >= 0 else {
        return false;
    }
    return mp4_seek_time_us_ext(cur, table_src, info, target_us, file_size);
}

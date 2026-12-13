// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation ASF (.wma / .asf) container demuxer, WAVEFORMATEX /
// WAVEFORMATEXTENSIBLE parser, Simple Index / bitrate seeker, and packet/payload cursor.
namespace kometa;

import std;

// ASF structural limits and time constants.
const ASF_OBJ_HDR_SIZE:    i64 = 24;
const ASF_HEADER_MIN_SIZE: i64 = 30;
const ASF_DATA_HDR_SIZE:   i64 = 50;
const ASF_MAX_CODEC_DATA:  i64 = 64;
const ASF_MAX_REASM_BYTES: i64 = 65536;
const ASF_MAX_EXT_STREAMS: i64 = 8;
const ASF_MAX_I64_U64:     u64 = 9_223_372_036_854_775_807;
const ASF_MAX_U64:         u64 = 0xFFFF_FFFF_FFFF_FFFF;
const ASF_100NS_PER_MS:    u64 = 10_000;

// Standard Microsoft `WAVEFORMATEX` / `WAVEFORMATEXTENSIBLE` audio format tags.
const ASF_WFMT_PCM:          u16 = 0x0001;
const ASF_WFMT_MP3:          u16 = 0x0055;
const ASF_WFMT_WMA_V1:       u16 = 0x0160;
const ASF_WFMT_WMA_V2:       u16 = 0x0161;
const ASF_WFMT_WMA_PRO:      u16 = 0x0162;
const ASF_WFMT_WMA_LOSSLESS: u16 = 0x0163;
const ASF_WFMT_EXTENSIBLE:   u16 = 0xFFFE;

// ASF File Properties flags.
const ASF_FILE_FLAG_BROADCAST: u32 = 0x01;
const ASF_FILE_FLAG_SEEKABLE:  u32 = 0x02;

// ASF Data Packet field-size encoding (00=none, 01=u8, 10=u16, 11=u32).
const ASF_LEN_NONE: u8 = 0;
const ASF_LEN_U8:   u8 = 1;
const ASF_LEN_U16:  u8 = 2;
const ASF_LEN_U32:  u8 = 3;

// ASF 16-byte GUIDs in Microsoft mixed-endian wire representation.
const ASF_GUID_HEADER: u8[16] = [
    0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11,
    0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C,
];
const ASF_GUID_DATA: u8[16] = [
    0x36, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11,
    0xA6, 0xD9, 0x00, 0xAA, 0x00, 0x62, 0xCE, 0x6C,
];
const ASF_GUID_SIMPLE_INDEX: u8[16] = [
    0x90, 0x08, 0x00, 0x33, 0xB1, 0xE5, 0xCF, 0x11,
    0x89, 0xF4, 0x00, 0xA0, 0xC9, 0x03, 0x49, 0xCB,
];
const ASF_GUID_FILE_PROPS: u8[16] = [
    0xA1, 0xDC, 0xAB, 0x8C, 0x47, 0xA9, 0xCF, 0x11,
    0x8E, 0xE4, 0x00, 0xC0, 0x0C, 0x20, 0x53, 0x65,
];
const ASF_GUID_STREAM_PROPS: u8[16] = [
    0x91, 0x07, 0xDC, 0xB7, 0xB7, 0xA9, 0xCF, 0x11,
    0x8E, 0xE6, 0x00, 0xC0, 0x0C, 0x20, 0x53, 0x65,
];
const ASF_GUID_HEADER_EXT: u8[16] = [
    0xB5, 0x03, 0xBF, 0x5F, 0x2E, 0xA9, 0xCF, 0x11,
    0x8E, 0xE3, 0x00, 0xC0, 0x0C, 0x20, 0x53, 0x65,
];
const ASF_GUID_EXT_STREAM_PROPS: u8[16] = [
    0xCB, 0xA5, 0xE6, 0x14, 0x72, 0xC6, 0x32, 0x43,
    0x83, 0x99, 0xA9, 0x69, 0x52, 0x06, 0x5B, 0x5A,
];
const ASF_GUID_AUDIO_MEDIA: u8[16] = [
    0x40, 0x9E, 0x69, 0xF8, 0x4D, 0x5B, 0xCF, 0x11,
    0xA8, 0xFD, 0x00, 0x80, 0x5F, 0x5C, 0x44, 0x2B,
];
const ASF_GUID_NO_EC: u8[16] = [
    0x00, 0x57, 0xFB, 0x20, 0x55, 0x5B, 0xCF, 0x11,
    0xA8, 0xFD, 0x00, 0x80, 0x5F, 0x5C, 0x44, 0x2B,
];
const ASF_GUID_AUDIO_SPREAD: u8[16] = [
    0x50, 0xCD, 0xC3, 0xBF, 0x8F, 0x61, 0xCF, 0x11,
    0x8B, 0xB2, 0x00, 0xAA, 0x00, 0xB4, 0xE2, 0x20,
];
const ASF_WAV_SUBFORMAT_TAIL: u8[14] = [
    0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00,
    0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
];

// Byte span `[start, end)` inside an ASF buffer or cursor reassembly buffer.
struct AsfSpan {
    start: i64 = 0,
    end:   i64 = 0,
}

// Outcome status for ASF parsing and packet/payload iteration.
enum AsfStatus {
    Ok,
    End,
    NeedMore,
    Invalid,
}

// Identified audio codec from ASF `WAVEFORMATEX` / `WAVEFORMATEXTENSIBLE`.
enum AsfAudioCodec {
    Unknown,
    WmaV1,
    WmaV2,
    WmaPro,
    WmaLossless,
    Pcm,
    Mp3,
    Other,
}

// Parsed ASF `File Properties Object`.
struct AsfFileProperties {
    file_size:           u64  = 0,
    creation_date:       u64  = 0,
    data_packets_count:  u64  = 0,
    play_duration_100ns: u64  = 0,
    send_duration_100ns: u64  = 0,
    preroll_ms:          u64  = 0,
    flags:               u32  = 0,
    is_broadcast:        bool = false,
    is_seekable:         bool = false,
    min_packet_size:     u32  = 0,
    max_packet_size:     u32  = 0,
    max_bitrate:         u32  = 0,
    valid:               bool = false,
}

// Parsed ASF audio `Stream Properties Object` + `WAVEFORMATEX` / `WAVEFORMATEXTENSIBLE`.
struct AsfAudioStream {
    stream_number:            u8            = 0,
    encrypted:                bool          = false,
    time_offset_100ns:        u64           = 0,
    format_tag:               u16           = 0,
    raw_format_tag:           u16           = 0,
    codec:                    AsfAudioCodec = AsfAudioCodec.Unknown,
    channels:                 u16           = 0,
    sample_rate:              u32           = 0,
    avg_bytes_per_sec:        u32           = 0,
    block_align:              u16           = 0,
    bits_per_sample:          u16           = 0,
    valid_bits_per_sample:    u16           = 0,
    channel_mask:             u32           = 0,
    codec_data_span:          AsfSpan       = AsfSpan { .. },
    codec_data:               u8[..64]      = [],
    has_audio_spread:         bool          = false,
    spread_span:              u8            = 1,
    spread_virtual_pkt_len:   u16           = 0,
    spread_virtual_chunk_len: u16           = 0,
    avg_time_per_frame_100ns: u64           = 0,
    found:                    bool          = false,
}

// Parsed optional ASF `Simple Index Object` span.
struct AsfSimpleIndex {
    interval_100ns:   u64     = 0,
    max_packet_count: u32     = 0,
    entry_count:      u32     = 0,
    entries_span:     AsfSpan = AsfSpan { .. },
    valid:            bool    = false,
}

// Top-level ASF container metadata produced by `asf_parse`.
struct AsfContainerInfo {
    file_props:          AsfFileProperties = AsfFileProperties { .. },
    audio:               AsfAudioStream    = AsfAudioStream { .. },
    simple_index:        AsfSimpleIndex    = AsfSimpleIndex { .. },
    has_header:          bool              = false,
    has_header_ext:      bool              = false,
    header_end:          i64               = 0,
    has_data:            bool              = false,
    data_offset:         i64               = 0,
    data_packets_offset: i64               = 0,
    data_end:            i64               = -1,
    total_data_packets:  u64               = 0,
    duration_ms:         u64               = 0,
}

// Complete track payload yielded by `AsfPacketCursor.next`.
// Call `cur.slice(pkt, src)` to obtain a byte slice regardless of whether
// the media object came directly from `src` or was reassembled across payloads.
struct AsfPayload {
    data:           AsfSpan = AsfSpan { .. },
    from_reasm:     bool    = false,
    pts_ms:         u64     = 0,
    media_obj_num:  u32     = 0,
    media_obj_size: u32     = 0,
    stream_number:  u8      = 0,
    keyframe:       bool    = false,
    duration_ms:    u16     = 0,
    packet_index:   u64     = 0,
}

// Lightweight checkpoint of `AsfPacketCursor` scalar state for transactional rollback.
struct AsfCursorCheckpoint {
    done:             bool = false,
    pkt_pos:          i64  = 0,
    pkt_idx:          u64  = 0,
    in_packet:        bool = false,
    pkt_end:          i64  = 0,
    pkt_data_end:     i64  = 0,
    pkt_send_time_ms: u32  = 0,
    pkt_dur_ms:       u16  = 0,
    prop_flags:       u8   = 0,
    multi_payloads:   bool = false,
    payload_len_type: u8   = 0,
    payloads_rem:     u32  = 0,
    payload_pos:      i64  = 0,
    in_compressed:    bool = false,
    comp_pos:         i64  = 0,
    comp_end:         i64  = 0,
    comp_stream:      u8   = 0,
    comp_keyframe:    bool = false,
    comp_obj_num:     u32  = 0,
    comp_pts_ms:      u64  = 0,
    comp_pts_delta:   u8   = 0,
    comp_sub_idx:     u32  = 0,
    reasm_active:     bool = false,
    reasm_stream:     u8   = 0,
    reasm_obj_num:    u32  = 0,
    reasm_obj_size:   u32  = 0,
    reasm_written:    i64  = 0,
    reasm_pts_ms:     u64  = 0,
    reasm_keyframe:   bool = false,
}

// Zero-heap ASF packet and payload cursor supporting single, multiple, compressed,
// fragmented media objects, and Audio Spread descrambling.
struct AsfPacketCursor {
    done:                bool    = false,
    target_stream:       u8      = 0,
    data_packets_offset: i64     = 0,
    data_end:            i64     = -1,
    min_packet_size:     u32     = 0,
    max_packet_size:     u32     = 0,
    total_packets:       u64     = 0,
    preroll_ms:          u64     = 0,
    spread_span:         u8      = 1,
    spread_vpkt:         u16     = 0,
    spread_vchunk:       u16     = 0,
    pkt_pos:             i64     = 0,
    pkt_idx:             u64     = 0,
    in_packet:           bool    = false,
    pkt_end:             i64     = 0,
    pkt_data_end:        i64     = 0,
    pkt_send_time_ms:    u32     = 0,
    pkt_dur_ms:          u16     = 0,
    prop_flags:          u8      = 0,
    multi_payloads:      bool    = false,
    payload_len_type:    u8      = 0,
    payloads_rem:        u32     = 0,
    payload_pos:         i64     = 0,
    in_compressed:       bool    = false,
    comp_pos:            i64     = 0,
    comp_end:            i64     = 0,
    comp_stream:         u8      = 0,
    comp_keyframe:       bool    = false,
    comp_obj_num:        u32     = 0,
    comp_pts_ms:         u64     = 0,
    comp_pts_delta:      u8      = 0,
    comp_sub_idx:        u32     = 0,
    reasm_active:        bool    = false,
    reasm_stream:        u8      = 0,
    reasm_obj_num:       u32     = 0,
    reasm_obj_size:      u32     = 0,
    reasm_written:       i64     = 0,
    reasm_pts_ms:        u64     = 0,
    reasm_keyframe:      bool    = false,
    reasm_buf:           u8[>..] = [],
}

// Returns true when `st` is `AsfStatus.Ok`.
inline fn ok(st: AsfStatus) -> bool {
    return st == AsfStatus.Ok;
}

// Clamps `sp` to `src` bounds and returns a zero-copy byte slice.
checkfree inline fn slice(sp: AsfSpan, src: const u8[:]) -> const u8[:] {
    let n = src.len;
    let lo = clamp(sp.start, 0, n);
    let hi = clamp(sp.end, lo, n);
    guard lo >= 0 && lo <= hi && hi <= n else {
        return src[0..0];
    }
    return src[lo..hi];
}

// Returns the byte length of `sp`.
inline fn len(sp: AsfSpan) -> i64 {
    if sp.end <= sp.start {
        return 0;
    }
    return sp.end - sp.start;
}

// Returns the inline `codec_data` slice parsed from the audio `WAVEFORMATEX`.
fn codec_data_bytes(stream: const AsfAudioStream&) -> const u8[:] {
    return stream.codec_data[..];
}

// Returns the payload byte slice for `pkt` from either `src` (zero-copy) or `cur.reasm_buf`.
fn slice(pkt: AsfPayload, cur: const AsfPacketCursor&, src: const u8[:]) -> const u8[:] {
    if pkt.from_reasm {
        return pkt.data.slice(cur.reasm_buf[..]);
    }
    return pkt.data.slice(src);
}

// ---- Little-Endian & GUID Helpers ------------------------------------------

checkfree inline fn asf_read_le_u16(buf: const u8[:], off: i64) -> u16 {
    guard off >= 0 && off <= buf.len - 2 else { return 0; }
    let b0: u16 = buf[off];
    let b1: u16 = buf[off + 1];
    return b0 | (b1 << 8);
}

checkfree inline fn asf_read_le_u32(buf: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= buf.len - 4 else { return 0; }
    let b0: u32 = buf[off];
    let b1: u32 = buf[off + 1];
    let b2: u32 = buf[off + 2];
    let b3: u32 = buf[off + 3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

checkfree inline fn asf_read_le_u64(buf: const u8[:], off: i64) -> u64 {
    guard off >= 0 && off <= buf.len - 8 else { return 0; }
    let b0: u64 = buf[off];
    let b1: u64 = buf[off + 1];
    let b2: u64 = buf[off + 2];
    let b3: u64 = buf[off + 3];
    let b4: u64 = buf[off + 4];
    let b5: u64 = buf[off + 5];
    let b6: u64 = buf[off + 6];
    let b7: u64 = buf[off + 7];
    return b0
        | (b1 << 8)
        | (b2 << 16)
        | (b3 << 24)
        | (b4 << 32)
        | (b5 << 40)
        | (b6 << 48)
        | (b7 << 56);
}

checkfree inline fn asf_match_guid(buf: const u8[:], off: i64, guid: const u8[16]) -> bool {
    guard off >= 0 && off <= buf.len - 16 else { return false; }
    let win = buf[off..off + 16];
    for i in 16 {
        if win[i] != guid[i] {
            return false;
        }
    }
    return true;
}

checkfree inline fn asf_match_subformat_tail(buf: const u8[:], off: i64) -> bool {
    guard off >= 0 && off <= buf.len - 14 else { return false; }
    let win = buf[off..off + 14];
    for i in 14 {
        if win[i] != ASF_WAV_SUBFORMAT_TAIL[i] {
            return false;
        }
    }
    return true;
}

fn asf_map_audio_codec(tag: u16) -> AsfAudioCodec {
    if tag == ASF_WFMT_WMA_V1 { return AsfAudioCodec.WmaV1; }
    if tag == ASF_WFMT_WMA_V2 { return AsfAudioCodec.WmaV2; }
    if tag == ASF_WFMT_WMA_PRO { return AsfAudioCodec.WmaPro; }
    if tag == ASF_WFMT_WMA_LOSSLESS { return AsfAudioCodec.WmaLossless; }
    if tag == ASF_WFMT_PCM { return AsfAudioCodec.Pcm; }
    if tag == ASF_WFMT_MP3 { return AsfAudioCodec.Mp3; }
    return AsfAudioCodec.Other;
}

// ---- ASF Object & Header Parsers -------------------------------------------

// Probes leading bytes to detect an ASF container (`ASF_Header_Object` GUID).
//
// Example:
//   if kometa::asf_probe(wma_bytes) { ... }
fn asf_probe(src: const u8[:]) -> bool {
    guard src.len >= ASF_HEADER_MIN_SIZE else { return false; }
    guard asf_match_guid(src, 0, ASF_GUID_HEADER) else { return false; }
    let sz = asf_read_le_u64(src, 16);
    return sz >= (ASF_HEADER_MIN_SIZE as! u64) && sz <= ASF_MAX_I64_U64;
}

fn asf_peek_object(
    src:           const u8[:],
    pos:           i64,
    container_end: i64,
    allow_trunc:   bool,
) -> i64, i64, bool, AsfStatus {
    let trunc_st = if allow_trunc { AsfStatus.NeedMore } else { AsfStatus.Invalid };
    guard pos >= 0 && container_end >= pos && container_end <= src.len else {
        return 0, 0, false, AsfStatus.Invalid;
    }
    if pos == container_end {
        return 0, 0, false, AsfStatus.End;
    }
    let avail = container_end - pos;
    guard avail >= ASF_OBJ_HDR_SIZE else {
        return 0, 0, false, trunc_st;
    }
    let sz_u64 = asf_read_le_u64(src, pos + 16);
    if sz_u64 == 0 {
        guard allow_trunc else { return 0, 0, false, AsfStatus.Invalid; }
        return pos + ASF_OBJ_HDR_SIZE, container_end, true, AsfStatus.Ok;
    }
    guard sz_u64 >= (ASF_OBJ_HDR_SIZE as! u64) && sz_u64 <= ASF_MAX_I64_U64 else {
        return 0, 0, false, AsfStatus.Invalid;
    }
    let sz = sz_u64 as! i64;
    guard pos <= (ASF_MAX_I64_U64 as! i64) - sz else {
        return 0, 0, false, AsfStatus.Invalid;
    }
    return pos + ASF_OBJ_HDR_SIZE, pos + sz, false, AsfStatus.Ok;
}

fn asf_parse_file_props(src: const u8[:], p_start: i64, p_end: i64, fp: AsfFileProperties&) -> bool {
    guard p_start >= 0 && p_end <= src.len && p_end - p_start >= 80 else {
        return false;
    }
    let flags = asf_read_le_u32(src, p_start + 64);
    fp.file_size = asf_read_le_u64(src, p_start + 16);
    fp.creation_date = asf_read_le_u64(src, p_start + 24);
    fp.data_packets_count = asf_read_le_u64(src, p_start + 32);
    fp.play_duration_100ns = asf_read_le_u64(src, p_start + 40);
    fp.send_duration_100ns = asf_read_le_u64(src, p_start + 48);
    fp.preroll_ms = asf_read_le_u64(src, p_start + 56);
    fp.flags = flags;
    fp.is_broadcast = (flags & ASF_FILE_FLAG_BROADCAST) != 0;
    fp.is_seekable = (flags & ASF_FILE_FLAG_SEEKABLE) != 0;
    fp.min_packet_size = asf_read_le_u32(src, p_start + 68);
    fp.max_packet_size = asf_read_le_u32(src, p_start + 72);
    fp.max_bitrate = asf_read_le_u32(src, p_start + 76);
    fp.valid = true;
    return true;
}

fn asf_parse_waveformat(src: const u8[:], tsd_start: i64, tsd_len: i64, strm: AsfAudioStream&) -> bool {
    guard tsd_start >= 0 && tsd_len >= 16 && tsd_len <= src.len - tsd_start else {
        return false;
    }
    let raw_tag = asf_read_le_u16(src, tsd_start);
    let ch = asf_read_le_u16(src, tsd_start + 2);
    let sr = asf_read_le_u32(src, tsd_start + 4);
    let avg_bps = asf_read_le_u32(src, tsd_start + 8);
    let blk_align = asf_read_le_u16(src, tsd_start + 12);
    let bps = asf_read_le_u16(src, tsd_start + 14);
    guard ch > 0 && sr > 0 else { return false; }

    var cb_size: i64 = 0;
    if tsd_len >= 18 {
        cb_size = asf_read_le_u16(src, tsd_start + 16);
        guard cb_size <= tsd_len - 18 else { return false; }
    }

    var eff_tag = raw_tag;
    var valid_bps = bps;
    var ch_mask:   u32 = 0;
    var extra_off: i64 = 18;
    var extra_len: i64 = cb_size;

    if raw_tag == ASF_WFMT_EXTENSIBLE {
        guard tsd_len >= 40 && cb_size >= 22 else { return false; }
        valid_bps = asf_read_le_u16(src, tsd_start + 18);
        ch_mask = asf_read_le_u32(src, tsd_start + 20);
        guard asf_match_subformat_tail(src, tsd_start + 26) else { return false; }
        eff_tag = asf_read_le_u16(src, tsd_start + 24);
        extra_off = 40;
        extra_len = cb_size - 22;
    }

    strm.raw_format_tag = raw_tag;
    strm.format_tag = eff_tag;
    strm.codec = asf_map_audio_codec(eff_tag);
    strm.channels = ch;
    strm.sample_rate = sr;
    strm.avg_bytes_per_sec = avg_bps;
    strm.block_align = blk_align;
    strm.bits_per_sample = bps;
    strm.valid_bits_per_sample = valid_bps;
    strm.channel_mask = ch_mask;
    strm.codec_data.clear();
    if extra_len > 0 && tsd_len >= extra_off + extra_len {
        let cs = tsd_start + extra_off;
        let ce = cs + extra_len;
        strm.codec_data_span = AsfSpan { start: cs, end: ce };
        let copy_len = min(extra_len, ASF_MAX_CODEC_DATA);
        strm.codec_data.append(src[cs..cs + copy_len]);
    } else {
        strm.codec_data_span = AsfSpan { .. };
    }
    return true;
}

fn asf_parse_stream_props(src: const u8[:], p_start: i64, p_end: i64, info: AsfContainerInfo&) -> bool {
    guard p_start >= 0 && p_end <= src.len && p_end - p_start >= 54 else {
        return false;
    }
    if !asf_match_guid(src, p_start, ASF_GUID_AUDIO_MEDIA) {
        return true;
    }
    let time_off = asf_read_le_u64(src, p_start + 32);
    let tsd_len_u = asf_read_le_u32(src, p_start + 40);
    let ecd_len_u = asf_read_le_u32(src, p_start + 44);
    let flags = asf_read_le_u16(src, p_start + 48);
    let tsd_len: i64 = tsd_len_u;
    let ecd_len: i64 = ecd_len_u;
    let body_avail = p_end - (p_start + 54);
    guard tsd_len <= body_avail && ecd_len <= body_avail - tsd_len else {
        return false;
    }

    var strm = AsfAudioStream {
        stream_number:     (flags & 0x7F) as! u8,
        encrypted:         (flags & 0x8000) != 0,
        time_offset_100ns: time_off,
        found:             true,
        ..
    };
    guard asf_parse_waveformat(src, p_start + 54, tsd_len, strm) else {
        return false;
    }
    if asf_match_guid(src, p_start + 16, ASF_GUID_AUDIO_SPREAD) && ecd_len >= 5 {
        let ecd_off = p_start + 54 + tsd_len;
        let span = src[ecd_off];
        strm.has_audio_spread = true;
        strm.spread_span = if span == 0 { 1 } else { span };
        strm.spread_virtual_pkt_len = asf_read_le_u16(src, ecd_off + 1);
        strm.spread_virtual_chunk_len = asf_read_le_u16(src, ecd_off + 3);
    }
    if !info.audio.found {
        info.audio = strm;
    }
    return true;
}

struct AsfExtStreamTimes {
    nums:  u16[8] = [0; 8],
    times: u64[8] = [0; 8],
    cnt:   i64    = 0,
}

fn asf_parse_header_ext(
    src:     const u8[:],
    p_start: i64,
    p_end:   i64,
    ext:     AsfExtStreamTimes&,
) -> bool {
    guard p_start >= 0 && p_end <= src.len && p_end - p_start >= 22 else {
        return false;
    }
    let ext_sz: i64 = asf_read_le_u32(src, p_start + 18);
    let data_start = p_start + 22;
    guard ext_sz <= p_end - data_start else { return false; }
    var pos = data_start;
    let data_end = data_start + ext_sz;
    while pos < data_end {
        let cp, ce, unk, st = asf_peek_object(src, pos, data_end, false);
        guard st.ok() && !unk && ce <= data_end else { return false; }
        if asf_match_guid(src, pos, ASF_GUID_EXT_STREAM_PROPS) {
            guard ce - cp >= 64 else { return false; }
            let snum = asf_read_le_u16(src, cp + 48);
            let avg_t = asf_read_le_u64(src, cp + 52);
            if ext.cnt < ASF_MAX_EXT_STREAMS {
                ext.nums[ext.cnt] = snum;
                ext.times[ext.cnt] = avg_t;
                ext.cnt += 1;
            }
        }
        pos = ce;
    }
    return true;
}

fn asf_parse_header_object(src: const u8[:], hdr_end: i64, info: AsfContainerInfo&) -> bool {
    guard hdr_end >= ASF_HEADER_MIN_SIZE && hdr_end <= src.len else { return false; }
    let child_count = asf_read_le_u32(src, 24);
    var ext = AsfExtStreamTimes { .. };

    var pos:    i64 = ASF_HEADER_MIN_SIZE;
    var parsed: u32 = 0;
    while pos < hdr_end && parsed < child_count {
        let cp, ce, unk, st = asf_peek_object(src, pos, hdr_end, false);
        guard st.ok() && !unk && ce <= hdr_end else { return false; }
        if asf_match_guid(src, pos, ASF_GUID_FILE_PROPS) {
            guard asf_parse_file_props(src, cp, ce, info.file_props) else { return false; }
        } else if asf_match_guid(src, pos, ASF_GUID_STREAM_PROPS) {
            guard asf_parse_stream_props(src, cp, ce, info) else { return false; }
        } else if asf_match_guid(src, pos, ASF_GUID_HEADER_EXT) {
            info.has_header_ext = true;
            guard asf_parse_header_ext(src, cp, ce, ext) else { return false; }
        }
        pos = ce;
        parsed += 1;
    }

    if info.audio.found {
        let snum: u16 = info.audio.stream_number;
        for i in ext.cnt {
            if ext.nums[i] == snum {
                info.audio.avg_time_per_frame_100ns = ext.times[i];
                break;
            }
        }
    }
    info.has_header = true;
    info.header_end = hdr_end;
    return info.file_props.valid && info.audio.found;
}

fn asf_parse_simple_index(src: const u8[:], p_start: i64, p_end: i64, idx: AsfSimpleIndex&) -> bool {
    guard p_start >= 0 && p_end <= src.len && p_end - p_start >= 32 else { return false; }
    let interval = asf_read_le_u64(src, p_start + 16);
    let max_pkt = asf_read_le_u32(src, p_start + 24);
    let cnt = asf_read_le_u32(src, p_start + 28);
    let entries_start = p_start + 32;
    let cnt_i64: i64 = cnt;
    guard cnt_i64 <= (p_end - entries_start) / 6 else { return false; }
    idx.interval_100ns = interval;
    idx.max_packet_count = max_pkt;
    idx.entry_count = cnt;
    idx.entries_span = AsfSpan { start: entries_start, end: entries_start + cnt_i64 * 6 };
    idx.valid = true;
    return true;
}

// Parses top-level ASF objects in `src`, extracting `File Properties`, audio
// `Stream Properties` (`WAVEFORMATEX` / `WAVEFORMATEXTENSIBLE`), `Header Extension`,
// `Data Object` offsets, and optional `Simple Index`.
//
// Example:
//   let info, st = kometa::asf_parse(wma_bytes);
//   if st.ok() && info.audio.format_tag == kometa::ASF_WFMT_WMA_V2 { ... }
fn asf_parse(src: const u8[:]) -> AsfContainerInfo, AsfStatus {
    guard src.len >= ASF_HEADER_MIN_SIZE else {
        if src.len == 0 { return AsfContainerInfo { .. }, AsfStatus.NeedMore; }
        let check_len = min(src.len, 16);
        for i in check_len {
            if src[i] != ASF_GUID_HEADER[i] {
                return AsfContainerInfo { .. }, AsfStatus.Invalid;
            }
        }
        return AsfContainerInfo { .. }, AsfStatus.NeedMore;
    }
    guard asf_match_guid(src, 0, ASF_GUID_HEADER) else {
        return AsfContainerInfo { .. }, AsfStatus.Invalid;
    }

    let _, hdr_end, unk, hst = asf_peek_object(src, 0, src.len, true);
    if !hst.ok() { return AsfContainerInfo { .. }, hst; }
    guard !unk && hdr_end >= ASF_HEADER_MIN_SIZE else {
        return AsfContainerInfo { .. }, AsfStatus.Invalid;
    }
    guard hdr_end <= src.len else {
        return AsfContainerInfo { .. }, AsfStatus.NeedMore;
    }

    var info = AsfContainerInfo { .. };
    guard asf_parse_header_object(src, hdr_end, info) else {
        return AsfContainerInfo { .. }, AsfStatus.Invalid;
    }

    if info.file_props.play_duration_100ns > 0 {
        let play_ms = info.file_props.play_duration_100ns / ASF_100NS_PER_MS;
        info.duration_ms = if play_ms > info.file_props.preroll_ms {
            play_ms - info.file_props.preroll_ms
        } else {
            0
        };
    }

    let src_len = src.len;
    var pos = hdr_end;
    while pos < src_len {
        let dp, de, d_unk, dst = asf_peek_object(src, pos, src.len, true);
        if dst == AsfStatus.End { break; }
        if !dst.ok() {
            if info.has_data { return info, AsfStatus.Ok; }
            return AsfContainerInfo { .. }, dst;
        }
        if asf_match_guid(src, pos, ASF_GUID_DATA) {
            if !d_unk && de - pos < ASF_DATA_HDR_SIZE {
                return AsfContainerInfo { .. }, AsfStatus.Invalid;
            }
            if src.len - pos < ASF_DATA_HDR_SIZE {
                return AsfContainerInfo { .. }, AsfStatus.NeedMore;
            }
            let total_pkts = asf_read_le_u64(src, dp + 16);
            info.has_data = true;
            info.data_offset = pos;
            info.data_packets_offset = pos + ASF_DATA_HDR_SIZE;
            info.total_data_packets = total_pkts;
            info.data_end = if d_unk || info.file_props.is_broadcast { -1 } else { de };
            if d_unk || de > src.len {
                break;
            }
        } else if asf_match_guid(src, pos, ASF_GUID_SIMPLE_INDEX) {
            if !d_unk && de <= src.len {
                let _ = asf_parse_simple_index(src, dp, de, info.simple_index);
            }
        } else if d_unk || de > src.len {
            break;
        }
        pos = de;
    }

    guard info.has_data else {
        return AsfContainerInfo { .. }, AsfStatus.NeedMore;
    }
    return info, AsfStatus.Ok;
}

// ---- Packet & Payload Cursor -----------------------------------------------

fn asf_save_cursor(cur: const AsfPacketCursor&) -> AsfCursorCheckpoint {
    return AsfCursorCheckpoint {
        done:             cur.done,
        pkt_pos:          cur.pkt_pos,
        pkt_idx:          cur.pkt_idx,
        in_packet:        cur.in_packet,
        pkt_end:          cur.pkt_end,
        pkt_data_end:     cur.pkt_data_end,
        pkt_send_time_ms: cur.pkt_send_time_ms,
        pkt_dur_ms:       cur.pkt_dur_ms,
        prop_flags:       cur.prop_flags,
        multi_payloads:   cur.multi_payloads,
        payload_len_type: cur.payload_len_type,
        payloads_rem:     cur.payloads_rem,
        payload_pos:      cur.payload_pos,
        in_compressed:    cur.in_compressed,
        comp_pos:         cur.comp_pos,
        comp_end:         cur.comp_end,
        comp_stream:      cur.comp_stream,
        comp_keyframe:    cur.comp_keyframe,
        comp_obj_num:     cur.comp_obj_num,
        comp_pts_ms:      cur.comp_pts_ms,
        comp_pts_delta:   cur.comp_pts_delta,
        comp_sub_idx:     cur.comp_sub_idx,
        reasm_active:     cur.reasm_active,
        reasm_stream:     cur.reasm_stream,
        reasm_obj_num:    cur.reasm_obj_num,
        reasm_obj_size:   cur.reasm_obj_size,
        reasm_written:    cur.reasm_written,
        reasm_pts_ms:     cur.reasm_pts_ms,
        reasm_keyframe:   cur.reasm_keyframe,
    };
}

fn asf_restore_cursor(cur: AsfPacketCursor&, ckpt: const AsfCursorCheckpoint&) {
    cur.done = ckpt.done;
    cur.pkt_pos = ckpt.pkt_pos;
    cur.pkt_idx = ckpt.pkt_idx;
    cur.in_packet = ckpt.in_packet;
    cur.pkt_end = ckpt.pkt_end;
    cur.pkt_data_end = ckpt.pkt_data_end;
    cur.pkt_send_time_ms = ckpt.pkt_send_time_ms;
    cur.pkt_dur_ms = ckpt.pkt_dur_ms;
    cur.prop_flags = ckpt.prop_flags;
    cur.multi_payloads = ckpt.multi_payloads;
    cur.payload_len_type = ckpt.payload_len_type;
    cur.payloads_rem = ckpt.payloads_rem;
    cur.payload_pos = ckpt.payload_pos;
    cur.in_compressed = ckpt.in_compressed;
    cur.comp_pos = ckpt.comp_pos;
    cur.comp_end = ckpt.comp_end;
    cur.comp_stream = ckpt.comp_stream;
    cur.comp_keyframe = ckpt.comp_keyframe;
    cur.comp_obj_num = ckpt.comp_obj_num;
    cur.comp_pts_ms = ckpt.comp_pts_ms;
    cur.comp_pts_delta = ckpt.comp_pts_delta;
    cur.comp_sub_idx = ckpt.comp_sub_idx;
    cur.reasm_active = ckpt.reasm_active;
    cur.reasm_stream = ckpt.reasm_stream;
    cur.reasm_obj_num = ckpt.reasm_obj_num;
    cur.reasm_obj_size = ckpt.reasm_obj_size;
    cur.reasm_written = ckpt.reasm_written;
    cur.reasm_pts_ms = ckpt.reasm_pts_ms;
    cur.reasm_keyframe = ckpt.reasm_keyframe;
}

// Copies all packet cursor state and active fragment bytes from `src_cur` into `dst`.
fn asf_copy_cursor_into(dst: AsfPacketCursor&, src_cur: const AsfPacketCursor&) {
    dst.target_stream = src_cur.target_stream;
    dst.data_packets_offset = src_cur.data_packets_offset;
    dst.data_end = src_cur.data_end;
    dst.min_packet_size = src_cur.min_packet_size;
    dst.max_packet_size = src_cur.max_packet_size;
    dst.total_packets = src_cur.total_packets;
    dst.preroll_ms = src_cur.preroll_ms;
    dst.spread_span = src_cur.spread_span;
    dst.spread_vpkt = src_cur.spread_vpkt;
    dst.spread_vchunk = src_cur.spread_vchunk;
    let saved_ckpt = asf_save_cursor(src_cur);
    asf_restore_cursor(dst, saved_ckpt);
    dst.reasm_buf.clear();
    if src_cur.reasm_active && src_cur.reasm_written > 0 && src_cur.reasm_written <= src_cur.reasm_buf.len {
        dst.reasm_buf.resize(src_cur.reasm_written, 0);
        dst.reasm_buf.copy_from(src_cur.reasm_buf[..src_cur.reasm_written]);
    }
}

// Opens or resets an `AsfPacketCursor` in place over parsed `AsfContainerInfo`,
// keeping any backing capacity on `cur.reasm_buf` without re-allocating.
fn asf_open_packets_into(cur: AsfPacketCursor&, src: const u8[:], info: const AsfContainerInfo&) -> bool {
    guard src.len >= 0 && info.has_data && info.audio.found else {
        return false;
    }
    let empty_ckpt = AsfCursorCheckpoint {};
    asf_restore_cursor(cur, empty_ckpt);
    cur.target_stream = info.audio.stream_number;
    cur.data_packets_offset = info.data_packets_offset;
    cur.data_end = info.data_end;
    cur.min_packet_size = info.file_props.min_packet_size;
    cur.max_packet_size = info.file_props.max_packet_size;
    cur.total_packets = info.total_data_packets;
    cur.preroll_ms = info.file_props.preroll_ms;
    cur.spread_span = if info.audio.has_audio_spread { info.audio.spread_span } else { 1 };
    cur.spread_vpkt = info.audio.spread_virtual_pkt_len;
    cur.spread_vchunk = info.audio.spread_virtual_chunk_len;
    cur.pkt_pos = info.data_packets_offset;
    cur.reasm_buf.clear();
    return true;
}

// Opens a zero-allocation `AsfPacketCursor` over parsed `AsfContainerInfo`.
//
// Example:
//   var cur, ok = kometa::asf_open_packets(wma_bytes, info);
//   assert(ok);
fn asf_open_packets(src: const u8[:], info: const AsfContainerInfo&) -> AsfPacketCursor, bool {
    var cur = AsfPacketCursor { .. };
    if !asf_open_packets_into(cur, src, info) {
        return AsfPacketCursor { .. }, false;
    }
    return cur, true;
}

checkfree fn asf_read_typed_u32(src: const u8[:], pos: i64&, end: i64, len_type: u8, trunc_st: AsfStatus) -> u32, AsfStatus {
    let p = pos;
    if len_type == ASF_LEN_NONE {
        return 0, AsfStatus.Ok;
    }
    if len_type == ASF_LEN_U8 {
        guard p >= 0 && p < end && p < src.len else { return 0, trunc_st; }
        let v: u32 = src[p];
        pos = p + 1;
        return v, AsfStatus.Ok;
    }
    if len_type == ASF_LEN_U16 {
        guard p >= 0 && end - p >= 2 && p <= src.len - 2 else { return 0, trunc_st; }
        let v: u32 = asf_read_le_u16(src, p);
        pos = p + 2;
        return v, AsfStatus.Ok;
    }
    guard p >= 0 && end - p >= 4 && p <= src.len - 4 else { return 0, trunc_st; }
    let v = asf_read_le_u32(src, p);
    pos = p + 4;
    return v, AsfStatus.Ok;
}

fn asf_norm_pts_ms(raw_pts: u32, preroll_ms: u64) -> u64 {
    let p: u64 = raw_pts;
    return if p > preroll_ms { p - preroll_ms } else { 0 };
}

fn asf_descramble_audio_spread(cur: AsfPacketCursor&, total_len: i64) -> bool {
    let span:   i64 = cur.spread_span;
    let vpkt:   i64 = cur.spread_vpkt;
    let vchunk: i64 = cur.spread_vchunk;
    guard span > 1 && vpkt > 0 && vchunk > 0 && (vpkt % vchunk) == 0 else {
        return false;
    }
    guard total_len == span * vpkt && total_len <= ASF_MAX_REASM_BYTES else {
        return false;
    }
    let chunks_per_pkt = vpkt / vchunk;
    guard cur.reasm_buf.len >= total_len else { return false; }
    var scratch: u8[ASF_MAX_REASM_BYTES] = [0; ASF_MAX_REASM_BYTES];
    for i in total_len {
        scratch[i] = cur.reasm_buf[i];
    }
    var dst_off: i64 = 0;
    for c in chunks_per_pkt {
        for r in span {
            let src_off = r * vpkt + c * vchunk;
            for b in vchunk {
                cur.reasm_buf[dst_off + b] = scratch[src_off + b];
            }
            dst_off += vchunk;
        }
    }
    return true;
}

fn asf_enter_packet(cur: AsfPacketCursor&, src: const u8[:]) -> AsfStatus {
    let limit = if cur.data_end >= 0 { min(cur.data_end, src.len) } else { src.len };
    let is_eof_bounded = cur.data_end >= 0 && cur.data_end <= src.len;
    let trunc_st = if is_eof_bounded { AsfStatus.Invalid } else { AsfStatus.NeedMore };

    if cur.data_end >= 0 && cur.pkt_pos >= cur.data_end {
        cur.done = true;
        return AsfStatus.End;
    }
    if cur.total_packets > 0 && cur.pkt_idx >= cur.total_packets {
        cur.done = true;
        return AsfStatus.End;
    }
    if cur.pkt_pos == src.len {
        if cur.data_end < 0 || cur.total_packets == 0 {
            cur.done = true;
            return AsfStatus.End;
        }
        return AsfStatus.NeedMore;
    }
    guard cur.pkt_pos >= 0 && cur.pkt_pos < limit else {
        return AsfStatus.Invalid;
    }

    var p = cur.pkt_pos;
    let first = src[p];
    if (first & 0x80) != 0 {
        // Error correction data present.
        guard (first & 0x60) == 0 else { return AsfStatus.Invalid; }
        let ec_len: i64 = first & 0x0F;
        p += 1;
        guard limit - p >= ec_len + 2 else { return trunc_st; }
        p += ec_len;
    }

    guard limit - p >= 2 else { return trunc_st; }
    let len_flags = src[p];
    let prop_flags = src[p + 1];
    p += 2;

    let multi = (len_flags & 0x01) != 0;
    let seq_type: u8 = (len_flags >> 1) & 0x03;
    let pad_type: u8 = (len_flags >> 3) & 0x03;
    let pkt_type: u8 = (len_flags >> 5) & 0x03;

    let decl_pkt_len, st_pl = asf_read_typed_u32(src, p, limit, pkt_type, trunc_st);
    if !st_pl.ok() { return st_pl; }
    let _, st_sq = asf_read_typed_u32(src, p, limit, seq_type, trunc_st);
    if !st_sq.ok() { return st_sq; }
    let pad_len_u, st_pd = asf_read_typed_u32(src, p, limit, pad_type, trunc_st);
    if !st_pd.ok() { return st_pd; }

    guard limit - p >= 6 && p <= src.len - 6 else { return trunc_st; }
    let send_ms = asf_read_le_u32(src, p);
    let dur_ms = asf_read_le_u16(src, p + 4);
    p += 6;

    var pkt_len: i64 = decl_pkt_len;
    if pkt_type == ASF_LEN_NONE || pkt_len == 0 {
        pkt_len = cur.max_packet_size;
    }
    guard pkt_len > 0 else { return AsfStatus.Invalid; }
    let pkt_end = cur.pkt_pos + pkt_len;
    guard pkt_end <= limit else { return trunc_st; }

    let pad_len: i64 = pad_len_u;
    let hdr_consumed = p - cur.pkt_pos;
    guard pad_len >= 0 && pad_len <= pkt_len - hdr_consumed else {
        return AsfStatus.Invalid;
    }
    let pkt_data_end = pkt_end - pad_len;

    var pay_cnt:      u32 = 1;
    var pay_len_type: u8  = ASF_LEN_NONE;
    if multi {
        guard p < pkt_data_end && p < src.len else { return AsfStatus.Invalid; }
        let pf = src[p];
        p += 1;
        pay_cnt = pf & 0x3F;
        pay_len_type = (pf >> 6) & 0x03;
        guard pay_cnt > 0 && pay_len_type != ASF_LEN_NONE else {
            return AsfStatus.Invalid;
        }
    }

    cur.in_packet = true;
    cur.pkt_end = pkt_end;
    cur.pkt_data_end = pkt_data_end;
    cur.pkt_send_time_ms = send_ms;
    cur.pkt_dur_ms = dur_ms;
    cur.prop_flags = prop_flags;
    cur.multi_payloads = multi;
    cur.payload_len_type = pay_len_type;
    cur.payloads_rem = pay_cnt;
    cur.payload_pos = p;
    return AsfStatus.Ok;
}

checkfree inline fn asf_comp_pts(base_ms: u64, idx: u32, delta_ms: u32) -> u64 {
    let delta_u64: u64 = delta_ms;
    let idx_u64:   u64 = idx;
    return base_ms + idx_u64 * delta_u64;
}

fn asf_step_payload(cur: AsfPacketCursor&, src: const u8[:]) -> AsfPayload, AsfStatus {
    loop {
        if cur.in_compressed {
            if cur.comp_pos >= cur.comp_end {
                cur.in_compressed = false;
                continue;
            }
            guard cur.comp_pos >= 0 && cur.comp_pos < cur.comp_end && cur.comp_pos < src.len else {
                return AsfPayload { .. }, AsfStatus.Invalid;
            }
            let sub_len: i64 = src[cur.comp_pos];
            let sub_start = cur.comp_pos + 1;
            let sub_end = sub_start + sub_len;
            guard sub_end <= cur.comp_end && sub_end <= src.len else {
                return AsfPayload { .. }, AsfStatus.Invalid;
            }
            cur.comp_pos = sub_end;
            let idx = cur.comp_sub_idx;
            cur.comp_sub_idx += 1;

            if cur.target_stream != 0 && cur.comp_stream != cur.target_stream {
                continue;
            }
            let pts = asf_comp_pts(cur.comp_pts_ms, idx, cur.comp_pts_delta);
            return AsfPayload {
                data:           AsfSpan { start: sub_start, end: sub_end },
                from_reasm:     false,
                pts_ms:         pts,
                media_obj_num:  cur.comp_obj_num + idx,
                media_obj_size: sub_len as! u32,
                stream_number:  cur.comp_stream,
                keyframe:       cur.comp_keyframe,
                duration_ms:    cur.pkt_dur_ms,
                packet_index:   cur.pkt_idx,
            }, AsfStatus.Ok;
        }

        if !cur.in_packet {
            let st_pkt = asf_enter_packet(cur, src);
            if !st_pkt.ok() {
                return AsfPayload { .. }, st_pkt;
            }
            continue;
        }

        if cur.payloads_rem == 0 {
            cur.in_packet = false;
            cur.pkt_pos = cur.pkt_end;
            cur.pkt_idx += 1;
            continue;
        }

        var p = cur.payload_pos;
        let p_end = cur.pkt_data_end;
        let strm_type: u8 = (cur.prop_flags >> 6) & 0x03;
        let obj_type:  u8 = (cur.prop_flags >> 4) & 0x03;
        let off_type:  u8 = (cur.prop_flags >> 2) & 0x03;
        let repl_type: u8 = cur.prop_flags & 0x03;

        let strm_raw, st_s = asf_read_typed_u32(src, p, p_end, strm_type, AsfStatus.Invalid);
        if !st_s.ok() { return AsfPayload { .. }, AsfStatus.Invalid; }
        let strm_num: u8 = (strm_raw & 0x7F) as! u8;
        let keyframe = (strm_raw & 0x80) != 0;

        let obj_num, st_o = asf_read_typed_u32(src, p, p_end, obj_type, AsfStatus.Invalid);
        if !st_o.ok() { return AsfPayload { .. }, AsfStatus.Invalid; }
        let obj_off_u, st_off = asf_read_typed_u32(src, p, p_end, off_type, AsfStatus.Invalid);
        if !st_off.ok() { return AsfPayload { .. }, AsfStatus.Invalid; }
        let repl_len_u, st_rl = asf_read_typed_u32(src, p, p_end, repl_type, AsfStatus.Invalid);
        if !st_rl.ok() { return AsfPayload { .. }, AsfStatus.Invalid; }
        let repl_len: i64 = repl_len_u;

        // Compressed payload format (`replicated_data_length == 1`).
        if repl_len == 1 {
            guard p < p_end && p < src.len else { return AsfPayload { .. }, AsfStatus.Invalid; }
            let pts_delta = src[p];
            p += 1;
            var total_comp_len: i64 = 0;
            if cur.multi_payloads {
                let cl_u, st_cl = asf_read_typed_u32(src, p, p_end, cur.payload_len_type, AsfStatus.Invalid);
                if !st_cl.ok() { return AsfPayload { .. }, AsfStatus.Invalid; }
                total_comp_len = cl_u;
            } else {
                total_comp_len = p_end - p;
            }
            guard total_comp_len >= 0 && total_comp_len <= p_end - p && p + total_comp_len <= src.len else {
                return AsfPayload { .. }, AsfStatus.Invalid;
            }
            cur.payload_pos = p + total_comp_len;
            cur.payloads_rem -= 1;
            cur.in_compressed = true;
            cur.comp_pos = p;
            cur.comp_end = p + total_comp_len;
            cur.comp_stream = strm_num;
            cur.comp_keyframe = keyframe;
            cur.comp_obj_num = obj_num;
            cur.comp_pts_ms = asf_norm_pts_ms(obj_off_u, cur.preroll_ms);
            cur.comp_pts_delta = pts_delta;
            cur.comp_sub_idx = 0;
            continue;
        }

        guard repl_len <= p_end - p && p + repl_len <= src.len else {
            return AsfPayload { .. }, AsfStatus.Invalid;
        }
        var obj_size:   u32  = 0;
        var raw_pts_ms: u32  = 0;
        var has_pts:    bool = false;
        if repl_len >= 8 {
            obj_size = asf_read_le_u32(src, p);
            raw_pts_ms = asf_read_le_u32(src, p + 4);
            has_pts = true;
        }
        p += repl_len;

        var pay_len: i64 = 0;
        if cur.multi_payloads {
            let pl_u, st_pl = asf_read_typed_u32(src, p, p_end, cur.payload_len_type, AsfStatus.Invalid);
            if !st_pl.ok() { return AsfPayload { .. }, AsfStatus.Invalid; }
            pay_len = pl_u;
        } else {
            pay_len = p_end - p;
        }
        guard pay_len >= 0 && pay_len <= p_end - p && p + pay_len <= src.len else {
            return AsfPayload { .. }, AsfStatus.Invalid;
        }
        let pay_start = p;
        let pay_end = p + pay_len;
        cur.payload_pos = pay_end;
        cur.payloads_rem -= 1;

        if cur.target_stream != 0 && strm_num != cur.target_stream {
            continue;
        }
        if obj_size == 0 {
            obj_size = pay_len as! u32;
        }
        let pts_ms = if has_pts { asf_norm_pts_ms(raw_pts_ms, cur.preroll_ms) } else { cur.pkt_send_time_ms };

        let obj_off:       i64 = obj_off_u;
        let obj_sz_i64:    i64 = obj_size;
        let spread_span_i: i64 = cur.spread_span;
        let spread_vpkt_i: i64 = cur.spread_vpkt;
        let need_spread = cur.spread_span > 1
            && cur.spread_vpkt > 0
            && cur.spread_vchunk > 0
            && obj_sz_i64 == spread_span_i * spread_vpkt_i;

        if obj_off == 0 && pay_len == obj_sz_i64 && !need_spread {
            cur.reasm_active = false;
            return AsfPayload {
                data:           AsfSpan { start: pay_start, end: pay_end },
                from_reasm:     false,
                pts_ms:         pts_ms,
                media_obj_num:  obj_num,
                media_obj_size: obj_size,
                stream_number:  strm_num,
                keyframe:       keyframe,
                duration_ms:    cur.pkt_dur_ms,
                packet_index:   cur.pkt_idx,
            }, AsfStatus.Ok;
        }

        // Fragmented Media Object assembly (or Audio Spread descrambling).
        guard obj_sz_i64 > 0 && obj_sz_i64 <= ASF_MAX_REASM_BYTES else {
            return AsfPayload { .. }, AsfStatus.Invalid;
        }
        guard obj_off >= 0 && obj_off <= obj_sz_i64 - pay_len else {
            return AsfPayload { .. }, AsfStatus.Invalid;
        }

        if obj_off == 0 || !cur.reasm_active || cur.reasm_stream != strm_num || cur.reasm_obj_num != obj_num {
            guard obj_off == 0 else {
                // Mid-object fragment without start; skip cleanly until next object starts.
                continue;
            }
            cur.reasm_active = true;
            cur.reasm_stream = strm_num;
            cur.reasm_obj_num = obj_num;
            cur.reasm_obj_size = obj_size;
            cur.reasm_written = 0;
            cur.reasm_pts_ms = pts_ms;
            cur.reasm_keyframe = keyframe;
        }

        if cur.reasm_buf.len < obj_sz_i64 {
            cur.reasm_buf.resize(obj_sz_i64, 0);
        }
        for i in pay_len {
            cur.reasm_buf[obj_off + i] = src[pay_start + i];
        }
        if obj_off + pay_len > cur.reasm_written {
            cur.reasm_written = obj_off + pay_len;
        }

        if cur.reasm_written >= obj_sz_i64 {
            cur.reasm_active = false;
            if need_spread {
                if !asf_descramble_audio_spread(cur, obj_sz_i64) {
                    return AsfPayload { .. }, AsfStatus.Invalid;
                }
            }
            return AsfPayload {
                data:           AsfSpan { start: 0, end: obj_sz_i64 },
                from_reasm:     true,
                pts_ms:         cur.reasm_pts_ms,
                media_obj_num:  cur.reasm_obj_num,
                media_obj_size: cur.reasm_obj_size,
                stream_number:  cur.reasm_stream,
                keyframe:       cur.reasm_keyframe,
                duration_ms:    cur.pkt_dur_ms,
                packet_index:   cur.pkt_idx,
            }, AsfStatus.Ok;
        }
    }
}

// Advances `cur` to the next complete audio track payload in `src`.
// Rolls `cur` back transactionally on `NeedMore` or `Invalid`.
//
// Example:
//   loop {
//       let pkt, st = cur.next(asf_bytes);
//       if st == kometa::AsfStatus.End { break; }
//       guard st.ok() else { break; }
//       let raw = pkt.slice(cur, asf_bytes);
//   }
fn next(cur: AsfPacketCursor&, src: const u8[:]) -> AsfPayload, AsfStatus {
    let saved = asf_save_cursor(cur);
    var committed = false;
    defer if !committed {
        asf_restore_cursor(cur, saved);
    }

    if cur.done {
        committed = true;
        return AsfPayload { .. }, AsfStatus.End;
    }
    let pkt, st = asf_step_payload(cur, src);
    if st == AsfStatus.Ok || st == AsfStatus.End {
        committed = true;
    }
    return pkt, st;
}

// Advances `cur` like `next`, preserving completed-packet progress across `NeedMore`
// for progressive callers feeding growing buffers.
fn next_incremental(cur: AsfPacketCursor&, src: const u8[:]) -> AsfPayload, AsfStatus {
    let saved = asf_save_cursor(cur);
    var committed = false;
    defer if !committed {
        asf_restore_cursor(cur, saved);
    }

    if cur.done {
        committed = true;
        return AsfPayload { .. }, AsfStatus.End;
    }
    let pkt, st = asf_step_payload(cur, src);
    if st != AsfStatus.Invalid {
        committed = true;
    }
    return pkt, st;
}

// ---- Seeking (Simple Index & avg_bytes_per_sec fallback) -------------------

fn asf_advance_var_packets(cur: AsfPacketCursor&, src: const u8[:], max_pkts: i64) -> i64, bool {
    var entered: i64 = 0;
    while entered < max_pkts {
        let st = asf_enter_packet(cur, src);
        if st == AsfStatus.End {
            return entered, true;
        }
        guard st.ok() else {
            return entered, false;
        }
        cur.in_packet = false;
        cur.pkt_pos = cur.pkt_end;
        entered += 1;
    }
    return entered, true;
}

fn asf_seek_packet_index(cur: AsfPacketCursor&, src: const u8[:], info: const AsfContainerInfo&, pkt_idx: u64) -> bool {
    let fixed_sz: i64 = info.file_props.max_packet_size;
    if fixed_sz > 0 && info.file_props.min_packet_size == info.file_props.max_packet_size {
        let pkt_u64 = pkt_idx;
        let sz_u64: u64 = fixed_sz as! u64;
        guard pkt_u64 <= ASF_MAX_I64_U64 / sz_u64 else { return false; }
        let byte_off = info.data_packets_offset + ((pkt_u64 * sz_u64) as! i64);
        let limit = if info.data_end >= 0 { min(info.data_end, src.len) } else { src.len };
        guard byte_off >= info.data_packets_offset && byte_off <= limit else { return false; }
        cur.pkt_pos = byte_off;
        cur.pkt_idx = pkt_idx;
        cur.in_packet = false;
        cur.in_compressed = false;
        cur.reasm_active = false;
        cur.done = byte_off == limit;
        return true;
    }

    // Variable packet size: step packet headers from start up to `pkt_idx`.
    cur.pkt_pos = info.data_packets_offset;
    cur.pkt_idx = 0;
    cur.in_packet = false;
    cur.in_compressed = false;
    cur.reasm_active = false;
    cur.done = false;
    let max_pkts: i64 = if pkt_idx <= ASF_MAX_I64_U64 { pkt_idx as! i64 } else { ASF_MAX_I64_U64 as! i64 };
    let entered, ok_scan = asf_advance_var_packets(cur, src, max_pkts);
    cur.pkt_idx = entered as! u64;
    return ok_scan;
}

// Computes a packet-aligned starting byte offset for `target_ms` using `Simple Index`
// when available, or `avg_bytes_per_sec` / `duration_ms` estimation otherwise.
//
// Example:
//   let off, pkt_idx, ok = kometa::asf_seek_byte_offset(src, info, 1500);
fn asf_seek_byte_offset(src: const u8[:], info: const AsfContainerInfo&, target_ms: u64) -> i64, u64, bool {
    guard info.has_data && info.audio.found else { return 0, 0, false; }

    let target_pkt: u64 = if info.simple_index.valid && info.simple_index.entry_count > 0 && info.simple_index.interval_100ns > 0 {
        let target_100ns = target_ms * ASF_100NS_PER_MS;
        let idx_u64 = target_100ns / info.simple_index.interval_100ns;
        let max_idx:   u64 = info.simple_index.entry_count - 1;
        let entry_idx: i64 = min(idx_u64, max_idx) as! i64;
        let off = info.simple_index.entries_span.start + entry_idx * 6;
        guard off >= 0 && off <= info.simple_index.entries_span.end - 6 && off <= src.len - 6 else {
            return 0, 0, false;
        }
        let pkt_u32: u64 = asf_read_le_u32(src, off);
        pkt_u32
    } else if info.file_props.max_packet_size > 0 && info.audio.avg_bytes_per_sec > 0 {
        let avg_bps: u64 = info.audio.avg_bytes_per_sec;
        let pkt_sz:  u64 = info.file_props.max_packet_size;
        let est_bytes = (target_ms * avg_bps) / 1000;
        let est_pkt = est_bytes / pkt_sz;
        if info.total_data_packets > 0 && est_pkt >= info.total_data_packets {
            info.total_data_packets - 1
        } else {
            est_pkt
        }
    } else if info.duration_ms > 0 && info.total_data_packets > 0 {
        let est_pkt = (target_ms * info.total_data_packets) / info.duration_ms;
        if est_pkt >= info.total_data_packets {
            info.total_data_packets - 1
        } else {
            est_pkt
        }
    } else {
        0
    };

    let fixed_sz: i64 = info.file_props.max_packet_size;
    if fixed_sz > 0 {
        let sz_u64: u64 = fixed_sz as! u64;
        guard target_pkt <= ASF_MAX_I64_U64 / sz_u64 else { return 0, 0, false; }
        let off = info.data_packets_offset + ((target_pkt * sz_u64) as! i64);
        return off, target_pkt, true;
    }
    return info.data_packets_offset, target_pkt, true;
}

struct AsfSeekBest {
    ckpt:   AsfCursorCheckpoint = AsfCursorCheckpoint { .. },
    pts_ms: u64                 = 0,
    has:    bool                = false,
}

fn asf_seek_packet_i64(cur: AsfPacketCursor&, src: const u8[:], info: const AsfContainerInfo&, pkt_idx: i64) -> bool {
    return pkt_idx >= 0 && asf_seek_packet_index(cur, src, info, pkt_idx as! u64);
}

fn asf_pts_gt(pts_ms: u64, target_ms: u64) -> bool {
    return pts_ms > target_ms;
}

fn asf_seek_step_best(pts_ms: u64, target_ms: u64, best: AsfSeekBest&) -> i64 {
    if pts_ms <= target_ms {
        if !best.has || pts_ms >= best.pts_ms {
            best.pts_ms = pts_ms;
            best.has = true;
            return 1;
        }
        return 0;
    }
    return -1;
}

// Seeks `cur` to the ASF payload covering `target_ms` using `Simple Index` when present
// or `avg_bytes_per_sec` packet-aligned estimation followed by fine PTS scan.
// Rolls `cur` back on error.
//
// Example:
//   assert(kometa::asf_seek_time_ms(cur, asf_bytes, info, 150));
//   let pkt, st = cur.next(asf_bytes);
fn asf_seek_time_ms(cur: AsfPacketCursor&, src: const u8[:], info: const AsfContainerInfo&, target_ms: u64) -> bool {
    let saved = asf_save_cursor(cur);
    var committed = false;
    defer if !committed {
        asf_restore_cursor(cur, saved);
    }

    var work, ok_open = asf_open_packets(src, info);
    guard ok_open else { return false; }

    if target_ms == 0 {
        asf_copy_cursor_into(cur, work);
        committed = true;
        return true;
    }
    if info.duration_ms > 0 && target_ms >= info.duration_ms {
        work.done = true;
        asf_copy_cursor_into(cur, work);
        committed = true;
        return true;
    }

    let _, est_pkt, ok_off = asf_seek_byte_offset(src, info, target_ms);
    guard ok_off else { return false; }

    var start_pkt: i64 = if est_pkt <= ASF_MAX_I64_U64 { est_pkt as! i64 } else { ASF_MAX_I64_U64 as! i64 };
    // Step back up to 2 packets when fixed-size to bracket exact target_ms against preroll/VBR jitter.
    if info.file_props.min_packet_size == info.file_props.max_packet_size && start_pkt > 0 {
        start_pkt = if start_pkt > 2 { start_pkt - 2 } else { 0 };
    }

    loop {
        guard asf_seek_packet_i64(work, src, info, start_pkt) else { return false; }
        let ck = asf_save_cursor(work);
        let first_pkt, first_st = asf_step_payload(work, src);
        asf_restore_cursor(work, ck);
        if first_st == AsfStatus.Ok && asf_pts_gt(first_pkt.pts_ms, target_ms) && start_pkt > 0 {
            start_pkt = if start_pkt > 4 { start_pkt - 4 } else { 0 };
            continue;
        }
        break;
    }

    var best = AsfSeekBest { ckpt: asf_save_cursor(work), .. };

    loop {
        let prev_ckpt = asf_save_cursor(work);
        let pkt, st = asf_step_payload(work, src);
        if st == AsfStatus.End {
            if best.has {
                asf_restore_cursor(work, best.ckpt);
            }
            asf_copy_cursor_into(cur, work);
            committed = true;
            return true;
        }
        guard st.ok() else {
            if st == AsfStatus.NeedMore && best.has {
                asf_restore_cursor(work, best.ckpt);
                asf_copy_cursor_into(cur, work);
                committed = true;
                return true;
            }
            return false;
        }
        let act = asf_seek_step_best(pkt.pts_ms, target_ms, best);
        if act > 0 {
            best.ckpt = prev_ckpt;
        } else if act < 0 {
            if best.has {
                asf_restore_cursor(work, best.ckpt);
            } else {
                asf_restore_cursor(work, prev_ckpt);
            }
            asf_copy_cursor_into(cur, work);
            committed = true;
            return true;
        }
    }
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Thin compatibility facade over `goose-etch` RFC 3533 Ogg page scanning,
// CRC-32 verification/writing, BOS codec detection, and Vorbis comment iteration.
namespace kometa;

import etch;

const OGG_CAPTURE_PATTERN: const u8[:] = etch::OGG_CAPTURE_PATTERN;
const OGG_MIN_HEADER_LEN:  i64         = etch::OGG_MIN_HEADER_LEN;
const OGG_FLAG_CONTINUED:  u8          = etch::OGG_FLAG_CONTINUED;
const OGG_FLAG_BOS:        u8          = etch::OGG_FLAG_BOS;
const OGG_FLAG_EOS:        u8          = etch::OGG_FLAG_EOS;
const OGG_CRC_POLY:        u32         = 0x04C11DB7;

const OGG_STREAM_STRUCTURE_VERSION: u8    = 0;
const OGG_HEADER_VERSION_OFFSET:    i64   = 4;
const OGG_HEADER_FLAGS_OFFSET:      i64   = 5;
const OGG_HEADER_GRANULE_OFFSET:    i64   = 6;
const OGG_HEADER_SERIAL_OFFSET:     i64   = 14;
const OGG_HEADER_SEQ_OFFSET:        i64   = 18;
const OGG_HEADER_CRC_OFFSET:        i64   = 22;
const OGG_HEADER_CRC_END:           i64   = 26;
const OGG_HEADER_SEGMENTS_OFFSET:   i64   = 26;
const OGG_CAPTURE_LEN:              i64   = 4;
const OGG_ZERO_CRC_BYTES:           u8[4] = [0, 0, 0, 0];

const OGG_OPUS_HEAD_MAGIC:      const u8[:] = etch::OGG_OPUS_HEAD_MAGIC;
const OGG_OPUS_TAGS_MAGIC:      const u8[:] = etch::OGG_OPUS_TAGS_MAGIC;
const OGG_VORBIS_ID_MAGIC:      const u8[:] = etch::OGG_VORBIS_ID_MAGIC;
const OGG_VORBIS_COMMENT_MAGIC: const u8[:] = etch::OGG_VORBIS_COMMENT_MAGIC;
const OGG_FLAC_BOS_MAGIC:       const u8[:] = etch::OGG_FLAC_BOS_MAGIC;

// RFC 3533 direct MSB-first CRC-32 lookup table (polynomial 0x04C11DB7, init 0, final XOR 0).
const OGG_CRC_TABLE: u32[256] = etch::CRC32_OGG_TABLE;

// Codec identified from the first packet on an Ogg BOS page.
enum OggCodec {
    Unknown,
    Opus,
    Vorbis,
    Flac,
}

// Result status of scanning for an Ogg page via `ogg_next_page`.
enum OggPageStatus {
    Found,
    NeedMore,
    BadCrc,
    Invalid,
}

// Parsed RFC 3533 Ogg page header and byte extents inside the source buffer.
struct OggPage {
    offset:        i64 = 0,
    header_len:    i64 = 0,
    body_len:      i64 = 0,
    total_len:     i64 = 0,
    flags:         u8  = 0,
    granule_pos:   u64 = 0,
    serial:        u32 = 0,
    seq_num:       u32 = 0,
    checksum:      u32 = 0,
    segment_count: u8  = 0,
}

// Borrowed byte offsets for one `"KEY=VALUE"` Vorbis comment entry within the packet body.
struct OggTagSpan {
    key_start: i64 = 0,
    key_end:   i64 = 0,
    val_start: i64 = 0,
    val_end:   i64 = 0,
}

// Zero-copy cursor iterating over an `"OpusTags"` or `"\x03vorbis"` comment packet body.
struct OggCommentCursor {
    pos:          i64  = 0,
    remaining:    u32  = 0,
    vendor_start: i64  = 0,
    vendor_end:   i64  = 0,
    valid:        bool = false,
}

// Updates a running direct MSB-first RFC 3533 Ogg CRC-32 state (`seed` starts at 0).
checkfree fn ogg_crc32_update(seed: u32, data: const u8[:]) -> u32 {
    return etch::crc32_ogg_update(seed, data);
}

// Computes the RFC 3533 direct MSB-first CRC-32 of `data` (poly 0x04C11DB7, init 0, xorout 0).
checkfree fn ogg_crc32(data: const u8[:]) -> u32 {
    return etch::crc32_ogg(data);
}

// Verifies the RFC 3533 CRC-32 of a complete Ogg page without mutating `page`.
fn ogg_verify_page_crc(page: const u8[:]) -> bool {
    return etch::ogg_verify_page_crc(page);
}

// Computes and writes the RFC 3533 CRC-32 into bytes `[22..26]` of `page`.
fn ogg_write_page_crc(page: u8[:]) -> bool {
    return etch::ogg_write_page_crc(page);
}

// Scans `buf` from `start_pos` for `"OggS"` and validates and returns one complete page.
fn ogg_next_page(buf: const u8[:], start_pos: i64) -> OggPage, OggPageStatus {
    let ep, est = etch::ogg_next_page(buf, start_pos);
    let page = OggPage {
        offset:        ep.offset,
        header_len:    ep.header_len,
        body_len:      ep.body_len,
        total_len:     ep.total_len,
        flags:         ep.flags,
        granule_pos:   ep.granule_pos,
        serial:        ep.serial,
        seq_num:       ep.seq_num,
        checksum:      ep.checksum,
        segment_count: ep.segment_count,
    };
    let st = match est {
        Found => OggPageStatus.Found,
        NeedMore => OggPageStatus.NeedMore,
        BadCrc => OggPageStatus.BadCrc,
        Invalid => OggPageStatus.Invalid,
    };
    return page, st;
}

// Identifies the codec from the beginning-of-stream (BOS) packet body.
fn ogg_identify_bos_codec(body: const u8[:]) -> OggCodec {
    return match etch::ogg_identify_bos_codec(body) {
        Opus => OggCodec.Opus,
        Vorbis => OggCodec.Vorbis,
        Flac => OggCodec.Flac,
        Unknown => OggCodec.Unknown,
    };
}

// Opens an `"OpusTags"` or `"\x03vorbis"` comment packet body for zero-copy tag iteration.
fn ogg_open_comments(body: const u8[:]) -> OggCommentCursor, bool {
    let ec, ok = etch::ogg_open_comments(body);
    return OggCommentCursor {
        pos:          ec.pos,
        remaining:    ec.remaining,
        vendor_start: ec.vendor_start,
        vendor_end:   ec.vendor_end,
        valid:        ec.valid,
    }, ok;
}

// Advances `cur` to the next `"KEY=VALUE"` Vorbis comment span inside `body`.
fn next(cur: OggCommentCursor&, body: const u8[:]) -> OggTagSpan, bool {
    var ec = etch::OggCommentCursor {
        pos:          cur.pos,
        remaining:    cur.remaining,
        vendor_start: cur.vendor_start,
        vendor_end:   cur.vendor_end,
        valid:        cur.valid,
    };
    let sp, ok = ec.next(body);
    cur.pos = ec.pos;
    cur.remaining = ec.remaining;
    cur.vendor_start = ec.vendor_start;
    cur.vendor_end = ec.vendor_end;
    cur.valid = ec.valid;
    return OggTagSpan {
        key_start: sp.key_start,
        key_end:   sp.key_end,
        val_start: sp.val_start,
        val_end:   sp.val_end,
    }, ok;
}

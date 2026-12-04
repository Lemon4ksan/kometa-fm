// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation Ogg container page scanner (RFC 3533), CRC-32
// verifier, BOS codec detector, and Opus/Vorbis comment cursor.
namespace kometa;

import std;

const OGG_CAPTURE_PATTERN: const u8[:] = "OggS";
const OGG_MIN_HEADER_LEN:  i64         = 27;
const OGG_FLAG_CONTINUED:  u8          = 0x01;
const OGG_FLAG_BOS:        u8          = 0x02;
const OGG_FLAG_EOS:        u8          = 0x04;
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

const OGG_OPUS_HEAD_MAGIC:      const u8[:] = "OpusHead";
const OGG_OPUS_TAGS_MAGIC:      const u8[:] = "OpusTags";
const OGG_VORBIS_ID_MAGIC:      const u8[:] = "\x01vorbis";
const OGG_VORBIS_COMMENT_MAGIC: const u8[:] = "\x03vorbis";
const OGG_FLAC_BOS_MAGIC:       const u8[:] = "\x7fFLAC";

// RFC 3533 direct MSB-first CRC-32 lookup table (polynomial 0x04C11DB7, init 0, final XOR 0).
const OGG_CRC_TABLE: u32[256] = [
    0x00000000, 0x04C11DB7, 0x09823B6E, 0x0D4326D9, 0x130476DC, 0x17C56B6B, 0x1A864DB2, 0x1E475005,
    0x2608EDB8, 0x22C9F00F, 0x2F8AD6D6, 0x2B4BCB61, 0x350C9B64, 0x31CD86D3, 0x3C8EA00A, 0x384FBDBD,
    0x4C11DB70, 0x48D0C6C7, 0x4593E01E, 0x4152FDA9, 0x5F15ADAC, 0x5BD4B01B, 0x569796C2, 0x52568B75,
    0x6A1936C8, 0x6ED82B7F, 0x639B0DA6, 0x675A1011, 0x791D4014, 0x7DDC5DA3, 0x709F7B7A, 0x745E66CD,
    0x9823B6E0, 0x9CE2AB57, 0x91A18D8E, 0x95609039, 0x8B27C03C, 0x8FE6DD8B, 0x82A5FB52, 0x8664E6E5,
    0xBE2B5B58, 0xBAEA46EF, 0xB7A96036, 0xB3687D81, 0xAD2F2D84, 0xA9EE3033, 0xA4AD16EA, 0xA06C0B5D,
    0xD4326D90, 0xD0F37027, 0xDDB056FE, 0xD9714B49, 0xC7361B4C, 0xC3F706FB, 0xCEB42022, 0xCA753D95,
    0xF23A8028, 0xF6FB9D9F, 0xFBB8BB46, 0xFF79A6F1, 0xE13EF6F4, 0xE5FFEB43, 0xE8BCCD9A, 0xEC7DD02D,
    0x34867077, 0x30476DC0, 0x3D044B19, 0x39C556AE, 0x278206AB, 0x23431B1C, 0x2E003DC5, 0x2AC12072,
    0x128E9DCF, 0x164F8078, 0x1B0CA6A1, 0x1FCDBB16, 0x018AEB13, 0x054BF6A4, 0x0808D07D, 0x0CC9CDCA,
    0x7897AB07, 0x7C56B6B0, 0x71159069, 0x75D48DDE, 0x6B93DDDB, 0x6F52C06C, 0x6211E6B5, 0x66D0FB02,
    0x5E9F46BF, 0x5A5E5B08, 0x571D7DD1, 0x53DC6066, 0x4D9B3063, 0x495A2DD4, 0x44190B0D, 0x40D816BA,
    0xACA5C697, 0xA864DB20, 0xA527FDF9, 0xA1E6E04E, 0xBFA1B04B, 0xBB60ADFC, 0xB6238B25, 0xB2E29692,
    0x8AAD2B2F, 0x8E6C3698, 0x832F1041, 0x87EE0DF6, 0x99A95DF3, 0x9D684044, 0x902B669D, 0x94EA7B2A,
    0xE0B41DE7, 0xE4750050, 0xE9362689, 0xEDF73B3E, 0xF3B06B3B, 0xF771768C, 0xFA325055, 0xFEF34DE2,
    0xC6BCF05F, 0xC27DEDE8, 0xCF3ECB31, 0xCBFFD686, 0xD5B88683, 0xD1799B34, 0xDC3ABDED, 0xD8FBA05A,
    0x690CE0EE, 0x6DCDFD59, 0x608EDB80, 0x644FC637, 0x7A089632, 0x7EC98B85, 0x738AAD5C, 0x774BB0EB,
    0x4F040D56, 0x4BC510E1, 0x46863638, 0x42472B8F, 0x5C007B8A, 0x58C1663D, 0x558240E4, 0x51435D53,
    0x251D3B9E, 0x21DC2629, 0x2C9F00F0, 0x285E1D47, 0x36194D42, 0x32D850F5, 0x3F9B762C, 0x3B5A6B9B,
    0x0315D626, 0x07D4CB91, 0x0A97ED48, 0x0E56F0FF, 0x1011A0FA, 0x14D0BD4D, 0x19939B94, 0x1D528623,
    0xF12F560E, 0xF5EE4BB9, 0xF8AD6D60, 0xFC6C70D7, 0xE22B20D2, 0xE6EA3D65, 0xEBA91BBC, 0xEF68060B,
    0xD727BBB6, 0xD3E6A601, 0xDEA580D8, 0xDA649D6F, 0xC423CD6A, 0xC0E2D0DD, 0xCDA1F604, 0xC960EBB3,
    0xBD3E8D7E, 0xB9FF90C9, 0xB4BCB610, 0xB07DABA7, 0xAE3AFBA2, 0xAAFBE615, 0xA7B8C0CC, 0xA379DD7B,
    0x9B3660C6, 0x9FF77D71, 0x92B45BA8, 0x9675461F, 0x8832161A, 0x8CF30BAD, 0x81B02D74, 0x857130C3,
    0x5D8A9099, 0x594B8D2E, 0x5408ABF7, 0x50C9B640, 0x4E8EE645, 0x4A4FFBF2, 0x470CDD2B, 0x43CDC09C,
    0x7B827D21, 0x7F436096, 0x7200464F, 0x76C15BF8, 0x68860BFD, 0x6C47164A, 0x61043093, 0x65C52D24,
    0x119B4BE9, 0x155A565E, 0x18197087, 0x1CD86D30, 0x029F3D35, 0x065E2082, 0x0B1D065B, 0x0FDC1BEC,
    0x3793A651, 0x3352BBE6, 0x3E119D3F, 0x3AD08088, 0x2497D08D, 0x2056CD3A, 0x2D15EBE3, 0x29D4F654,
    0xC5A92679, 0xC1683BCE, 0xCC2B1D17, 0xC8EA00A0, 0xD6AD50A5, 0xD26C4D12, 0xDF2F6BCB, 0xDBEE767C,
    0xE3A1CBC1, 0xE760D676, 0xEA23F0AF, 0xEEE2ED18, 0xF0A5BD1D, 0xF464A0AA, 0xF9278673, 0xFDE69BC4,
    0x89B8FD09, 0x8D79E0BE, 0x803AC667, 0x84FBDBD0, 0x9ABC8BD5, 0x9E7D9662, 0x933EB0BB, 0x97FFAD0C,
    0xAFB010B1, 0xAB710D06, 0xA6322BDF, 0xA2F33668, 0xBCB4666D, 0xB8757BDA, 0xB5365D03, 0xB1F740B4,
];

enum OggCodec {
    Unknown,
    Opus,
    Vorbis,
    Flac,
}

enum OggPageStatus {
    Found,
    NeedMore,
    BadCrc,
    Invalid,
}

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

struct OggTagSpan {
    key_start: i64 = 0,
    key_end:   i64 = 0,
    val_start: i64 = 0,
    val_end:   i64 = 0,
}

struct OggCommentCursor {
    pos:          i64  = 0,
    remaining:    u32  = 0,
    vendor_start: i64  = 0,
    vendor_end:   i64  = 0,
    valid:        bool = false,
}

checkfree fn ogg_crc32_update(seed: u32, data: const u8[:]) -> u32 {
    var crc: u32 = seed;
    for b in data {
        let hi: i64 = (crc >> 24) ^ b;
        crc = (crc << 8) ^ OGG_CRC_TABLE[hi % 256];
    }
    return crc;
}

// Computes the RFC 3533 direct MSB-first CRC-32 over `data` (init 0, final XOR 0).
// Example: ogg_crc32("OggS") -> 0x5FB0A94F; ogg_crc32("123456789") -> 0x89A1897F.
checkfree fn ogg_crc32(data: const u8[:]) -> u32 {
    return ogg_crc32_update(0, data);
}

checkfree fn ogg_sum_lacing(lacing: const u8[:]) -> i64 {
    var total: i64 = 0;
    for seg in lacing {
        let seg_len: i64 = seg;
        total += seg_len;
    }
    return total;
}

fn ogg_read_u32_le(buf: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= buf.len - 4 else { return 0; }
    let b0: u32 = buf[off];
    let b1: u32 = buf[off + 1];
    let b2: u32 = buf[off + 2];
    let b3: u32 = buf[off + 3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

fn ogg_read_u64_le(buf: const u8[:], off: i64) -> u64 {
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

fn ogg_write_u32_le(buf: u8[:], off: i64, val: u32) {
    guard off >= 0 && off <= buf.len - 4 else { return; }
    buf[off] = (val & 0xFF) as! u8;
    buf[off + 1] = ((val >> 8) & 0xFF) as! u8;
    buf[off + 2] = ((val >> 16) & 0xFF) as! u8;
    buf[off + 3] = ((val >> 24) & 0xFF) as! u8;
}

// Verifies the RFC 3533 CRC-32 of a complete Ogg page without mutating `page`.
// Bytes [22..26] are hashed as four 0x00 bytes and compared with the stored LE u32.
// Example: ogg_verify_page_crc(valid_page) -> true; ogg_verify_page_crc(corrupted_page) -> false.
fn ogg_verify_page_crc(page: const u8[:]) -> bool {
    guard page.len >= OGG_MIN_HEADER_LEN else { return false; }
    let stored = ogg_read_u32_le(page, OGG_HEADER_CRC_OFFSET);
    var crc = ogg_crc32_update(0, page[..OGG_HEADER_CRC_OFFSET]);
    crc = ogg_crc32_update(crc, OGG_ZERO_CRC_BYTES);
    crc = ogg_crc32_update(crc, page[OGG_HEADER_CRC_END..]);
    return stored == crc;
}

// Zeroes bytes [22..26], computes the RFC 3533 CRC-32 across `page`, and writes the LE u32 back.
// Example: ogg_write_page_crc(page_buf) -> true (page_buf[22..26] updated); short slice -> false.
fn ogg_write_page_crc(page: u8[:]) -> bool {
    guard page.len >= OGG_MIN_HEADER_LEN else { return false; }
    page[OGG_HEADER_CRC_OFFSET] = 0;
    page[OGG_HEADER_CRC_OFFSET + 1] = 0;
    page[OGG_HEADER_CRC_OFFSET + 2] = 0;
    page[OGG_HEADER_CRC_OFFSET + 3] = 0;
    let crc = ogg_crc32(page);
    ogg_write_u32_le(page, OGG_HEADER_CRC_OFFSET, crc);
    return true;
}

fn ogg_find_capture(buf: const u8[:], start_pos: i64) -> i64 {
    guard start_pos >= 0 && start_pos <= buf.len - OGG_CAPTURE_LEN else { return -1; }
    let limit = buf.len - OGG_CAPTURE_LEN + 1;
    for i in start_pos..limit {
        if buf[i] == OGG_CAPTURE_PATTERN[0]
            && buf[i + 1] == OGG_CAPTURE_PATTERN[1]
            && buf[i + 2] == OGG_CAPTURE_PATTERN[2]
            && buf[i + 3] == OGG_CAPTURE_PATTERN[3]
        {
            return i;
        }
    }
    return -1;
}

// Scans forward from `start_pos` for the next RFC 3533 Ogg page and verifies its CRC-32.
// On `BadCrc` or `Invalid`, `page.offset` points to the rejected `"OggS"` so callers can resync at `page.offset + 1`.
// Example: ogg_next_page(stream, 0) -> (OggPage { offset: 0, header_len: 28, body_len: 19, total_len: 47, .. }, OggPageStatus.Found).
fn ogg_next_page(buf: const u8[:], start_pos: i64) -> OggPage, OggPageStatus {
    guard start_pos >= 0 else { return OggPage { .. }, OggPageStatus.Invalid; }

    let p = ogg_find_capture(buf, start_pos);
    guard p >= 0 else { return OggPage { .. }, OggPageStatus.NeedMore; }
    guard p <= buf.len - OGG_MIN_HEADER_LEN else {
        return OggPage { offset: p, .. }, OggPageStatus.NeedMore;
    }

    if buf[p + OGG_HEADER_VERSION_OFFSET] != OGG_STREAM_STRUCTURE_VERSION {
        return OggPage { offset: p, .. }, OggPageStatus.Invalid;
    }

    let seg_count = buf[p + OGG_HEADER_SEGMENTS_OFFSET];
    let seg_len: i64 = seg_count;
    let header_len = OGG_MIN_HEADER_LEN + seg_len;
    guard header_len <= buf.len - p else {
        return OggPage {
            offset:        p,
            header_len:    header_len,
            segment_count: seg_count,
            ..
        }, OggPageStatus.NeedMore;
    }

    let body_len = ogg_sum_lacing(buf[p + OGG_MIN_HEADER_LEN..p + header_len]);
    let total_len = header_len + body_len;
    guard total_len <= buf.len - p else {
        return OggPage {
            offset:        p,
            header_len:    header_len,
            body_len:      body_len,
            total_len:     total_len,
            segment_count: seg_count,
            ..
        }, OggPageStatus.NeedMore;
    }

    let page = OggPage {
        offset:        p,
        header_len:    header_len,
        body_len:      body_len,
        total_len:     total_len,
        flags:         buf[p + OGG_HEADER_FLAGS_OFFSET],
        granule_pos:   ogg_read_u64_le(buf, p + OGG_HEADER_GRANULE_OFFSET),
        serial:        ogg_read_u32_le(buf, p + OGG_HEADER_SERIAL_OFFSET),
        seq_num:       ogg_read_u32_le(buf, p + OGG_HEADER_SEQ_OFFSET),
        checksum:      ogg_read_u32_le(buf, p + OGG_HEADER_CRC_OFFSET),
        segment_count: seg_count,
    };

    if !ogg_verify_page_crc(buf[p..p + total_len]) {
        return page, OggPageStatus.BadCrc;
    }
    return page, OggPageStatus.Found;
}

fn ogg_has_prefix(data: const u8[:], prefix: const u8[:]) -> bool {
    guard data.len >= prefix.len else { return false; }
    return data[..prefix.len] == prefix;
}

// Identifies the codec of an Ogg beginning-of-stream (BOS) page body from its magic header.
// Example: ogg_identify_bos_codec("OpusHead...") -> OggCodec.Opus; "\x01vorbis..." -> OggCodec.Vorbis; "\x7fFLAC..." -> OggCodec.Flac.
fn ogg_identify_bos_codec(body: const u8[:]) -> OggCodec {
    if ogg_has_prefix(body, OGG_OPUS_HEAD_MAGIC) {
        return OggCodec.Opus;
    }
    if ogg_has_prefix(body, OGG_VORBIS_ID_MAGIC) {
        return OggCodec.Vorbis;
    }
    if ogg_has_prefix(body, OGG_FLAC_BOS_MAGIC) {
        return OggCodec.Flac;
    }
    return OggCodec.Unknown;
}

// Opens a zero-copy comment cursor over an `"OpusTags"` or `"\x03vorbis"` page body.
// Parses the vendor string span and validates the user comment count fail-closed.
// Example: ogg_open_comments(opus_tags_body) -> (OggCommentCursor { remaining: 2, valid: true, .. }, true).
fn ogg_open_comments(body: const u8[:]) -> OggCommentCursor, bool {
    var pos: i64 = 0;
    if ogg_has_prefix(body, OGG_OPUS_TAGS_MAGIC) {
        pos = OGG_OPUS_TAGS_MAGIC.len;
    } else if ogg_has_prefix(body, OGG_VORBIS_COMMENT_MAGIC) {
        pos = OGG_VORBIS_COMMENT_MAGIC.len;
    } else {
        return OggCommentCursor { .. }, false;
    }

    guard body.len - pos >= 4 else { return OggCommentCursor { .. }, false; }
    let vendor_len: i64 = ogg_read_u32_le(body, pos);
    pos += 4;
    guard vendor_len <= body.len - pos else { return OggCommentCursor { .. }, false; }

    let vendor_start = pos;
    let vendor_end = pos + vendor_len;
    pos = vendor_end;

    guard body.len - pos >= 4 else { return OggCommentCursor { .. }, false; }
    let comment_count = ogg_read_u32_le(body, pos);
    pos += 4;

    let count_i64: i64 = comment_count;
    guard count_i64 <= (body.len - pos) / 4 else { return OggCommentCursor { .. }, false; }

    return OggCommentCursor {
        pos:          pos,
        remaining:    comment_count,
        vendor_start: vendor_start,
        vendor_end:   vendor_end,
        valid:        true,
    }, true;
}

fn ogg_find_byte(buf: const u8[:], start: i64, end: i64, needle: u8) -> i64 {
    guard start >= 0 && end >= start && end <= buf.len else { return -1; }
    for i in start..end {
        if buf[i] == needle {
            return i;
        }
    }
    return -1;
}

// Advances `cur` to the next `KEY=VALUE` comment entry inside `body` as zero-copy byte spans.
// Rolls `cur` back on any truncation, overflow, or malformed entry without a non-empty key.
// Example: ogg_next_comment(cur, body) on `"ARTIST=Cream Soda"` -> (OggTagSpan { key: "ARTIST", val: "Cream Soda" }, true).
fn ogg_next_comment(cur: OggCommentCursor&, body: const u8[:]) -> OggTagSpan, bool {
    let saved_pos = cur.pos;
    let saved_remaining = cur.remaining;
    let saved_valid = cur.valid;
    var committed = false;
    defer if !committed {
        cur.pos = saved_pos;
        cur.remaining = saved_remaining;
        cur.valid = saved_valid;
    }

    guard cur.valid && cur.remaining > 0 else { return OggTagSpan { .. }, false; }
    guard cur.pos >= 0 && cur.pos <= body.len else { return OggTagSpan { .. }, false; }
    guard body.len - cur.pos >= 4 else { return OggTagSpan { .. }, false; }

    let entry_len: i64 = ogg_read_u32_le(body, cur.pos);
    let entry_start = cur.pos + 4;
    guard entry_len <= body.len - entry_start else { return OggTagSpan { .. }, false; }
    let entry_end = entry_start + entry_len;

    let eq = ogg_find_byte(body, entry_start, entry_end, '=');
    guard eq > entry_start else { return OggTagSpan { .. }, false; }

    cur.pos = entry_end;
    cur.remaining -= 1;
    committed = true;
    return OggTagSpan {
        key_start: entry_start,
        key_end:   eq,
        val_start: eq + 1,
        val_end:   entry_end,
    }, true;
}

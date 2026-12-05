// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Freestanding pure-Goose Ogg RFC 3533 page-to-packet reassembler for `kometa_codec`.
// Zero heap allocations, zero external dependencies, `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;

const OGG_PKT_MIN_PAGE_HDR: i64 = 27;
const OGG_PKT_FLAG_CONT:    u8  = 0x01;
const OGG_PKT_FLAG_BOS:     u8  = 0x02;
const OGG_PKT_FLAG_EOS:     u8  = 0x04;
const OGG_PKT_BUF_CAP:      i64 = 32768;

// RFC 3533 direct MSB-first CRC-32 table (polynomial 0x04C11DB7, init 0, final XOR 0).
const OGG_PKT_CRC_TABLE: u32[256] = [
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

// Metadata of one complete reassembled logical Ogg packet (bytes live in `reader.pkt_buf[..pkt.len]`).
struct OggPacketInfo {
    len:         i64  = 0,
    granule_pos: u64  = 0,
    serial:      u32  = 0,
    is_bos:      bool = false,
    is_eos:      bool = false,
}

// Zero-heap stateful Ogg page-to-packet reader supporting multi-page spanning packets.
struct OggPacketReader {
    byte_pos:       i64       = 0,
    page_off:       i64       = 0,
    page_hdr_len:   i64       = 0,
    page_total_len: i64       = 0,
    page_seg_count: i64       = 0,
    page_seg_idx:   i64       = 0,
    page_body_pos:  i64       = 0,
    page_flags:     u8        = 0,
    page_granule:   u64       = 0,
    page_serial:    u32       = 0,
    have_page:      bool      = false,
    verify_crc:     bool      = true,
    pkt_buf:        u8[32768] = [0; 32768],
}

// Updates RFC 3533 Ogg CRC-32 across `data`.
checkfree fn ogg_pkt_crc_update(seed: u32, data: const u8[:]) -> u32 {
    var crc = seed;
    for b in data {
        let idx: i64 = ((crc >> 24) ^ b) & 0xFF;
        crc = (crc << 8) ^ OGG_PKT_CRC_TABLE[idx];
    }
    return crc;
}

// Verifies the RFC 3533 page CRC-32 over a complete Ogg page slice.
fn ogg_pkt_verify_page_crc(page: const u8[:]) -> bool {
    guard page.len >= OGG_PKT_MIN_PAGE_HDR else { return false; }
    let expected = codec_read_le_u32(page, 22);
    let zeros: u8[4] = [0, 0, 0, 0];
    var crc: u32 = 0;
    crc = ogg_pkt_crc_update(crc, page[0..22]);
    crc = ogg_pkt_crc_update(crc, zeros[..]);
    crc = ogg_pkt_crc_update(crc, page[26..]);
    return crc == expected;
}

// Resets `r` to start scanning a fresh Ogg byte stream from offset 0.
fn reset(r: OggPacketReader&) {
    r.byte_pos = 0;
    r.page_off = 0;
    r.page_hdr_len = 0;
    r.page_total_len = 0;
    r.page_seg_count = 0;
    r.page_seg_idx = 0;
    r.page_body_pos = 0;
    r.page_flags = 0;
    r.page_granule = 0;
    r.page_serial = 0;
    r.have_page = false;
}

// Loads the next `OggS` page starting at or after `r.byte_pos`.
fn ogg_pkt_load_page(r: OggPacketReader&, src: const u8[:]) -> CodecError {
    var pos = r.byte_pos;
    // Locate "OggS" capture pattern.
    while pos + 4 <= src.len {
        if src[pos] == 'O' && src[pos + 1] == 'g' && src[pos + 2] == 'g' && src[pos + 3] == 'S' {
            break;
        }
        pos += 1;
    }
    guard pos + OGG_PKT_MIN_PAGE_HDR <= src.len else {
        r.byte_pos = src.len;
        return CodecError.NeedMoreInput;
    }
    guard src[pos + 4] == 0 else { return CodecError.InvalidHeader; }

    let seg_count: i64 = src[pos + 26];
    let hdr_len = OGG_PKT_MIN_PAGE_HDR + seg_count;
    guard pos + hdr_len <= src.len else { return CodecError.NeedMoreInput; }

    var body_len: i64 = 0;
    for i in seg_count {
        body_len += src[pos + OGG_PKT_MIN_PAGE_HDR + i];
    }
    let total_len = hdr_len + body_len;
    guard pos + total_len <= src.len else { return CodecError.NeedMoreInput; }

    if r.verify_crc && !ogg_pkt_verify_page_crc(src[pos..pos + total_len]) {
        return CodecError.ChecksumMismatch;
    }

    let g_lo: u64 = codec_read_le_u32(src, pos + 6);
    let g_hi: u64 = codec_read_le_u32(src, pos + 10);

    r.page_off = pos;
    r.page_hdr_len = hdr_len;
    r.page_total_len = total_len;
    r.page_seg_count = seg_count;
    r.page_seg_idx = 0;
    r.page_body_pos = pos + hdr_len;
    r.page_flags = src[pos + 5];
    r.page_granule = g_lo | (g_hi << 32);
    r.page_serial = codec_read_le_u32(src, pos + 14);
    r.byte_pos = pos + total_len;
    r.have_page = true;
    return CodecError.None;
}

// Reassembles the next complete logical Ogg packet from `src` into `r.pkt_buf[..info.len]`.
// Returns `CodecError.NeedMoreInput` cleanly at end-of-stream.
//
// Example:
//   let pkt, err = reader.next_packet(ogg_bytes);
//   if err.ok() { let payload = reader.pkt_buf[..pkt.len]; ... }
fn next_packet(r: OggPacketReader&, src: const u8[:]) -> OggPacketInfo, CodecError {
    var info = OggPacketInfo {};
    var pkt_len: i64 = 0;
    var started = false;

    loop {
        if !r.have_page || r.page_seg_idx >= r.page_seg_count {
            let perr = ogg_pkt_load_page(r, src);
            if !perr.ok() {
                return info, perr;
            }
            // If we haven't started a packet yet and this page starts with a continuation
            // fragment from an earlier dropped page, skip segments until the next packet boundary.
            if !started && (r.page_flags & OGG_PKT_FLAG_CONT) != 0 {
                while r.page_seg_idx < r.page_seg_count {
                    let seg: i64 = src[r.page_off + OGG_PKT_MIN_PAGE_HDR + r.page_seg_idx];
                    r.page_body_pos += seg;
                    r.page_seg_idx += 1;
                    if seg < 255 {
                        break;
                    }
                }
                continue;
            }
        }

        if !started {
            started = true;
            info.serial = r.page_serial;
            info.is_bos = (r.page_flags & OGG_PKT_FLAG_BOS) != 0 && r.page_seg_idx == 0;
        }

        while r.page_seg_idx < r.page_seg_count {
            let seg: i64 = src[r.page_off + OGG_PKT_MIN_PAGE_HDR + r.page_seg_idx];
            guard r.page_body_pos + seg <= src.len else { return info, CodecError.CorruptedBitstream; }
            guard pkt_len + seg <= OGG_PKT_BUF_CAP else { return info, CodecError.OutputBufferTooSmall; }
            for i in seg {
                r.pkt_buf[pkt_len + i] = src[r.page_body_pos + i];
            }
            pkt_len += seg;
            r.page_body_pos += seg;
            r.page_seg_idx += 1;

            if seg < 255 {
                info.len = pkt_len;
                info.granule_pos = r.page_granule;
                info.is_eos = (r.page_flags & OGG_PKT_FLAG_EOS) != 0 && r.page_seg_idx >= r.page_seg_count;
                return info, CodecError.None;
            }
        }
    }
}

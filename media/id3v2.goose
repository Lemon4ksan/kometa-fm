// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Thin compatibility facade over `goose-etch` ID3v2.4 parsing, synchsafe integer codecs,
// and zero-heap frame/tag emission (`TIT2`, `TPE1`, `TALB`, `TRSN`, `TDRC`, `TENC`, `APIC`).
namespace kometa;

import etch;

// Fixed ID3v2.x header length in bytes.
const ID3V2_HEADER_LEN: i64 = etch::ID3V2_HEADER_LEN;

// Fixed ID3v2.4 frame header length in bytes (4-byte ID + 4-byte synchsafe size + 2-byte flags).
const ID3V2_FRAME_HEADER_LEN: i64 = etch::ID3V2_FRAME_HEADER_LEN;

// ID3v2.4 text encoding byte for UTF-8 without BOM.
const ID3V2_ENC_UTF8: u8 = etch::ID3V2_ENC_UTF8;

// Maximum value representable in a 28-bit ID3v2 synchsafe integer.
const ID3V2_MAX_SYNCHSAFE: u32 = etch::ID3V2_MAX_SYNCHSAFE;

// Fixed ID3v2.4 footer length in bytes when flag bit 0x10 is set.
const ID3V2_FOOTER_LEN: i64 = 10;

const ID3V2_MAGIC_0:             u8  = 'I';
const ID3V2_MAGIC_1:             u8  = 'D';
const ID3V2_MAGIC_2:             u8  = '3';
const ID3V2_VERSION_MAJOR_24:    u8  = 4;
const ID3V2_VERSION_REV_0:       u8  = 0;
const ID3V2_VERSION_INVALID:     u8  = 0xFF;
const ID3V2_FLAG_NONE:           u8  = 0x00;
const ID3V2_FLAG_FOOTER:         u8  = 0x10;
const ID3V2_SYNCHSAFE_MSB_MASK:  u8  = 0x80;
const ID3V2_SYNCHSAFE_DATA_MASK: u32 = 0x7F;

// Text-encoding (1) + picture-type (1) + MIME NUL (1) + description NUL (1).
const ID3V2_APIC_FIXED_LEN: i64 = 4;

const ID3V2_FRAME_TITLE:          const u8[:] = "TIT2";
const ID3V2_FRAME_ARTIST:         const u8[:] = "TPE1";
const ID3V2_FRAME_ALBUM:          const u8[:] = "TALB";
const ID3V2_FRAME_STATION:        const u8[:] = "TRSN";
const ID3V2_FRAME_RECORDING_TIME: const u8[:] = "TDRC";
const ID3V2_FRAME_ENCODER:        const u8[:] = "TENC";
const ID3V2_FRAME_APIC:           const u8[:] = "APIC";
const ID3V2_DEFAULT_ENCODER:      const u8[:] = "kometa-fm";

// Parsed 10-byte ID3v2.x container header.
struct Id3v2Header {
    major:        u8  = 0,
    revision:     u8  = 0,
    flags:        u8  = 0,
    payload_size: u32 = 0,
    total_size:   i64 = 0,
}

// Zero-heap clip metadata for generating an ID3v2.4.0 tag into a caller buffer.
struct Id3v2ClipMeta {
    title:   u8[..256] = [],
    artist:  u8[..256] = [],
    album:   u8[..256] = [],
    station: u8[..128] = [],
    encoder: u8[..64]  = [],
    year:    u8[..16]  = [],
}

// Encodes a 28-bit unsigned integer into a 4-byte ID3v2 synchsafe representation.
checkfree fn id3v2_encode_synchsafe(val: u32) -> u8[4], bool {
    return etch::synchsafe_encode_u32(val);
}

// Decodes a 4-byte big-endian ID3v2 synchsafe integer (`b[0..4]`).
checkfree fn id3v2_decode_synchsafe(b: const u8[:]) -> u32, bool {
    return etch::synchsafe_decode_u32(b);
}

// Validates one ID3v2.3/v2.4 frame ID byte (`'A'..'Z'` or `'0'..'9'`).
checkfree fn id3v2_is_frame_id_char(b: u8) -> bool {
    return etch::id3v2_is_frame_id_char(b);
}

// Validates a 4-byte ID3v2.3/v2.4 frame identifier (uppercase ASCII alphanumeric only).
checkfree fn id3v2_is_valid_frame_id(frame_id: const u8[:]) -> bool {
    return etch::id3v2_is_valid_frame_id(frame_id);
}

// Parses a 10-byte ID3v2 container header (`ID3` + major + rev + flags + synchsafe size).
fn id3v2_parse_header(src: const u8[:]) -> Id3v2Header, bool {
    let eh, ok = etch::id3v2_parse_header(src);
    guard ok else { return Id3v2Header { .. }, false; }
    return Id3v2Header {
        major:        eh.major,
        revision:     eh.revision,
        flags:        eh.flags,
        payload_size: eh.payload_size,
        total_size:   eh.total_size,
    }, true;
}

// Appends a UTF-8 ID3v2.4 text frame (`frame_id`, synchsafe payload size, flags 0, encoding 0x03, `text`).
fn id3v2_append_text_frame<B>(frame_id: const u8[:], text: const u8[:], out: B&) -> bool {
    return etch::id3v2_append_text_frame(frame_id, text, out);
}

// Appends a UTF-8 ID3v2.4 `APIC` frame carrying album/cover art.
fn id3v2_append_apic_frame<B>(
    mime:        const u8[:],
    pic_type:    u8,
    description: const u8[:],
    image:       const u8[:],
    out:         B&,
) -> bool {
    return etch::id3v2_append_apic_frame(mime, pic_type, description, image, out);
}

// Writes a complete ID3v2.4.0 metadata tag for an extracted clip at the end of `out`.
fn write_tag<B>(meta: const Id3v2ClipMeta&, out: B&) -> i64, bool {
    let start_len = out.len;
    var bag = etch::TagBag {};
    var emeta = etch::TagMeta {};
    emeta.set_title(meta.title[..]);
    emeta.set_artist(meta.artist[..]);
    emeta.set_album(meta.album[..]);
    emeta.set_station(meta.station[..]);
    emeta.set_year(meta.year[..]);
    let enc = if meta.encoder.len > 0 { meta.encoder[..] } else { ID3V2_DEFAULT_ENCODER };
    let opts = etch::WriteOpts { id3_padding: 0, .. };
    let st = etch::id3v2_write_v24(bag, emeta, enc, etch::PictureMime.None, "", opts, out);
    guard st.ok() else { return 0, false; }
    return out.len - start_len, true;
}

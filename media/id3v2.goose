// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation ID3v2.4 tag writer and synchsafe header validator.
namespace kometa;

import std;

// Fixed 10-byte ID3v2 header length (ID3v2.4 section 3.1).
const ID3V2_HEADER_LEN: i64 = 10;

// Fixed 10-byte ID3v2.4 frame header length (ID3v2.4 section 4).
const ID3V2_FRAME_HEADER_LEN: i64 = 10;

// ID3v2.4 UTF-8 text encoding byte (ID3v2.4 section 4).
const ID3V2_ENC_UTF8: u8 = 3;

// Maximum 28-bit synchsafe integer value (268,435,455 bytes).
const ID3V2_MAX_SYNCHSAFE: u32 = 0x0FFFFFFF;

// Fixed 10-byte ID3v2.4 footer length when footer flag (0x10) is set.
const ID3V2_FOOTER_LEN: i64 = 10;

// ID3v2.4 header magic bytes ("ID3"), version, flags, and bit masks.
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

// Fixed overhead bytes inside an APIC frame payload:
// encoding (1) + MIME NUL (1) + picture_type (1) + description NUL (1).
const ID3V2_APIC_FIXED_LEN: i64 = 4;

// Standard ID3v2.4 frame identifiers and default encoder string.
const ID3V2_FRAME_TITLE:          const u8[:] = "TIT2";
const ID3V2_FRAME_ARTIST:         const u8[:] = "TPE1";
const ID3V2_FRAME_ALBUM:          const u8[:] = "TALB";
const ID3V2_FRAME_STATION:        const u8[:] = "TRSN";
const ID3V2_FRAME_RECORDING_TIME: const u8[:] = "TDRC";
const ID3V2_FRAME_ENCODER:        const u8[:] = "TENC";
const ID3V2_FRAME_APIC:           const u8[:] = "APIC";
const ID3V2_DEFAULT_ENCODER:      const u8[:] = "kometa-fm";

// Parsed 10-byte ID3v2 header metadata.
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

// Encodes a 28-bit unsigned integer into a 4-byte ID3v2 synchsafe representation
// where bit 7 of every byte is cleared. Returns `false` if `val > ID3V2_MAX_SYNCHSAFE`.
// Example:
//   let raw, ok = id3v2_encode_synchsafe(257);
//   // ok == true, raw == [0x00, 0x00, 0x02, 0x01]
checkfree fn id3v2_encode_synchsafe(val: u32) -> u8[4], bool {
    guard val <= ID3V2_MAX_SYNCHSAFE else { return [0, 0, 0, 0], false; }
    let b0: u8 = ((val >> 21) & ID3V2_SYNCHSAFE_DATA_MASK) as! u8;
    let b1: u8 = ((val >> 14) & ID3V2_SYNCHSAFE_DATA_MASK) as! u8;
    let b2: u8 = ((val >> 7) & ID3V2_SYNCHSAFE_DATA_MASK) as! u8;
    let b3: u8 = (val & ID3V2_SYNCHSAFE_DATA_MASK) as! u8;
    return [b0, b1, b2, b3], true;
}

// Decodes a 4-byte ID3v2 synchsafe integer from `b[0..4]`.
// Returns `false` if `b.len < 4` or any of the first 4 bytes has bit 7 set.
// Example:
//   let size, ok = id3v2_decode_synchsafe([0x00, 0x00, 0x02, 0x01]);
//   // ok == true, size == 257
checkfree fn id3v2_decode_synchsafe(b: const u8[:]) -> u32, bool {
    guard b.len >= 4 else { return 0, false; }
    let b0 = b[0];
    let b1 = b[1];
    let b2 = b[2];
    let b3 = b[3];
    guard ((b0 | b1 | b2 | b3) & ID3V2_SYNCHSAFE_MSB_MASK) == 0 else { return 0, false; }
    let w0: u32 = b0;
    let w1: u32 = b1;
    let w2: u32 = b2;
    let w3: u32 = b3;
    return (w0 << 21) | (w1 << 14) | (w2 << 7) | w3, true;
}

// Returns true iff `b` is an ASCII uppercase letter ('A'..'Z') or digit ('0'..'9').
checkfree fn id3v2_is_frame_id_char(b: u8) -> bool {
    return (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9');
}

// Validates that `frame_id` is a 4-byte ID3v2.4 identifier of ASCII uppercase letters/digits.
checkfree fn id3v2_is_valid_frame_id(frame_id: const u8[:]) -> bool {
    guard frame_id.len == 4 else { return false; }
    return id3v2_is_frame_id_char(frame_id[0])
        && id3v2_is_frame_id_char(frame_id[1])
        && id3v2_is_frame_id_char(frame_id[2])
        && id3v2_is_frame_id_char(frame_id[3]);
}

// Returns true if `src` contains a NUL byte (0x00).
fn id3v2_has_nul(src: const u8[:]) -> bool {
    for b in src {
        if b == 0 { return true; }
    }
    return false;
}

// Converts a non-negative byte length into a 4-byte synchsafe integer.
fn id3v2_len_to_synchsafe(n: i64) -> u8[4], bool {
    let max_len: i64 = ID3V2_MAX_SYNCHSAFE;
    guard n >= 0 && n <= max_len else { return [0, 0, 0, 0], false; }
    return id3v2_encode_synchsafe(n as! u32);
}

// Parses and validates a 10-byte ID3v2 header at the start of `src`.
// Computes `total_size = 10 + payload_size + (10 if footer flag 0x10 is set else 0)`.
// Example:
//   let hdr, ok = id3v2_parse_header(buf);
//   // ok == true, hdr.major == 4, hdr.total_size == 10 + hdr.payload_size
fn id3v2_parse_header(src: const u8[:]) -> Id3v2Header, bool {
    guard src.len >= ID3V2_HEADER_LEN else { return default<Id3v2Header>(), false; }
    guard src[0] == ID3V2_MAGIC_0
        && src[1] == ID3V2_MAGIC_1
        && src[2] == ID3V2_MAGIC_2 else {
        return default<Id3v2Header>(), false;
    }

    let major = src[3];
    let revision = src[4];
    guard major != ID3V2_VERSION_INVALID && revision != ID3V2_VERSION_INVALID else {
        return default<Id3v2Header>(), false;
    }

    let flags = src[5];
    let payload_size, ok = id3v2_decode_synchsafe(src[6..10]);
    guard ok else { return default<Id3v2Header>(), false; }

    let footer_len:  i64 = if (flags & ID3V2_FLAG_FOOTER) != 0 { ID3V2_FOOTER_LEN } else { 0 };
    let payload_i64: i64 = payload_size;
    let total_size = ID3V2_HEADER_LEN + payload_i64 + footer_len;

    return Id3v2Header {
        major:        major,
        revision:     revision,
        flags:        flags,
        payload_size: payload_size,
        total_size:   total_size,
    }, true;
}

// Writes a 10-byte ID3v2.4 frame header (4-byte ID, 4-byte synchsafe size, 2 zero flag bytes).
// Caller must verify remaining capacity in `out` and handle rollback on error.
fn id3v2_write_frame_header<B>(frame_id: const u8[:], payload_len: i64, out: B&) -> bool {
    guard id3v2_is_valid_frame_id(frame_id) else { return false; }
    let enc_size, ok = id3v2_len_to_synchsafe(payload_len);
    guard ok else { return false; }
    guard ID3V2_FRAME_HEADER_LEN <= out.cap - out.len else { return false; }

    out.append(frame_id);
    out.append(enc_size);
    out.push(ID3V2_FLAG_NONE);
    out.push(ID3V2_FLAG_NONE);
    return true;
}

// Appends a UTF-8 ID3v2.4 text frame (`frame_id`, synchsafe size `1 + text.len`, flags `0x0000`,
// encoding `0x03`, `text`) to `out`. Skips empty `text` and returns `true` without writing.
// Rolls `out` back to its pre-call length if capacity is exceeded or `frame_id` is invalid.
// Example:
//   var buf: u8[..256] = [];
//   let ok = id3v2_append_text_frame("TIT2", "Комета", buf);
fn id3v2_append_text_frame<B>(frame_id: const u8[:], text: const u8[:], out: B&) -> bool {
    guard id3v2_is_valid_frame_id(frame_id) else { return false; }
    if text.len == 0 { return true; }

    let start_len = out.len;
    var committed = false;
    defer if !committed {
        out.resize(start_len);
    }

    let max_payload: i64 = ID3V2_MAX_SYNCHSAFE;
    guard text.len <= max_payload - 1 else { return false; }
    let payload_len = 1 + text.len;
    let total_len = ID3V2_FRAME_HEADER_LEN + payload_len;
    guard total_len <= out.cap - out.len else { return false; }

    guard id3v2_write_frame_header(frame_id, payload_len, out) else { return false; }
    out.push(ID3V2_ENC_UTF8);
    out.append(text);

    committed = true;
    return true;
}

// Overflow-safe computation of an APIC frame payload size within the 28-bit synchsafe limit.
fn id3v2_apic_payload_len(mime_len: i64, desc_len: i64, image_len: i64) -> i64, bool {
    let max_payload: i64 = ID3V2_MAX_SYNCHSAFE;
    guard mime_len >= 0 && mime_len <= max_payload - ID3V2_APIC_FIXED_LEN else { return 0, false; }
    let rem_after_mime = max_payload - ID3V2_APIC_FIXED_LEN - mime_len;
    guard desc_len >= 0 && desc_len <= rem_after_mime else { return 0, false; }
    let rem_after_desc = rem_after_mime - desc_len;
    guard image_len > 0 && image_len <= rem_after_desc else { return 0, false; }
    return ID3V2_APIC_FIXED_LEN + mime_len + desc_len + image_len, true;
}

// Appends a valid ID3v2.4 `APIC` attached picture frame (encoding `0x03`, NUL-terminated
// `mime_type`, `picture_type`, NUL-terminated UTF-8 `desc`, raw `image_bytes`) to `out`.
// Rejects empty `image_bytes`, embedded NULs in `mime_type`/`desc`, or insufficient capacity,
// rolling `out` back to its pre-call length on any failure.
// Example:
//   var buf: u8[..256] = [];
//   let ok = id3v2_append_apic_frame("image/jpeg", 3, "", jpeg_bytes, buf);
fn id3v2_append_apic_frame<B>(
    mime_type:    const u8[:],
    picture_type: u8,
    desc:         const u8[:],
    image_bytes:  const u8[:],
    out:          B&,
) -> bool {
    let start_len = out.len;
    var committed = false;
    defer if !committed {
        out.resize(start_len);
    }

    guard !id3v2_has_nul(mime_type) && !id3v2_has_nul(desc) else { return false; }

    let payload_len, size_ok = id3v2_apic_payload_len(mime_type.len, desc.len, image_bytes.len);
    guard size_ok else { return false; }

    let total_len = ID3V2_FRAME_HEADER_LEN + payload_len;
    guard total_len <= out.cap - out.len else { return false; }

    guard id3v2_write_frame_header(ID3V2_FRAME_APIC, payload_len, out) else { return false; }
    out.push(ID3V2_ENC_UTF8);
    out.append(mime_type);
    out.push(0);
    out.push(picture_type);
    out.append(desc);
    out.push(0);
    out.append(image_bytes);

    committed = true;
    return true;
}

// Writes all non-empty clip metadata frames (`TIT2`, `TPE1`, `TALB`, `TRSN`, `TDRC`, `TENC`)
// into `out`, defaulting `TENC` to `"kometa-fm"` when `meta.encoder` is empty.
fn id3v2_write_clip_frames<B>(meta: const Id3v2ClipMeta&, out: B&) -> bool {
    guard id3v2_append_text_frame(ID3V2_FRAME_TITLE, meta.title, out) else { return false; }
    guard id3v2_append_text_frame(ID3V2_FRAME_ARTIST, meta.artist, out) else { return false; }
    guard id3v2_append_text_frame(ID3V2_FRAME_ALBUM, meta.album, out) else { return false; }
    guard id3v2_append_text_frame(ID3V2_FRAME_STATION, meta.station, out) else { return false; }
    guard id3v2_append_text_frame(ID3V2_FRAME_RECORDING_TIME, meta.year, out) else { return false; }

    let encoder: const u8[:] = if meta.encoder.len > 0 {
        meta.encoder[0..]
    } else {
        ID3V2_DEFAULT_ENCODER
    };
    return id3v2_append_text_frame(ID3V2_FRAME_ENCODER, encoder, out);
}

// Writes a complete ID3v2.4.0 tag header and clip metadata frames into `out`, backpatching
// the 28-bit synchsafe total payload size. Returns `(bytes_written, ok)` and transactionally
// rolls `out` back to its pre-call length on overflow or encoding failure.
// Example:
//   var buf: u8[..1024] = [];
//   let meta = Id3v2ClipMeta { title: "Крем Сода - Комета", station: "STVOL.FM", .. };
//   let written, ok = id3v2_write_clip_tag(meta, buf);
fn id3v2_write_clip_tag<B>(meta: const Id3v2ClipMeta&, out: B&) -> i64, bool {
    let start_len = out.len;
    var committed = false;
    defer if !committed {
        out.resize(start_len);
    }

    guard ID3V2_HEADER_LEN <= out.cap - out.len else { return 0, false; }

    // Write 10-byte ID3v2.4.0 header with zeroed synchsafe size placeholder.
    out.push(ID3V2_MAGIC_0);
    out.push(ID3V2_MAGIC_1);
    out.push(ID3V2_MAGIC_2);
    out.push(ID3V2_VERSION_MAJOR_24);
    out.push(ID3V2_VERSION_REV_0);
    out.push(ID3V2_FLAG_NONE);
    out.push(0);
    out.push(0);
    out.push(0);
    out.push(0);

    let payload_start = out.len;
    guard id3v2_write_clip_frames(meta, out) else { return 0, false; }

    let payload_len = out.len - payload_start;
    let enc_size, ok = id3v2_len_to_synchsafe(payload_len);
    guard ok else { return 0, false; }

    out[start_len + 6] = enc_size[0];
    out[start_len + 7] = enc_size[1];
    out[start_len + 8] = enc_size[2];
    out[start_len + 9] = enc_size[3];

    committed = true;
    return out.len - start_len, true;
}

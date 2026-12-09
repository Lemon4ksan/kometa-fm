// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Thin compatibility facade over `goose-etch` Windows-1251 decoding, strict UTF-8
// validation, and double-encoded Cyrillic mojibake repair for ICY/ID3v1 callers.
namespace kometa;

import etch;

// Official Windows-1251 mapping for bytes 0x80..0xFF to Unicode BMP code points.
const CP1251_TO_UNICODE: u16[128] = etch::CP1251_TO_UNICODE;

// Validates that `src` is strict RFC 3629 UTF-8.
//
// Example:
//   cp1251_is_valid_utf8("Radio") == true
//   cp1251_is_valid_utf8("\xF0\x9F\x8E\xB5") == true
checkfree fn cp1251_is_valid_utf8(src: const u8[:]) -> bool {
    return etch::is_valid_utf8(src);
}

// Encodes one Windows-1251 byte `b` as UTF-8 into `out`.
// Returns false without partial writes if `out.cap` would be exceeded.
//
// Example:
//   cp1251_push_byte_utf8(0xC0, out) -> appends "\xD0\x90" ("А"), returns true
fn cp1251_push_byte_utf8<B>(b: u8, out: B&) -> bool {
    return etch::cp1251_push_byte_utf8(b, out);
}

// Decodes a complete Windows-1251 byte sequence into UTF-8 in `out`.
// Transactional: restores `out.len` on failure.
//
// Example:
//   cp1251_decode_to_utf8("\xCF\xF0\xE8\xE2\xE5\xF2", out) -> appends "Привет", returns true
fn cp1251_decode_to_utf8<B>(src: const u8[:], out: B&) -> bool {
    return etch::cp1251_decode_to_utf8(src, out);
}

// Detects common UTF-8(Latin-1(CP1251)) double-encoding mojibake (for example "ÐŸÑ€Ð¸Ð²ÐµÑ‚").
checkfree fn cp1251_looks_like_mojibake(utf8_src: const u8[:]) -> bool {
    return etch::cp1251_looks_like_mojibake(utf8_src);
}

// Repairs UTF-8(Latin-1(CP1251)) mojibake in `utf8_src` by recovering raw CP1251 bytes and decoding to UTF-8.
// Transactional: restores `out.len` on failure.
//
// Example:
//   cp1251_repair_mojibake("Ð\x9FÑ€Ð¸Ð²ÐµÑ‚", out) -> appends "Привет", returns true
fn cp1251_repair_mojibake<B>(utf8_src: const u8[:], out: B&) -> bool {
    return etch::cp1251_repair_mojibake(utf8_src, out);
}

// Normalizes raw radio/ID3 metadata bytes to clean UTF-8:
// - If `raw` is already valid UTF-8 and looks like Latin-1/CP1251 mojibake, repairs it.
// - If `raw` is valid UTF-8 without mojibake, appends it unchanged.
// - Otherwise decodes `raw` from Windows-1251 to UTF-8.
// Transactional: restores `out.len` on failure.
fn cp1251_normalize_icy_text<B>(raw: const u8[:], out: B&) -> bool {
    return etch::cp1251_normalize_text(raw, out);
}

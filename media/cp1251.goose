// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Windows-1251 to UTF-8 decoder and smart ICY text normalizer
// with Latin-1-over-CP1251 mojibake detection and repair.
namespace kometa;

import std;

const CP1251_ASCII_LIMIT = 0x80;
const CP1251_HIGH_MASK = 0x7F;
const CP1251_CYRILLIC_MIN = 0xC0;
const CP1251_IO_UPPER = 0xA8;
const CP1251_IO_LOWER = 0xB8;
const CP1251_REPLACEMENT_CHAR = 0xFFFD;

const UTF8_2BYTE_MAX = 0x07FF;
const UTF8_2BYTE_LEAD = 0xC0;
const UTF8_3BYTE_LEAD = 0xE0;
const UTF8_CONT_TAG = 0x80;
const UTF8_DATA_MASK = 0x3F;
const UTF8_LATIN1_LEAD_LO = 0xC2;
const UTF8_LATIN1_LEAD_HI = 0xC3;
const UTF8_LATIN1_LEAD_MASK = 0x03;

const UTF8_STATE_ACCEPT = 0;
const UTF8_STATE_TAIL1 = 1;
const UTF8_STATE_TAIL2 = 2;
const UTF8_STATE_TAIL3 = 3;
const UTF8_STATE_E0 = 4;
const UTF8_STATE_ED = 5;
const UTF8_STATE_F0 = 6;
const UTF8_STATE_F4 = 7;
const UTF8_STATE_ERROR = 8;
const UTF8_STATE_MASK = 0x07;

const MOJIBAKE_MIN_ADJACENT_RUN = 2;
const MOJIBAKE_MIN_CLUSTER_COUNT = 3;

// Official Windows-1251 mapping for bytes 0x80..0xFF to Unicode BMP code points.
// Undefined slot 0x98 maps to U+FFFD (REPLACEMENT CHARACTER).
const CP1251_TO_UNICODE: u16[128] = [
    // 0x80..0x8F
    0x0402, 0x0403, 0x201A, 0x0453, 0x201E, 0x2026, 0x2020, 0x2021,
    0x20AC, 0x2030, 0x0409, 0x2039, 0x040A, 0x040C, 0x040B, 0x040F,
    // 0x90..0x9F (0x98 undefined -> U+FFFD)
    0x0452, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    CP1251_REPLACEMENT_CHAR, 0x2122, 0x0459, 0x203A, 0x045A, 0x045C, 0x045B, 0x045F,
    // 0xA0..0xAF (0xA8 = Ё, 0xAB = «)
    0x00A0, 0x040E, 0x045E, 0x0408, 0x00A4, 0x0490, 0x00A6, 0x00A7,
    0x0401, 0x00A9, 0x0404, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x0407,
    // 0xB0..0xBF (0xB8 = ё, 0xBB = »)
    0x00B0, 0x00B1, 0x0406, 0x0456, 0x0491, 0x00B5, 0x00B6, 0x00B7,
    0x0451, 0x2116, 0x0454, 0x00BB, 0x0458, 0x0405, 0x0455, 0x0457,
    // 0xC0..0xCF (А..П)
    0x0410, 0x0411, 0x0412, 0x0413, 0x0414, 0x0415, 0x0416, 0x0417,
    0x0418, 0x0419, 0x041A, 0x041B, 0x041C, 0x041D, 0x041E, 0x041F,
    // 0xD0..0xDF (Р..Я)
    0x0420, 0x0421, 0x0422, 0x0423, 0x0424, 0x0425, 0x0426, 0x0427,
    0x0428, 0x0429, 0x042A, 0x042B, 0x042C, 0x042D, 0x042E, 0x042F,
    // 0xE0..0xEF (а..п)
    0x0430, 0x0431, 0x0432, 0x0433, 0x0434, 0x0435, 0x0436, 0x0437,
    0x0438, 0x0439, 0x043A, 0x043B, 0x043C, 0x043D, 0x043E, 0x043F,
    // 0xF0..0xFF (р..я)
    0x0440, 0x0441, 0x0442, 0x0443, 0x0444, 0x0445, 0x0446, 0x0447,
    0x0448, 0x0449, 0x044A, 0x044B, 0x044C, 0x044D, 0x044E, 0x044F,
];

// RFC 3629 lead-byte transition table for bytes 0x80..0xFF.
const UTF8_LEAD_STATE: u8[128] = [
    // 0x80..0xBF: unexpected continuation bytes
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    // 0xC0..0xC1: overlong 2-byte leads (invalid); 0xC2..0xDF: valid 2-byte leads
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1, UTF8_STATE_TAIL1,
    // 0xE0..0xEF: 3-byte leads (0xE0 rejects overlong; 0xED rejects surrogates)
    UTF8_STATE_E0, UTF8_STATE_TAIL2, UTF8_STATE_TAIL2, UTF8_STATE_TAIL2,
    UTF8_STATE_TAIL2, UTF8_STATE_TAIL2, UTF8_STATE_TAIL2, UTF8_STATE_TAIL2,
    UTF8_STATE_TAIL2, UTF8_STATE_TAIL2, UTF8_STATE_TAIL2, UTF8_STATE_TAIL2,
    UTF8_STATE_TAIL2, UTF8_STATE_ED, UTF8_STATE_TAIL2, UTF8_STATE_TAIL2,
    // 0xF0..0xF4: 4-byte leads; 0xF5..0xFF: above U+10FFFF (invalid)
    UTF8_STATE_F0, UTF8_STATE_TAIL3, UTF8_STATE_TAIL3, UTF8_STATE_TAIL3,
    UTF8_STATE_F4, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
    UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR, UTF8_STATE_ERROR,
];

// Continuation byte valid range [UTF8_CONT_LO[state], UTF8_CONT_HI[state]] and next state.
const UTF8_CONT_LO: u8[8] = [0x00, 0x80, 0x80, 0x80, 0xA0, 0x80, 0x90, 0x80];
const UTF8_CONT_HI: u8[8] = [0x7F, 0xBF, 0xBF, 0xBF, 0xBF, 0x9F, 0xBF, 0x8F];
const UTF8_CONT_NEXT: u8[8] = [
    UTF8_STATE_ACCEPT,
    UTF8_STATE_ACCEPT,
    UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL2,
    UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL1,
    UTF8_STATE_TAIL2,
    UTF8_STATE_TAIL2,
];

inline fn cp1251_is_cyrillic_byte(c: u8) -> bool {
    return c >= CP1251_CYRILLIC_MIN || c == CP1251_IO_UPPER || c == CP1251_IO_LOWER;
}

inline fn cp1251_is_ascii_letter(c: u8) -> bool {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
}

// Validates that `src` is strict RFC 3629 UTF-8.
// Rejects overlong sequences, UTF-16 surrogates (U+D800..U+DFFF), code points > U+10FFFF,
// unexpected continuation bytes, and truncated multi-byte sequences.
//
// Example:
//   cp1251_is_valid_utf8("Привет")                == true
//   cp1251_is_valid_utf8([0xED, 0xA0, 0x80])      == false  // U+D800 surrogate
//   cp1251_is_valid_utf8([0xC0, 0xAF])            == false  // overlong '/'
//   cp1251_is_valid_utf8([0xF4, 0x90, 0x80, 0x80]) == false // > U+10FFFF
checkfree fn cp1251_is_valid_utf8(src: const u8[:]) -> bool {
    var state: u8 = UTF8_STATE_ACCEPT;
    for b in src {
        if state == UTF8_STATE_ACCEPT {
            if b < CP1251_ASCII_LIMIT {
                continue;
            }
            state = UTF8_LEAD_STATE[b & CP1251_HIGH_MASK];
            if state == UTF8_STATE_ERROR {
                return false;
            }
        } else {
            if b < UTF8_CONT_LO[state & UTF8_STATE_MASK] || b > UTF8_CONT_HI[state & UTF8_STATE_MASK] {
                return false;
            }
            state = UTF8_CONT_NEXT[state & UTF8_STATE_MASK];
        }
    }
    return state == UTF8_STATE_ACCEPT;
}

// Encodes one raw Windows-1251 byte into UTF-8 and appends it to bounded buffer `out`.
fn cp1251_push_byte_utf8<B>(b: u8, out: B&) -> bool {
    if b < CP1251_ASCII_LIMIT {
        guard out.cap - out.len >= 1 else {
            return false;
        }
        out.push(b);
        return true;
    }
    let cp: u16 = CP1251_TO_UNICODE[b & CP1251_HIGH_MASK];
    if cp <= UTF8_2BYTE_MAX {
        guard out.cap - out.len >= 2 else {
            return false;
        }
        out.push(UTF8_2BYTE_LEAD | ((cp >> 6) as u8));
        out.push(UTF8_CONT_TAG | ((cp & UTF8_DATA_MASK) as u8));
        return true;
    }
    guard out.cap - out.len >= 3 else {
        return false;
    }
    out.push(UTF8_3BYTE_LEAD | ((cp >> 12) as u8));
    out.push(UTF8_CONT_TAG | (((cp >> 6) & UTF8_DATA_MASK) as u8));
    out.push(UTF8_CONT_TAG | ((cp & UTF8_DATA_MASK) as u8));
    return true;
}

// Decodes raw Windows-1251 bytes `src` into UTF-8 and appends them to bounded buffer `out`.
// Rolls back `out` to its original length via `defer` if `out.cap` would be exceeded.
//
// Example:
//   // [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2] -> appends "Привет", returns true
//   // If `out.cap` is too small -> leaves `out` unchanged, returns false
fn cp1251_decode_to_utf8<B>(src: const u8[:], out: B&) -> bool {
    let saved_len: i64 = out.len;
    var committed = false;
    defer if !committed {
        out.resize(saved_len);
    }
    for b in src {
        guard cp1251_push_byte_utf8(b, out) else {
            return false;
        }
    }
    committed = true;
    return true;
}

// Detects UTF-8 text that was produced by misinterpreting Windows-1251 bytes as ISO-8859-1
// (Latin-1) and then re-encoding them as UTF-8.
// Requires valid UTF-8 with all non-ASCII code points <= U+00FF, plus either at least two
// consecutive CP1251 Cyrillic-range bytes (0xC0..0xFF, 0xA8, 0xB8) or at least three such
// code points accounting for at least half of all letter characters.
// Preserves valid European diacritics such as "Café", "Über", "Björk", and "Röyksopp".
//
// Example:
//   cp1251_looks_like_mojibake("Röyksopp")                   == false
//   cp1251_looks_like_mojibake([0xC3, 0x90, 0xC3, 0xA0])     == true  // "Ра" mojibake
checkfree fn cp1251_looks_like_mojibake(utf8_src: const u8[:]) -> bool {
    guard cp1251_is_valid_utf8(utf8_src) else {
        return false;
    }
    var pending_lead:  u8  = 0;
    var cyr_count:     i64 = 0;
    var ascii_letters: i64 = 0;
    var cur_run:       i64 = 0;
    var max_run:       i64 = 0;
    for b in utf8_src {
        if pending_lead != 0 {
            let c: u8 = ((pending_lead & UTF8_LATIN1_LEAD_MASK) << 6) | (b & UTF8_DATA_MASK);
            pending_lead = 0;
            if cp1251_is_cyrillic_byte(c) {
                cyr_count += 1;
                cur_run += 1;
                if cur_run > max_run {
                    max_run = cur_run;
                }
            } else {
                cur_run = 0;
            }
            continue;
        }
        if b < CP1251_ASCII_LIMIT {
            cur_run = 0;
            if cp1251_is_ascii_letter(b) {
                ascii_letters += 1;
            }
            continue;
        }
        if b != UTF8_LATIN1_LEAD_LO && b != UTF8_LATIN1_LEAD_HI {
            return false;
        }
        pending_lead = b;
    }
    if max_run >= MOJIBAKE_MIN_ADJACENT_RUN {
        return true;
    }
    let total_letters: i64 = cyr_count + ascii_letters;
    return cyr_count >= MOJIBAKE_MIN_CLUSTER_COUNT && cyr_count * 2 >= total_letters;
}

// Streams Latin-1-encoded UTF-8 (`<= U+00FF`) back to original bytes and decodes them as CP1251.
// Rolls back `out` via `defer` on capacity overflow or invalid non-Latin-1 input.
fn cp1251_repair_mojibake<B>(utf8_src: const u8[:], out: B&) -> bool {
    let saved_len: i64 = out.len;
    var committed = false;
    defer if !committed {
        out.resize(saved_len);
    }
    var pending_lead: u8 = 0;
    for b in utf8_src {
        if pending_lead != 0 {
            let latin1_byte: u8 = ((pending_lead & UTF8_LATIN1_LEAD_MASK) << 6) | (b & UTF8_DATA_MASK);
            pending_lead = 0;
            guard cp1251_push_byte_utf8(latin1_byte, out) else {
                return false;
            }
            continue;
        }
        if b < CP1251_ASCII_LIMIT {
            guard cp1251_push_byte_utf8(b, out) else {
                return false;
            }
            continue;
        }
        guard b == UTF8_LATIN1_LEAD_LO || b == UTF8_LATIN1_LEAD_HI else {
            return false;
        }
        pending_lead = b;
    }
    guard pending_lead == 0 else {
        return false;
    }
    committed = true;
    return true;
}

// Normalizes raw ICY metadata text into clean UTF-8 appended to bounded buffer `out`:
// - Invalid UTF-8 bytes are decoded as Windows-1251.
// - Valid UTF-8 matching Latin-1-over-CP1251 mojibake is repaired back to UTF-8 Cyrillic.
// - All other valid UTF-8 (ASCII, real Cyrillic, European diacritics, emoji) is copied verbatim.
// Rolls back `out` to its original length via `defer` if `out.cap` would be exceeded.
//
// Example:
//   // Raw CP1251 "Привет"        -> appends UTF-8 "Привет", returns true
//   // Double-encoded "Радио"     -> appends UTF-8 "Радио", returns true
//   // Valid UTF-8 "Björk"        -> appends UTF-8 "Björk", returns true
fn cp1251_normalize_icy_text<B>(raw: const u8[:], out: B&) -> bool {
    let saved_len: i64 = out.len;
    var committed = false;
    defer if !committed {
        out.resize(saved_len);
    }
    if !cp1251_is_valid_utf8(raw) {
        guard cp1251_decode_to_utf8(raw, out) else {
            return false;
        }
        committed = true;
        return true;
    }
    if cp1251_looks_like_mojibake(raw) {
        guard cp1251_repair_mojibake(raw, out) else {
            return false;
        }
        committed = true;
        return true;
    }
    guard out.cap - out.len >= raw.len else {
        return false;
    }
    out.append(raw);
    committed = true;
    return true;
}

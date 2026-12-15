// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: cp1251 tests ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

fn test_utf8_validation() {
    assert(kometa::cp1251_is_valid_utf8(""));
    assert(kometa::cp1251_is_valid_utf8("Hello, Kometa FM 2026!"));
    assert(kometa::cp1251_is_valid_utf8("Привет, мир! Ёлка — 2026"));
    assert(kometa::cp1251_is_valid_utf8("🎵 Radio Kometa"));

    // Boundary valid sequences: U+D7FF, U+E000, U+10FFFF
    const valid_d7ff:   u8[3] = [0xED, 0x9F, 0xBF];
    const valid_e000:   u8[3] = [0xEE, 0x80, 0x80];
    const valid_10ffff: u8[4] = [0xF4, 0x8F, 0xBF, 0xBF];
    assert(kometa::cp1251_is_valid_utf8(valid_d7ff));
    assert(kometa::cp1251_is_valid_utf8(valid_e000));
    assert(kometa::cp1251_is_valid_utf8(valid_10ffff));

    // Overlong encodings (RFC 3629 violation)
    const overlong_2a: u8[2] = [0xC0, 0xAF];
    const overlong_2b: u8[2] = [0xC1, 0xBF];
    const overlong_3:  u8[3] = [0xE0, 0x9F, 0xBF];
    const overlong_4:  u8[4] = [0xF0, 0x8F, 0xBF, 0xBF];
    assert(!kometa::cp1251_is_valid_utf8(overlong_2a));
    assert(!kometa::cp1251_is_valid_utf8(overlong_2b));
    assert(!kometa::cp1251_is_valid_utf8(overlong_3));
    assert(!kometa::cp1251_is_valid_utf8(overlong_4));

    // UTF-16 surrogates U+D800..U+DFFF (invalid in UTF-8)
    const surrogate_lo: u8[3] = [0xED, 0xA0, 0x80];
    const surrogate_hi: u8[3] = [0xED, 0xBF, 0xBF];
    assert(!kometa::cp1251_is_valid_utf8(surrogate_lo));
    assert(!kometa::cp1251_is_valid_utf8(surrogate_hi));

    // Code points above U+10FFFF
    const above_max_1: u8[4] = [0xF4, 0x90, 0x80, 0x80];
    const above_max_2: u8[4] = [0xF5, 0x80, 0x80, 0x80];
    assert(!kometa::cp1251_is_valid_utf8(above_max_1));
    assert(!kometa::cp1251_is_valid_utf8(above_max_2));

    // Unexpected continuation and truncated sequences
    const stray_cont: u8[1] = [0x80];
    const trunc_2:    u8[1] = [0xD0];
    const trunc_3:    u8[2] = [0xE2, 0x80];
    const trunc_4:    u8[3] = [0xF0, 0x9F, 0x8E];
    assert(!kometa::cp1251_is_valid_utf8(stray_cont));
    assert(!kometa::cp1251_is_valid_utf8(trunc_2));
    assert(!kometa::cp1251_is_valid_utf8(trunc_3));
    assert(!kometa::cp1251_is_valid_utf8(trunc_4));
}

fn test_table_and_raw_cp1251() {
    // Spot-check critical Windows-1251 code points in the 128-entry LUT
    assert(kometa::CP1251_TO_UNICODE[0x80 - 0x80] == 0x0402);
    assert(kometa::CP1251_TO_UNICODE[0x81 - 0x80] == 0x0403);
    assert(kometa::CP1251_TO_UNICODE[0x82 - 0x80] == 0x201A);
    assert(kometa::CP1251_TO_UNICODE[0x85 - 0x80] == 0x2026);
    assert(kometa::CP1251_TO_UNICODE[0x93 - 0x80] == 0x201C);
    assert(kometa::CP1251_TO_UNICODE[0x94 - 0x80] == 0x201D);
    assert(kometa::CP1251_TO_UNICODE[0x96 - 0x80] == 0x2013);
    assert(kometa::CP1251_TO_UNICODE[0x97 - 0x80] == 0x2014);
    assert(kometa::CP1251_TO_UNICODE[0x98 - 0x80] == 0xFFFD);
    assert(kometa::CP1251_TO_UNICODE[0xA8 - 0x80] == 0x0401);
    assert(kometa::CP1251_TO_UNICODE[0xAB - 0x80] == 0x00AB);
    assert(kometa::CP1251_TO_UNICODE[0xB8 - 0x80] == 0x0451);
    assert(kometa::CP1251_TO_UNICODE[0xBB - 0x80] == 0x00BB);
    assert(kometa::CP1251_TO_UNICODE[0xC0 - 0x80] == 0x0410);
    assert(kometa::CP1251_TO_UNICODE[0xFF - 0x80] == 0x044F);

    // Raw CP1251 bytes for "Привет, мир! Ёлка — 2026"
    const raw_ru: u8[24] = [
        0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x2C, 0x20,
        0xEC, 0xE8, 0xF0, 0x21, 0x20, 0xA8, 0xEB, 0xEA,
        0xE0, 0x20, 0x97, 0x20, 0x32, 0x30, 0x32, 0x36,
    ];
    assert(!kometa::cp1251_is_valid_utf8(raw_ru));

    var out: u8[..128] = [];
    assert(kometa::cp1251_decode_to_utf8(raw_ru, out));
    assert(out == "Привет, мир! Ёлка — 2026");

    out.clear();
    assert(kometa::cp1251_normalize_icy_text(raw_ru, out));
    assert(out == "Привет, мир! Ёлка — 2026");

    // CP1251 typography and Cyrillic extensions: "ЂЃ‚…€«»“”–—№"
    const raw_punct: u8[12] = [
        0x80, 0x81, 0x82, 0x85, 0x88, 0xAB,
        0xBB, 0x93, 0x94, 0x96, 0x97, 0xB9,
    ];
    out.clear();
    assert(kometa::cp1251_decode_to_utf8(raw_punct, out));
    assert(out == "ЂЃ‚…€«»“”–—№");

    // Undefined CP1251 slot 0x98 -> U+FFFD (EF BF BD)
    const raw_undef:      u8[3] = [0x41, 0x98, 0x42];
    const expected_undef: u8[5] = [0x41, 0xEF, 0xBF, 0xBD, 0x42];
    out.clear();
    assert(kometa::cp1251_decode_to_utf8(raw_undef, out));
    assert(out == expected_undef);

    out.clear();
    assert(kometa::cp1251_normalize_icy_text(raw_undef, out));
    assert(out == expected_undef);
}

fn test_ascii_and_valid_utf8_passthrough() {
    var out: u8[..128] = [];

    // Empty input
    assert(!kometa::cp1251_looks_like_mojibake(""));
    assert(kometa::cp1251_normalize_icy_text("", out));
    assert(out.len == 0);

    // Pure ASCII passthrough
    let ascii = "Kometa FM - Live Stream 128kbps";
    assert(!kometa::cp1251_looks_like_mojibake(ascii));
    assert(kometa::cp1251_normalize_icy_text(ascii, out));
    assert(out == ascii);

    // Valid UTF-8 Cyrillic passthrough
    let utf8_ru = "Привет, мир! Ёлка — 2026";
    assert(!kometa::cp1251_looks_like_mojibake(utf8_ru));
    out.clear();
    assert(kometa::cp1251_normalize_icy_text(utf8_ru, out));
    assert(out == utf8_ru);

    // Valid UTF-8 with 4-byte emoji passthrough
    let utf8_emoji = "🎵 Радио Комета";
    assert(!kometa::cp1251_looks_like_mojibake(utf8_emoji));
    out.clear();
    assert(kometa::cp1251_normalize_icy_text(utf8_emoji, out));
    assert(out == utf8_emoji);
}

fn test_mojibake_repair() {
    var out: u8[..128] = [];

    // "Радио Комета" encoded CP1251 -> read as Latin-1 -> encoded UTF-8
    const moji_kometa: u8[23] = [
        0xC3, 0x90, 0xC3, 0xA0, 0xC3, 0xA4, 0xC3, 0xA8,
        0xC3, 0xAE, 0x20, 0xC3, 0x8A, 0xC3, 0xAE, 0xC3,
        0xAC, 0xC3, 0xA5, 0xC3, 0xB2, 0xC3, 0xA0,
    ];
    assert(kometa::cp1251_is_valid_utf8(moji_kometa));
    assert(kometa::cp1251_looks_like_mojibake(moji_kometa));
    assert(kometa::cp1251_normalize_icy_text(moji_kometa, out));
    assert(out == "Радио Комета");

    // "Ёлка — 2026" double-encoded (exercises 0xA8 Ё and 0x97 em-dash via 0xC2 lead)
    const moji_elka: u8[16] = [
        0xC2, 0xA8, 0xC3, 0xAB, 0xC3, 0xAA, 0xC3, 0xA0,
        0x20, 0xC2, 0x97, 0x20, 0x32, 0x30, 0x32, 0x36,
    ];
    assert(kometa::cp1251_is_valid_utf8(moji_elka));
    assert(kometa::cp1251_looks_like_mojibake(moji_elka));
    out.clear();
    assert(kometa::cp1251_normalize_icy_text(moji_elka, out));
    assert(out == "Ёлка — 2026");

    // Mixed ASCII + Russian mojibake: "DJ Smash - Москва"
    const moji_mixed: u8[23] = [
        0x44, 0x4A, 0x20, 0x53, 0x6D, 0x61, 0x73, 0x68,
        0x20, 0x2D, 0x20, 0xC3, 0x8C, 0xC3, 0xAE, 0xC3,
        0xB1, 0xC3, 0xAA, 0xC3, 0xA2, 0xC3, 0xA0,
    ];
    assert(kometa::cp1251_looks_like_mojibake(moji_mixed));
    out.clear();
    assert(kometa::cp1251_normalize_icy_text(moji_mixed, out));
    assert(out == "DJ Smash - Москва");

    // Non-adjacent Cyrillic initials ("А. Б. В.") caught by high-ratio cluster check
    const moji_abbr: u8[11] = [
        0xC3, 0x80, 0x2E, 0x20, 0xC3, 0x81, 0x2E, 0x20,
        0xC3, 0x82, 0x2E,
    ];
    assert(kometa::cp1251_looks_like_mojibake(moji_abbr));
    out.clear();
    assert(kometa::cp1251_normalize_icy_text(moji_abbr, out));
    assert(out == "А. Б. В.");
}

fn check_european_preserved(s: const u8[:]) {
    var out: u8[..128] = [];
    assert(kometa::cp1251_is_valid_utf8(s));
    assert(!kometa::cp1251_looks_like_mojibake(s));
    assert(kometa::cp1251_normalize_icy_text(s, out));
    assert(out == s);
}

fn test_european_diacritics_preserved() {
    check_european_preserved("Café");
    check_european_preserved("Über");
    check_european_preserved("Björk");
    check_european_preserved("Édith Piaf");
    check_european_preserved("Motörhead");
    check_european_preserved("Röyksopp");
    check_european_preserved("Crème Brûlée");
    check_european_preserved("Sigur Rós - Ágætis byrjun");
}

fn test_truncated_utf8_fallback() {
    var out: u8[..64] = [];

    // Truncated 2-byte UTF-8 [0xD0] falls back to CP1251 'Р'
    const trunc_2: u8[1] = [0xD0];
    assert(kometa::cp1251_normalize_icy_text(trunc_2, out));
    assert(out == "Р");

    // Truncated 3-byte UTF-8 [0xE2, 0x80] falls back to CP1251 "вЂ"
    const trunc_3: u8[2] = [0xE2, 0x80];
    out.clear();
    assert(kometa::cp1251_normalize_icy_text(trunc_3, out));
    assert(out == "вЂ");

    // Truncated 4-byte UTF-8 [0xF0, 0x9F, 0x8E] falls back to CP1251 "рџЋ"
    const trunc_4: u8[3] = [0xF0, 0x9F, 0x8E];
    out.clear();
    assert(kometa::cp1251_normalize_icy_text(trunc_4, out));
    assert(out == "рџЋ");
}

fn test_capacity_overflow_rollback() {
    // 1. Raw CP1251 decode overflow on empty and pre-populated buffer
    const raw_privet: u8[6] = [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2]; // 12 UTF-8 bytes
    var tiny: u8[..10] = [];
    assert(!kometa::cp1251_decode_to_utf8(raw_privet, tiny));
    assert(tiny.len == 0);

    tiny.append("keep:");
    assert(!kometa::cp1251_decode_to_utf8(raw_privet, tiny));
    assert(tiny == "keep:");
    assert(!kometa::cp1251_normalize_icy_text(raw_privet, tiny));
    assert(tiny == "keep:");

    // 2. Mojibake repair overflow preserves existing buffer contents
    const moji_kometa: u8[23] = [
        0xC3, 0x90, 0xC3, 0xA0, 0xC3, 0xA4, 0xC3, 0xA8,
        0xC3, 0xAE, 0x20, 0xC3, 0x8A, 0xC3, 0xAE, 0xC3,
        0xAC, 0xC3, 0xA5, 0xC3, 0xB2, 0xC3, 0xA0,
    ];
    assert(!kometa::cp1251_normalize_icy_text(moji_kometa, tiny));
    assert(tiny == "keep:");

    // 3. Valid UTF-8 copy overflow preserves existing buffer contents
    assert(!kometa::cp1251_normalize_icy_text("0123456789", tiny));
    assert(tiny == "keep:");
}

fn main() {
    test_utf8_validation();
    test_table_and_raw_cp1251();
    test_ascii_and_valid_utf8_passthrough();
    test_mojibake_repair();
    test_european_diacritics_preserved();
    test_truncated_utf8_fallback();
    test_capacity_overflow_rollback();
    print("cp1251 tests ok\n");
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: marquee tests ok
import std;
import os;
import loon from "nicodes/loon@v0.7.1";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import kometa_tui from "../tui";

fn is_valid_utf8_strict(s: const u8[:]) -> bool {
    var i: i64 = 0;
    while i < s.len {
        let b0 = s[i] as u32;
        if b0 < 0x80 {
            i += 1;
            continue;
        }
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard i + 1 < s.len else { return false; }
            let b1 = s[i + 1] as u32;
            guard (b1 & 0xC0) == 0x80 else { return false; }
            i += 2;
            continue;
        }
        if b0 >= 0xE0 && b0 <= 0xEF {
            guard i + 2 < s.len else { return false; }
            let b1 = s[i + 1] as u32;
            let b2 = s[i + 2] as u32;
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 else { return false; }
            if b0 == 0xE0 && b1 < 0xA0 { return false; }
            if b0 == 0xED && b1 >= 0xA0 { return false; }
            i += 3;
            continue;
        }
        if b0 >= 0xF0 && b0 <= 0xF4 {
            guard i + 3 < s.len else { return false; }
            let b1 = s[i + 1] as u32;
            let b2 = s[i + 2] as u32;
            let b3 = s[i + 3] as u32;
            guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 else { return false; }
            if b0 == 0xF0 && b1 < 0x90 { return false; }
            if b0 == 0xF4 && b1 >= 0x90 { return false; }
            i += 4;
            continue;
        }
        return false;
    }
    return true;
}

fn test_short_text_no_scroll() {
    var out: u8[..128] = [];
    let short_ascii = "Kometa FM";
    for t in [0 as u64, 10, 66, 120, 500] {
        kometa_tui::tui_marquee_window(short_ascii, 16, t, 0, out);
        assert(out[..] == short_ascii);
        kometa_tui::tui_utf8_truncate_dots(short_ascii, 16, out);
        assert(out[..] == short_ascii);
    }

    let short_ru = "Привет";
    assert(kometa_tui::tui_utf8_count_runes(short_ru) == 6);
    assert(kometa_tui::tui_utf8_display_width(short_ru) == 6);
    kometa_tui::tui_marquee_window(short_ru, 6, 99, 0, out);
    assert(out[..] == "Привет");
    kometa_tui::tui_utf8_truncate_dots(short_ru, 6, out);
    assert(out[..] == "Привет");
}

fn test_truncate_dots_utf8_and_narrow() {
    var out: u8[..128] = [];
    let ru = "Привет мир";

    kometa_tui::tui_utf8_truncate_dots(ru, 0, out);
    assert(out.len == 0);
    kometa_tui::tui_utf8_truncate_dots(ru, 1, out);
    assert(out[..] == ".");
    kometa_tui::tui_utf8_truncate_dots(ru, 2, out);
    assert(out[..] == "..");
    kometa_tui::tui_utf8_truncate_dots(ru, 3, out);
    assert(out[..] == "...");
    kometa_tui::tui_utf8_truncate_dots(ru, 6, out);
    assert(out[..] == "При...");
    assert(is_valid_utf8_strict(out[..]));

    // Wide emoji must never be sliced and must respect column budget strictly.
    let mix_fit = "AB🎵CD";
    kometa_tui::tui_utf8_truncate_dots(mix_fit, 6, out);
    assert(out[..] == "AB🎵CD");

    let mix_over = "AB🎵CDE";
    kometa_tui::tui_utf8_truncate_dots(mix_over, 6, out);
    assert(out[..] == "AB...");
    assert(kometa_tui::tui_utf8_display_width(out[..]) <= 6);
    assert(is_valid_utf8_strict(out[..]));

    kometa_tui::tui_utf8_truncate_dots(mix_over, 5, out);
    assert(out[..] == "AB...");
    assert(kometa_tui::tui_utf8_display_width(out[..]) <= 5);
    assert(is_valid_utf8_strict(out[..]));
}

fn test_marquee_gentle_ping_pong_and_cyrillic() {
    var out: u8[..128] = [];
    // 10 runes ("АБВГДЕЖЗИЙ"), window 6 => max_off = 4
    let text = "АБВГДЕЖЗИЙ";
    assert(kometa_tui::tui_utf8_count_runes(text) == 10);

    assert(kometa_tui::tui_marquee_offset(text, 6, 0) == 0);
    assert(kometa_tui::tui_marquee_offset(text, 6, 65) == 0);
    assert(kometa_tui::tui_marquee_offset(text, 6, 66) == 1);
    assert(kometa_tui::tui_marquee_offset(text, 6, 84) == 4);
    assert(kometa_tui::tui_marquee_offset(text, 6, 138) == 3);
    assert(kometa_tui::tui_marquee_offset(text, 6, 153) == 0);

    // 1. Start hold [0..65]: calm offset 0
    kometa_tui::tui_marquee_window(text, 6, 0, 0, out);
    assert(out[..] == "АБВГДЕ");
    kometa_tui::tui_marquee_window(text, 6, 65, 0, out);
    assert(out[..] == "АБВГДЕ");

    // 2. Smooth forward scroll (1 char every 6 ticks):
    //    66..71 -> off=1, 72..77 -> off=2, 78..83 -> off=3
    kometa_tui::tui_marquee_window(text, 6, 66, 0, out);
    assert(out[..] == "БВГДЕЖ");
    kometa_tui::tui_marquee_window(text, 6, 71, 0, out);
    assert(out[..] == "БВГДЕЖ");
    kometa_tui::tui_marquee_window(text, 6, 72, 0, out);
    assert(out[..] == "ВГДЕЖЗ");
    kometa_tui::tui_marquee_window(text, 6, 78, 0, out);
    assert(out[..] == "ГДЕЖЗИ");

    // 3. End hold [84..137]: 54 ticks at max_off=4 ("ДЕЖЗИЙ")
    kometa_tui::tui_marquee_window(text, 6, 84, 0, out);
    assert(out[..] == "ДЕЖЗИЙ");
    kometa_tui::tui_marquee_window(text, 6, 137, 0, out);
    assert(out[..] == "ДЕЖЗИЙ");

    // 4. Gentle return [138..152]: 1 char every 5 ticks (3 -> 2 -> 1)
    kometa_tui::tui_marquee_window(text, 6, 138, 0, out);
    assert(out[..] == "ГДЕЖЗИ");
    kometa_tui::tui_marquee_window(text, 6, 143, 0, out);
    assert(out[..] == "ВГДЕЖЗ");
    kometa_tui::tui_marquee_window(text, 6, 148, 0, out);
    assert(out[..] == "БВГДЕЖ");

    // 5. Cycle wraps seamlessly to start hold at 153
    kometa_tui::tui_marquee_window(text, 6, 153, 0, out);
    assert(out[..] == "АБВГДЕ");

    // 6. Reset baseline (`reset_gen`) restarts cleanly at start hold
    kometa_tui::tui_marquee_window(text, 6, 1084, 1000, out);
    assert(out[..] == "ДЕЖЗИЙ");
    kometa_tui::tui_marquee_window(text, 6, 1005, 1000, out);
    assert(out[..] == "АБВГДЕ");
    kometa_tui::tui_marquee_window(text, 6, 995, 1000, out);
    assert(out[..] == "АБВГДЕ");
}

fn test_marquee_emoji_and_dynamic_buffer() {
    var dyn_out: u8[>..] = [];
    let mixed = "🎵 Привет — Radio Kometa 2026 🎧";
    for i in 400 {
        let t = i as u64;
        kometa_tui::tui_marquee_window(mixed, 14, t, 0, dyn_out);
        assert(is_valid_utf8_strict(dyn_out[..]));
        assert(kometa_tui::tui_utf8_display_width(dyn_out[..]) <= 14);
        assert(dyn_out.len > 0);
    }

    // Long cycling test verifies smooth ping-pong and wrap without corruption.
    var fixed_out: u8[..256] = [];
    kometa_tui::tui_marquee_window(mixed, 10, 0, 0, fixed_out);
    assert(is_valid_utf8_strict(fixed_out[..]));
    assert(kometa_tui::tui_utf8_display_width(fixed_out[..]) <= 10);
}

fn main() {
    test_short_text_no_scroll();
    test_truncate_dots_utf8_and_narrow();
    test_marquee_gentle_ping_pong_and_cyrillic();
    test_marquee_emoji_and_dynamic_buffer();
    print("marquee tests ok\n");
}

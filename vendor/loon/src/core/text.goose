namespace loon;

import std;
import .unicode_data;

// The low four bits in the property table hold Grapheme_Cluster_Break.
const GCB_MASK = 15;
const CR = 1;
const LF = 2;
const CONTROL = 3;
const EXTEND = 4;
const ZWJ = 5;
const REGIONAL_INDICATOR = 6;
const PREPEND = 7;
const SPACING_MARK = 8;
const HANGUL_L = 9;
const HANGUL_V = 10;
const HANGUL_T = 11;
const HANGUL_LV = 12;
const HANGUL_LVT = 13;

const INCB_MASK = 48;
const INCB_CONSONANT = 16;
const INCB_EXTEND = 32;
const INCB_LINKER = 48;
const PICTOGRAPHIC = 64;
const EMOJI_PRESENTATION = 128;
const WIDE = 256;
const EMOJI = 512;

struct Rune { value: i64, end: i64, valid: bool }
struct Grapheme { end: i64, width: i32, replace: bool }

fn detail_decode(text: const u8[:], at: i64) -> Rune {
    let lead = text[at] as i64;
    if lead < 0x80 { return Rune { lead, at + 1, true }; }
    if lead < 0xC2 || lead > 0xF4 { return Rune { 0xFFFD, at + 1, false }; }

    let size = if lead < 0xE0 { 2 } else if lead < 0xF0 { 3 } else { 4 };
    var value = lead & (0x7F >> size);
    var end = at + 1;
    while end - at < size && end < text.len {
        let byte = text[end] as i64;
        if byte < 0x80 || byte > 0xBF { break; }
        if end == at + 1 && ((lead == 0xE0 && byte < 0xA0) || (lead == 0xED && byte >= 0xA0)
                            || (lead == 0xF0 && byte < 0x90) || (lead == 0xF4 && byte >= 0x90)) { break; }
        value = (value << 6) | (byte & 0x3F);
        end += 1;
    }
    if end - at == size { return Rune { value, end, true }; }
    return Rune { 0xFFFD, end, false };
}

fn detail_properties(code: i64) -> u16 {
    if code < 0x80 {
        if code == 13 { return CR; }
        if code == 10 { return LF; }
        if code < 32 || code == 127 { return CONTROL; }
        if (code >= 48 && code <= 57) || code == 35 || code == 42 { return EMOJI; }
        return 0;
    }
    if code >= 0xAC00 && code <= 0xD7A3 {
        return WIDE | (if (code - 0xAC00) % 28 == 0 { HANGUL_LV } else { HANGUL_LVT });
    }
    var lo = 0;
    var hi = UNICODE_PROPERTIES.len;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let range = UNICODE_PROPERTIES[mid];
        if code < range.first { hi = mid; }
        else if code > range.last { lo = mid + 1; }
        else { return range.flags; }
    }
    return 0;
}

fn detail_is_control(kind: u16) -> bool { kind == CR || kind == LF || kind == CONTROL }

fn detail_is_base(kind: u16) -> bool {
    kind != EXTEND && kind != ZWJ && kind != PREPEND && kind != SPACING_MARK
}

// Unicode Standard Annex #29, rules GB3 through GB13, in precedence order.
fn detail_break(previous: u16, next: u16, indic_linked: bool, emoji_zwj: bool, odd_ri: bool) -> bool {
    let a = previous & GCB_MASK;
    let b = next & GCB_MASK;
    if a == CR && b == LF { return false; }
    if detail_is_control(a) || detail_is_control(b) { return true; }
    if a == HANGUL_L && (b == HANGUL_L || b == HANGUL_V || b == HANGUL_LV || b == HANGUL_LVT) { return false; }
    if (a == HANGUL_LV || a == HANGUL_V) && (b == HANGUL_V || b == HANGUL_T) { return false; }
    if (a == HANGUL_LVT || a == HANGUL_T) && b == HANGUL_T { return false; }
    if b == EXTEND || b == ZWJ || b == SPACING_MARK || a == PREPEND { return false; }
    if indic_linked && (next & INCB_MASK) == INCB_CONSONANT { return false; }
    if emoji_zwj && (next & PICTOGRAPHIC) != 0 { return false; }
    return !(odd_ri && b == REGIONAL_INDICATOR);
}

fn detail_grapheme(text: const u8[:], at: i64) -> Grapheme {
    let byte = text[at];
    if byte >= 32 && byte < 127 && (at + 1 == text.len || text[at + 1] < 128) {
        return Grapheme { at + 1, 1, false };
    }

    let first = detail_decode(text, at);
    if !first.valid { return Grapheme { first.end, 1, true }; }
    var previous = detail_properties(first.value);
    let kind = previous & GCB_MASK;
    var base = detail_is_base(kind);
    var wide = base && (previous & WIDE) != 0;
    var emoji = base && (previous & EMOJI_PRESENTATION) != 0;
    var pictographic = (previous & PICTOGRAPHIC) != 0;
    var emoji_zwj = false;
    var odd_ri = kind == REGIONAL_INDICATOR;
    var indic = (previous & INCB_MASK) == INCB_CONSONANT;
    var indic_linked = false;
    var end = first.end;
    while end < text.len {
        let rune = detail_decode(text, end);
        if !rune.valid { break; }
        let next = detail_properties(rune.value);
        if detail_break(previous, next, indic_linked, emoji_zwj, odd_ri) { break; }

        let next_kind = next & GCB_MASK;
        if detail_is_base(next_kind) {
            base = true;
            wide = wide || (next & WIDE) != 0;
            emoji = emoji || (next & EMOJI_PRESENTATION) != 0 || emoji_zwj;
        }
        if rune.value == 0xFE0F && (previous & EMOJI) != 0 { emoji = true; }
        if rune.value == 0xFE0E && end == first.end { emoji = false; }
        if rune.value == 0x20E3 && (first.value == 35 || first.value == 42
                                    || (first.value >= 48 && first.value <= 57)) { emoji = true; }

        odd_ri = next_kind == REGIONAL_INDICATOR && !odd_ri;
        emoji_zwj = next_kind == ZWJ && pictographic;
        if next_kind != EXTEND { pictographic = (next & PICTOGRAPHIC) != 0; }
        match next & INCB_MASK {
            INCB_CONSONANT => { indic = true; indic_linked = false; },
            INCB_LINKER => { indic_linked = indic; },
            INCB_EXTEND => {},
            _ => { indic = false; indic_linked = false; },
        }
        previous = next;
        end = rune.end;
    }
    if !base || detail_is_control(kind) { return Grapheme { end, 1, true }; }
    return Grapheme { end, if wide || emoji { 2 } else { 1 }, false };
}

fn text_width(value: const u8[:]) -> i64 {
    var width = 0;
    var offset = 0;
    while offset < value.len {
        let glyph = detail_grapheme(value, offset);
        width += glyph.width;
        offset = glyph.end;
    }
    return width;
}

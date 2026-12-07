namespace loon_terminal;

import .ansi;
import src.core.text;
import std;

enum KeyCode { Character, Escape, Enter, Tab, Backspace, Up, Down, Left, Right, Home, End, Insert, Delete, PageUp, PageDown, Function }
enum KeyAction { Press, Repeat, Release }

struct Modifiers { shift: bool = false, alt: bool = false, control: bool = false, super_key: bool = false }
struct Key {
    code:        KeyCode,
    scalar:      i64       = 0,
    base_scalar: i64       = 0,
    number:      i32       = 0,
    modifiers:   Modifiers = Modifiers { .. },
    action:      KeyAction = KeyAction.Press,
}

enum MouseAction { Press, Release, Move, Scroll }
enum MouseButton { None, Left, Middle, Right, WheelUp, WheelDown, WheelLeft, WheelRight }
struct Mouse {
    x:         i32,
    y:         i32,
    action:    MouseAction,
    button:    MouseButton,
    modifiers: Modifiers = Modifiers { .. },
}

enum Interruption { None, Interrupt, Terminate, Hangup, Break }

// `Interrupt` reports a process interruption once (see `loon::InterruptMode`).
enum Event { Idle, Closed, Error, Interrupt { kind: Interruption }, Key { key: Key }, Mouse { mouse: Mouse }, Focus { focused: bool }, Paste, Resize { size: loon::TerminalSize }, Tick { id: i32 }, Message { id: i32 }, Unknown }

root struct EventDecoder {
    bytes:           u8[>..] = [],
    consumed:        i64     = 0,
    pasting:         bool    = false,
    paste_scan:      i64     = 0,
    escape_deadline: i64     = 0,
}

const MAX_EVENT_BYTES = 1048576;
const MAX_SEQUENCE = 64;

fn feed_events(decoder: EventDecoder&, bytes: const u8[:]) -> bool {
    let left = decoder.bytes.len - decoder.consumed;
    if bytes.len > MAX_EVENT_BYTES - left { return false; }
    if decoder.consumed > 0 {
        for i in left { decoder.bytes[i] = decoder.bytes[i + decoder.consumed]; }
        decoder.bytes.resize(left);
        decoder.consumed = 0;
    }
    decoder.bytes.append(bytes);
    return true;
}

fn detail_modifiers(bits: i32) -> Modifiers {
    return Modifiers { (bits & 1) != 0, (bits & 2) != 0, (bits & 4) != 0, (bits & 8) != 0 };
}

fn detail_codepoint(code: i64, modifiers: Modifiers) -> Key {
    match code {
        8, 127 => { return Key { code: KeyCode.Backspace, modifiers: modifiers, .. }; },
        9 => { return Key { code: KeyCode.Tab, modifiers: modifiers, .. }; },
        10, 13 => { return Key { code: KeyCode.Enter, modifiers: modifiers, .. }; },
        27 => { return Key { code: KeyCode.Escape, modifiers: modifiers, .. }; },
        _ => { return Key { code: KeyCode.Character, scalar: code, modifiers: modifiers, .. }; },
    }
}

fn detail_character(bytes: const u8[:], at: i64, alt: bool, flush: bool) -> Event, i64 {
    let rune = loon::detail_decode(bytes, at);
    let lead = bytes[at];
    let size = if lead < 0xC2 || lead > 0xF4 { 1 } else if lead < 0xE0 { 2 } else if lead < 0xF0 { 3 } else { 4 };
    if !flush && !rune.valid && rune.end == bytes.len && rune.end - at < size { return Event.Idle, 0; }
    var key = detail_codepoint(rune.value, Modifiers { alt: alt, .. });
    if key.code == KeyCode.Character && rune.value < 32 {
        key.modifiers.control = true;
        key.scalar = if rune.value == 0 { '@' } else if rune.value <= 26 { rune.value + 'a' - 1 } else { rune.value + '@' };
    }
    return Event.Key { key }, rune.end;
}

fn detail_navigation(final: u8, parameter: i32, modifiers: Modifiers, action: KeyAction) -> Event {
    let code = match final {
        'A' => KeyCode.Up, 'B' => KeyCode.Down, 'C' => KeyCode.Right, 'D' => KeyCode.Left,
        'H' => KeyCode.Home, 'F' => KeyCode.End, 'Z' => KeyCode.Tab,
        'P', 'Q', 'R', 'S' => KeyCode.Function,
        '~' => match parameter {
            1, 7 => KeyCode.Home, 4, 8 => KeyCode.End, 2 => KeyCode.Insert, 3 => KeyCode.Delete,
            5 => KeyCode.PageUp, 6 => KeyCode.PageDown,
            11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24 => KeyCode.Function,
            _ => KeyCode.Character,
        },
        _ => KeyCode.Character,
    };
    if code == KeyCode.Character { return Event.Unknown; }
    var key = Key { code: code, modifiers: modifiers, action: action, .. };
    if final == 'Z' { key.modifiers.shift = true; }
    if code == KeyCode.Function {
        key.number = if final != '~' { final - 'P' + 1 } else {
            parameter - 10 - (if parameter >= 17 { 1 } else { 0 }) - (if parameter >= 23 { 1 } else { 0 })
        };
    }
    return Event.Key { key };
}

fn detail_mouse(final: u8, flags: i32, x: i32, y: i32) -> Event {
    if x < 1 || y < 1 || (final != 'M' && final != 'm') { return Event.Unknown; }
    let number = flags & 3;
    let wheel = (flags & 64) != 0;
    let button = if wheel {
        match number { 0 => MouseButton.WheelUp, 1 => MouseButton.WheelDown, 2 => MouseButton.WheelLeft, _ => MouseButton.WheelRight }
    } else {
        match number { 0 => MouseButton.Left, 1 => MouseButton.Middle, 2 => MouseButton.Right, _ => MouseButton.None }
    };
    let action = if wheel { MouseAction.Scroll } else if final == 'm' { MouseAction.Release }
                 else if (flags & 32) != 0 { MouseAction.Move } else { MouseAction.Press };
    return Event.Mouse { Mouse { x - 1, y - 1, action, button, detail_modifiers((flags >> 2) & 7) } };
}

// CSI code[:shifted[:base]] ; modifiers[:event] ; text[:text...] u
fn detail_csi_u(bytes: const u8[:]) -> Event {
    var values: i64[9] = [0; 9];
    var field = 0;
    var sub = 0;
    for byte in bytes {
        if byte == ';' {
            if field == 2 { return Event.Unknown; }
            field += 1;
            sub = 0;
        } else if byte == ':' { sub += 1; }
        else if byte >= '0' && byte <= '9' {
            if sub < 3 && values[field * 3 + sub] <= 1114111 {
                values[field * 3 + sub] = 10 * values[field * 3 + sub] + byte - '0';
            }
        } else { return Event.Unknown; }
    }
    let code = values[0];
    let text = values[6];
    if code <= 0 || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff) || text > 0x10ffff
        || (text >= 0xd800 && text <= 0xdfff) { return Event.Unknown; }
    let modifiers = detail_modifiers(max(0, (values[3] as i32) - 1));
    // Kitty functional keys (modifiers, lock keys, media, keypad) live in the Private Use Area. They
    // only become text when the terminal supplies it; otherwise they are not characters.
    let functional = code >= 57344 && code <= 63743;
    if functional && text == 0 { return Event.Unknown; }
    var key = detail_codepoint(if functional { text } else { code }, modifiers);
    key.action = match values[4] { 2 => KeyAction.Repeat, 3 => KeyAction.Release, _ => KeyAction.Press };
    // The produced character wins: associated text, otherwise the shifted code when Shift is held.
    if key.code == KeyCode.Character {
        if text > 0 { key.scalar = text; }
        else if modifiers.shift && values[1] > 0 { key.scalar = values[1]; }
        key.base_scalar = values[2];
    }
    return Event.Key { key };
}

fn detail_sequence(bytes: const u8[:], final: u8) -> Event {
    if final == 'u' { return detail_csi_u(bytes); }
    if bytes.len == 0 && (final == 'I' || final == 'O') { return Event.Focus { final == 'I' }; }
    let is_mouse = bytes.len > 0 && bytes[0] == '<';
    var values: i32[4] = [0; 4];
    var count = 0;
    var modifiers_event = false;
    for byte in bytes[if is_mouse { 1 } else { 0 }..] {
        if byte == ';' || (byte == ':' && !is_mouse && count == 1) {
            if count == 3 { return Event.Unknown; }
            if byte == ':' { modifiers_event = true; }
            count += 1;
        } else if byte >= '0' && byte <= '9' && values[count] <= 1114111 {
            values[count] = 10 * values[count] + byte - '0';
        } else { return Event.Unknown; }
    }
    if is_mouse { return if count == 2 { detail_mouse(final, values[0], values[1], values[2]) } else { Event.Unknown }; }
    if final == 't' && count == 2 && values[0] == 8 {
        let size = loon::TerminalSize { values[2], values[1] };
        return if loon::valid_terminal_size(size) { Event.Resize { size } } else { Event.Unknown };
    }
    let modifiers = detail_modifiers(max(0, values[1] - 1));
    let action = if modifiers_event {
        match values[2] { 2 => KeyAction.Repeat, 3 => KeyAction.Release, _ => KeyAction.Press }
    } else { KeyAction.Press };
    if final == 'u' || (final == '~' && !modifiers_event && count == 2 && values[0] == 27) {
        let scalar = if final == 'u' { values[0] } else { values[2] };
        if scalar <= 0 || scalar > 0x10ffff || (scalar >= 0xd800 && scalar <= 0xdfff) { return Event.Unknown; }
        var key = detail_codepoint(scalar, modifiers);
        key.action = action;
        return Event.Key { key };
    }
    return detail_navigation(final, values[0], modifiers, action);
}

fn detail_escape(bytes: const u8[:], flush: bool) -> Event, i64 {
    let escape = Event.Key { Key { KeyCode.Escape, .. } };
    if bytes.len == 1 {
        if flush { return escape, 1; }
        return Event.Idle, 0;
    }
    if bytes[1] != '[' && bytes[1] != 'O' {
        if bytes[1] == 27 { return escape, 1; }
        return detail_character(bytes, 1, true, flush);
    }
    for index in 2..min(bytes.len, MAX_SEQUENCE) {
        let byte = bytes[index];
        if byte >= 0x40 && byte <= 0x7e {
            return detail_sequence(bytes[2..index], byte), index + 1;
        }
        if byte < 0x20 || byte > 0x3f { return Event.Unknown, index; }
    }
    if bytes.len >= MAX_SEQUENCE { return Event.Unknown, MAX_SEQUENCE; }
    if flush { return escape, 1; }
    return Event.Idle, 0;
}

fn next_event(decoder: EventDecoder&, text: u8[>..]&, flush: bool = false) -> Event {
    text.clear();
    loop {
        let bytes = decoder.bytes[decoder.consumed..];
        if bytes.len == 0 { return Event.Idle; }
        if decoder.pasting {
            let marker = find(bytes[decoder.paste_scan..], loon::PASTE_END);
            if marker < 0 {
                decoder.paste_scan = max(0, bytes.len - loon::PASTE_END.len + 1);
                return Event.Idle;
            }
            let end = decoder.paste_scan + marker;
            text.append(bytes[..end]);
            decoder.consumed += end + loon::PASTE_END.len;
            decoder.pasting = false;
            decoder.paste_scan = 0;
            return Event.Paste;
        }
        if bytes.len >= loon::PASTE_BEGIN.len && bytes[..loon::PASTE_BEGIN.len] == loon::PASTE_BEGIN {
            decoder.consumed += loon::PASTE_BEGIN.len;
            decoder.pasting = true;
            decoder.escape_deadline = 0;
            continue;
        }
        var event = Event.Idle;
        var used = 0;
        if bytes[0] == 27 { event, used = detail_escape(bytes, flush); }
        else { event, used = detail_character(bytes, 0, false, flush); }
        if event == Event.Unknown { text.append(bytes[..used]); }
        decoder.consumed += used;
        if used > 0 { decoder.escape_deadline = 0; }
        return event;
    }
}

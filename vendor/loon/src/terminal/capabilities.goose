namespace loon_terminal;

import .events;
import .session;
import os;
import std;

// How a terminal reports key releases: not at all (Legacy), through the kitty keyboard protocol, or
// natively through the operating system console API.
enum KeyboardProtocol { Legacy, Kitty, Console }

struct TerminalCapabilities {
    // True when the terminal answered the queries, so the fields come from it. False means they are
    // guesses from the environment.
    probed:   bool             = false,
    keyboard: KeyboardProtocol = KeyboardProtocol.Legacy,
    // The kitty keyboard flags the terminal had active when asked (zero when it did not answer).
    kitty_flags: i32 = 0,
    // Lowercase terminal name such as kitty, wezterm, ghostty, foot, iterm2, alacritty, vte, xterm,
    // windows-terminal or tmux, from the terminal's version report or the environment. Empty if unknown.
    name:    u8[..64] = [],
    version: u8[..64] = [],
    // The numbers from the primary device attributes reply.
    attributes: i64[..32] = [],
    // tmux, screen, or another multiplexer sits between the application and the real terminal.
    multiplexer: bool = false,
}

fn detail_lower(text: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    for byte in text { out.push(if byte >= 'A' && byte <= 'Z' { byte - 'A' + 'a' } else { byte }); }
    return out;
}

// Store text in a fixed-capacity field, dropping what does not fit.
fn detail_put(target: u8[..64]&, text: const u8[:]) {
    target.clear();
    target.append(text[..min(text.len, 64)]);
}

fn detail_has(text: const u8[:], part: const u8[:]) -> bool { return find(text, part) >= 0; }

// Terminals known to implement the kitty keyboard protocol.
fn detail_kitty_keyboard(name: const u8[:]) -> bool {
    for known in ["kitty", "wezterm", "ghostty", "foot", "alacritty", "iterm2", "rio"] {
        if name == known { return true; }
    }
    return false;
}

fn detail_multiplexer(name: const u8[:]) -> bool { return name == "tmux" || name == "screen"; }

// Guess from environment variables (TERM_PROGRAM, TERM, WT_SESSION, VTE_VERSION, KITTY_WINDOW_ID, TMUX).
// This is what `probe_capabilities` falls back to when the terminal does not answer in time.
fn capabilities_for(term_program: const u8[:], term: const u8[:], windows_session: const u8[:],
    vte_version: const u8[:], kitty_window: const u8[:], tmux: const u8[:] = "") -> TerminalCapabilities {
    var caps = TerminalCapabilities { .. };
    let program = detail_lower(term_program);
    let kind = detail_lower(term);
    if tmux.len > 0 || detail_has(kind, "tmux") { detail_put(caps.name, "tmux"); caps.multiplexer = true; }
    else if kitty_window.len > 0 { detail_put(caps.name, "kitty"); }
    else if windows_session.len > 0 { detail_put(caps.name, "windows-terminal"); }
    else if program[..] == "wezterm" || detail_has(kind, "wezterm") { detail_put(caps.name, "wezterm"); }
    else if program[..] == "ghostty" || detail_has(kind, "ghostty") { detail_put(caps.name, "ghostty"); }
    else if program[..] == "iterm.app" { detail_put(caps.name, "iterm2"); }
    else if program[..] == "kitty" || detail_has(kind, "kitty") { detail_put(caps.name, "kitty"); }
    else if detail_has(kind, "foot") { detail_put(caps.name, "foot"); }
    else if detail_has(kind, "alacritty") { detail_put(caps.name, "alacritty"); }
    else if kind[..] == "screen" || detail_has(kind, "screen.") { detail_put(caps.name, "screen"); caps.multiplexer = true; }
    else if vte_version.len > 0 { detail_put(caps.name, "vte"); detail_put(caps.version, vte_version); }
    else if detail_has(kind, "xterm") { detail_put(caps.name, "xterm"); }
    else if program.len > 0 { detail_put(caps.name, program); }
    caps.keyboard = if detail_kitty_keyboard(caps.name) { KeyboardProtocol.Kitty } else { KeyboardProtocol.Legacy };
    return caps;
}

fn detect_capabilities() -> TerminalCapabilities {
    var program:         u8[>..] = [];
    var term:            u8[>..] = [];
    var windows_session: u8[>..] = [];
    var vte:             u8[>..] = [];
    var kitty:           u8[>..] = [];
    var tmux:            u8[>..] = [];
    env("TERM_PROGRAM", program);
    env("TERM", term);
    env("WT_SESSION", windows_session);
    env("VTE_VERSION", vte);
    env("KITTY_WINDOW_ID", kitty);
    env("TMUX", tmux);
    return capabilities_for(program, term, windows_session, vte, kitty, tmux);
}

// Number parsing for replies: digits only, bounded.
fn detail_digits(bytes: const u8[:], at: i64, value: i64&) -> i64 {
    var end = at;
    var number: i64 = 0;
    while end < bytes.len && bytes[end] >= '0' && bytes[end] <= '9' && end - at < 9 {
        number = number * 10 + (bytes[end] - '0');
        end++;
    }
    value = number;
    return end;
}

// What `parse_replies` found in a stretch of terminal input.
struct Replies {
    kitty:       bool      = false,
    kitty_flags: i32       = 0,
    attributes:  bool      = false,
    numbers:     i64[..32] = [],
    version:     u8[..64]  = [],
    has_version: bool      = false,
}

// Take the answers to `probe_capabilities`' queries out of `bytes`, appending everything else (typed
// input) to `rest`. An unfinished reply at the end stays in `rest`.
fn parse_replies(bytes: const u8[:], replies: Replies&, rest: u8[>..]&) {
    var at = 0;
    while at < bytes.len {
        if bytes[at] != 27 || at + 1 >= bytes.len { rest.push(bytes[at]); at++; continue; }
        // CSI ? digits u (kitty flags) and CSI ? digits ; ... c (device attributes).
        if bytes[at + 1] == '[' && at + 2 < bytes.len && bytes[at + 2] == '?' {
            var numbers: i64[>..] = [];
            var cursor = at + 3;
            var value: i64 = 0;
            var done = false;
            var final: u8 = 0;
            while cursor < bytes.len && !done {
                let next = detail_digits(bytes, cursor, value);
                if next == cursor && bytes[cursor] != ';' && bytes[cursor] != 'u' && bytes[cursor] != 'c' { break; }
                if next > cursor { numbers.push(value); }
                cursor = next;
                if cursor >= bytes.len { break; }
                if bytes[cursor] == ';' { cursor++; continue; }
                if bytes[cursor] == 'u' || bytes[cursor] == 'c' { final = bytes[cursor]; cursor++; done = true; }
                else { break; }
            }
            if done && final == 'u' && numbers.len <= 1 {
                replies.kitty = true;
                replies.kitty_flags = if numbers.len == 1 { numbers[0] as i32 } else { 0 };
                at = cursor;
                continue;
            }
            if done && final == 'c' {
                replies.attributes = true;
                for number in numbers { if replies.numbers.len < 32 { replies.numbers.push(number); } }
                at = cursor;
                continue;
            }
        }
        // DCS > | text ST (terminal name and version).
        if bytes[at + 1] == 'P' && at + 3 < bytes.len && bytes[at + 2] == '>' && bytes[at + 3] == '|' {
            var cursor = at + 4;
            while cursor < bytes.len && bytes[cursor] != 7 && !(bytes[cursor] == 27 && cursor + 1 < bytes.len && bytes[cursor + 1] == '\\') {
                cursor++;
            }
            if cursor < bytes.len && cursor - at < 200 {
                replies.has_version = true;
                detail_put(replies.version, bytes[at + 4..cursor]);
                at = if bytes[cursor] == 7 { cursor + 1 } else { cursor + 2 };
                continue;
            }
        }
        rest.push(bytes[at]);
        at++;
    }
}

// "kitty(0.35.2)", "WezTerm 20240203", "foot(1.16)" and similar become a lowercase name and a version.
fn detail_name_version(text: const u8[:], caps: TerminalCapabilities&) {
    var end = 0;
    while end < text.len && text[end] != '(' && text[end] != ' ' { end++; }
    if end == 0 { return; }
    detail_put(caps.name, detail_lower(text[..end]));
    var from = end;
    while from < text.len && (text[from] == '(' || text[from] == ' ') { from++; }
    var to = text.len;
    while to > from && (text[to - 1] == ')' || text[to - 1] == ' ') { to--; }
    detail_put(caps.version, text[from..to]);
    caps.multiplexer = detail_multiplexer(caps.name);
}

// Ask the terminal what it is and what it supports, then fall back to `fallback` for anything it does not
// answer within `timeout_ms`. The query asks for the kitty keyboard flags (`CSI ? u`), the terminal's name
// and version (XTVERSION) and the primary device attributes, last. Every terminal answers the last query,
// so a reply to it means the earlier ones were answered or are not supported, and the wait ends at once.
// Without a terminal that answers, the full timeout elapses. Input typed meanwhile is fed to `decoder` in
// order. Call it right after the session opens, before the first frame. On a console that reports key
// releases itself (Windows) nothing is asked and `keyboard` is Console.
fn probe_capabilities<Session>(session: Session&, decoder: EventDecoder&, timeout_ms: i32 = 200,
    fallback: TerminalCapabilities = detect_capabilities()) -> TerminalCapabilities {
    var caps = fallback;
    if !session.active { return caps; }
    if !session.detail_queries() {
        caps.keyboard = KeyboardProtocol.Console;
        return caps;
    }
    if !session.detail_write("\x1b[?u\x1b[>0q\x1b[c") { return caps; }
    let limit = clock_ns() + (clamp(timeout_ms, 1, 5000) as i64) * 1000000;
    var received: u8[>..] = [];
    var replies = Replies { .. };
    var rest: u8[>..] = [];
    while received.len < 8192 {
        let left = limit - clock_ns();
        if left <= 0 { break; }
        var bytes: u8[>..] = [];
        let result = session.input(bytes, ((left + 999999) / 1000000) as i32);
        if result == loon::Input.Data { received.append(bytes); }
        else if result != loon::Input.Timeout && result != loon::Input.Resized { break; }
        replies = Replies { .. };
        rest.clear();
        parse_replies(received, replies, rest);
        if replies.attributes { break; }
    }
    replies = Replies { .. };
    rest.clear();
    parse_replies(received, replies, rest);
    if rest.len > 0 { feed_events(decoder, rest); }
    if !replies.kitty && !replies.attributes && !replies.has_version { return caps; }
    caps.probed = true;
    if replies.has_version { detail_name_version(replies.version, caps); }
    if replies.attributes { caps.attributes = replies.numbers; }
    if replies.kitty { caps.keyboard = KeyboardProtocol.Kitty; caps.kitty_flags = replies.kitty_flags; }
    else if replies.attributes { caps.keyboard = KeyboardProtocol.Legacy; }
    return caps;
}

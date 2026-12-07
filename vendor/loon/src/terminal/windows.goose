namespace loon_windows;

import std;
import os;
import .ansi;
import .interrupt;
import .interrupt_state;
import .session;
import src.core.frame;
import src.core.layout;

struct ConsolePoint { x: i16, y: i16 }
struct ConsoleRect { left: i16, top: i16, right: i16, bottom: i16 }
struct ConsoleInfo {
    buffer:     ConsolePoint,
    cursor:     ConsolePoint,
    attributes: u16,
    window:     ConsoleRect,
    maximum:    ConsolePoint,
}

// INPUT_RECORD's largest union member is the aligned 16-byte KEY_EVENT_RECORD.
struct ConsoleRecord {
    kind: u16,
    pad 2,
    down:     i32,
    repeat:   u16,
    key:      u16,
    scan:     u16,
    unit:     u16,
    controls: u32,
}

extern "kernel32.dll" {
    fn GetStdHandle(kind: u32) -> u64;
    fn GetConsoleMode(console: u64, mode: u32&) -> i32;
    fn SetConsoleMode(console: u64, mode: u32) -> i32;
    fn GetConsoleScreenBufferInfo(console: u64, info: ConsoleInfo&) -> i32;
    fn WaitForSingleObject(handle: u64, timeout: u32) -> u32;
    fn ReadConsoleInputW(console: u64, record: ConsoleRecord&, length: u32, count: u32&) -> i32;
    fn WriteConsoleW(console: u64, buffer: const u16&, length: u32, count: u32&, reserved: u64) -> i32;
    fn MultiByteToWideChar(page: u32, flags: u32, input: const u8&, count: i32, output: u16&, capacity: i32) -> i32;
    fn CreateProcessW(application: u64, command: u16&, process_attributes: u64, thread_attributes: u64,
        inherit_handles: i32, flags: u32, environment: u64, directory: u64,
        startup: const StartupInfo&, result: ProcessInfo&) -> i32;
    fn GetExitCodeProcess(handle: u64, code: u32&) -> i32;
    fn TerminateProcess(handle: u64, code: u32) -> i32;
    fn CloseHandle(handle: u64) -> i32;
}

// Opaque STARTUPINFOW storage for the supported 64-bit Windows target.
struct StartupInfo { words: u64[13] = [0; 13] }
struct ProcessInfo { process: u64 = 0, thread: u64 = 0, process_id: u32 = 0, thread_id: u32 = 0 }

struct Session {
    active:        bool                  = false,
    stdin:         u64                   = 0,
    stdout:        u64                   = 0,
    stdin_mode:    u32                   = 0,
    stdout_mode:   u32                   = 0,
    options:       loon::TerminalOptions = loon::TerminalOptions { .. },
    presentation:  loon::Presentation    = loon::Presentation { .. },
    surrogate:     u16                   = 0,
    mouse_buttons: u32                   = 0,
    trapped:       bool                  = false,
}

fn detail_console_size(console: u64) -> loon::TerminalSize, bool {
    var info = ConsoleInfo { .. };
    if GetConsoleScreenBufferInfo(console, info) == 0 { return loon::TerminalSize { 0, 0 }, false; }
    let size = loon::TerminalSize { (info.window.right as i32) - info.window.left + 1,
                                    (info.window.bottom as i32) - info.window.top + 1 };
    return size, loon::valid_terminal_size(size);
}

fn detail_write(session: const Session&, bytes: const u8[:]) -> bool {
    var text: u16[>..] = [];
    each_utf8(bytes) { code =>
        if code <= 0xffff { text.push(code as u16); }
        else {
            let bits = code - 0x10000;
            text.push((0xd800 + (bits >> 10)) as u16);
            text.push((0xdc00 + (bits & 1023)) as u16);
        }
    };
    var at = 0;
    while at < text.len {
        var size = min(8192, text.len - at);
        if at + size < text.len && text[at + size - 1] >= 0xd800 && text[at + size - 1] <= 0xdbff {
            size -= 1;
        }
        var written: u32 = 0;
        if WriteConsoleW(session.stdout, text[at], size as u32, written, 0) == 0 || written == 0 { return false; }
        at += written;
    }
    return true;
}

// Interruptions on Windows. A handler for Ctrl+Break, console close, logoff and shutdown would need a
// function pointer that a system thread calls, which Goose cannot express, so the console reports none
// of those and the system applies its default action. What a session can see is the keyboard: in its
// raw console mode Ctrl+C arrives as a key, which `read_event` turns into an interruption.
fn interrupt_trap() -> i32 {
    if loon_terminal::interrupt_state.depth == 0 { loon_terminal::detail_state_start(); }
    loon_terminal::interrupt_state.depth++;
    return 1;
}

fn interrupt_release() {
    if loon_terminal::interrupt_state.depth > 0 { loon_terminal::interrupt_state.depth--; }
}

fn interrupt_pending() -> i32 { return loon_terminal::interrupt_state.pending; }
fn interrupt_take() -> i32 { return loon_terminal::detail_state_take(); }
fn interrupt_clear() { loon_terminal::detail_state_clear(); }
fn interrupt_request(kind: i32) { loon_terminal::detail_state_record(kind); }
// Used by sessions: whether this session should trap, and the matching release.
fn detail_enter(mode: loon::InterruptMode) -> bool { return mode != loon::InterruptMode.Off && interrupt_trap() == 1; }
fn detail_leave(trapped: bool) { if trapped { interrupt_release(); } }

fn detail_trap(_session: const Session&) -> bool { return interrupt_trap() == 1; }
fn detail_untrap(_session: const Session&) { interrupt_release(); }
fn detail_pending(_session: const Session&) -> i32 { return interrupt_pending(); }
fn detail_take(_session: const Session&) -> i32 { return interrupt_take(); }
fn detail_request(_session: const Session&, kind: i32) { interrupt_request(kind); }

fn interrupt_depth() -> i32 { return loon_terminal::interrupt_state.depth; }

fn open_handles(session: Session&, stdin: u64, stdout: u64,
                 options: loon::TerminalOptions = loon::TerminalOptions { .. }) -> bool {
    if session.active { return false; }
    var input_mode:  u32 = 0;
    var output_mode: u32 = 0;
    if GetConsoleMode(stdin, input_mode) == 0 || GetConsoleMode(stdout, output_mode) == 0 { return false; }
    let size, valid = detail_console_size(stdout);
    if !valid { return false; }
    var bytes: u8[>..] = [];
    if !loon::ansi_begin(options.viewport, size, bytes) { return false; }
    var mode = (input_mode & ~(0x257 as u32)) | 0x88;
    if options.input.mouse != loon::MouseMode.Off { mode |= 0x10; }
    let trapped = detail_enter(options.interrupts);
    if SetConsoleMode(stdin, mode) == 0 {
        detail_leave(trapped);
        return false;
    }
    if SetConsoleMode(stdout, output_mode | 0x5) == 0 {
        SetConsoleMode(stdin, input_mode);
        detail_leave(trapped);
        return false;
    }
    session.trapped = trapped;
    flush_stdout();
    session.active = true;
    session.stdin = stdin;
    session.stdout = stdout;
    session.stdin_mode = input_mode;
    session.stdout_mode = output_mode;
    session.options = options;
    session.options.size = size;
    if options.viewport.mode == loon::ViewportMode.Inline {
        session.options.viewport.area.height = loon::viewport_area(options.viewport, size).height;
    }
    session.presentation = loon::Presentation { .. };
    session.surrogate = 0;
    session.mouse_buttons = 0;
    if !detail_write(session, bytes) {
        close(session);
        return false;
    }
    return true;
}

fn open(session: Session&, options: loon::TerminalOptions = loon::TerminalOptions { .. }) -> bool {
    return open_handles(session, GetStdHandle(0xfffffff6), GetStdHandle(0xfffffff5), options);
}

fn close(session: Session&) -> bool {
    if !session.active { return true; }
    var bytes: u8[>..] = [];
    loon::ansi_end(session.options.viewport, session.options.size, bytes);
    let sent = detail_write(session, bytes);
    let input = SetConsoleMode(session.stdin, session.stdin_mode) != 0;
    let output = SetConsoleMode(session.stdout, session.stdout_mode) != 0;
    if input && output {
        session.active = false;
        session.presentation.known = false;
        session.surrogate = 0;
        detail_leave(session.trapped);
        session.trapped = false;
    }
    return sent && input && output;
}

fn detail_wide(text: const u8[:]) -> u16[>..] {
    if text.len == 0 || text.len > 131068 { return []; }
    var output: u16[>..] = [];
    output.resize(text.len + 1, 0);
    let count = MultiByteToWideChar(65001, 8, text[0], text.len as i32, output[0], text.len as i32);
    if count == 0 { return []; }
    output.resize(count + 1);
    output[count] = 0;
    return output;
}

fn detail_append_quoted(command: u8[>..]&, value: const u8[:]) {
    command.push('"');
    var slashes = 0;
    for byte in value {
        if byte == '\\' { slashes++; continue; }
        let count = if byte == '"' { slashes * 2 + 1 } else { slashes };
        for _ in count { command.push('\\'); }
        command.push(byte);
        slashes = 0;
    }
    for _ in slashes * 2 { command.push('\\'); }
    command.push('"');
}

// Run a program with this process's console. `executable` and every argument in `packed` end in a NUL.
// Returns its exit status, or 127 if it did not start. When the child fails and left the console modes
// changed, `recovery` is written and the modes restored. An interrupted wait ends the child after two seconds.
fn process(executable: const u8[:], packed: const u8[:], recovery: const u8[:]) -> i32 {
    if executable.len <= 1 { return 127; }
    var command: u8[>..] = [];
    detail_append_quoted(command, executable[..executable.len - 1]);
    var start = 0;
    for byte, end in packed {
        if byte != 0 { continue; }
        command.push(' ');
        detail_append_quoted(command, packed[start..end]);
        start = end + 1;
    }
    var text = detail_wide(command);
    if text.len == 0 || text.len > 32767 { return 127; }

    let input = GetStdHandle(0xfffffff6);
    let output = GetStdHandle(0xfffffff5);
    let error = GetStdHandle(0xfffffff4);
    var startup = StartupInfo { .. };
    startup.words[0] = 104;
    startup.words[7] = (256 as u64) << 32;
    startup.words[10] = input;
    startup.words[11] = output;
    startup.words[12] = error;

    var saved_input:  u32 = 0;
    var saved_output: u32 = 0;
    let terminal = recovery.len > 0 && GetConsoleMode(input, saved_input) != 0 && GetConsoleMode(output, saved_output) != 0;
    let trapped = (interrupt_trap() == 1);
    flush_stdout();
    var child = ProcessInfo { .. };
    var status: u32 = 127;
    if CreateProcessW(0, text[0], 0, 0, 1, 0, 0, 0, startup, child) != 0 {
        CloseHandle(child.thread);
        var sent_at = 0;
        loop {
            let waited = WaitForSingleObject(child.process, 20);
            if waited == 0 { GetExitCodeProcess(child.process, status); break; }
            if waited != 258 { break; }
            if trapped && (interrupt_pending() != 0) {
                let now = clock_ns();
                if sent_at == 0 { sent_at = now; }
                else if now - sent_at >= 2000000000 { TerminateProcess(child.process, 1); }
            }
        }
        CloseHandle(child.process);
    }

    if terminal && status != 0 {
        var current_input:  u32 = 0;
        var current_output: u32 = 0;
        GetConsoleMode(input, current_input);
        GetConsoleMode(output, current_output);
        if current_input != saved_input || current_output != saved_output {
            let ansi = detail_wide(recovery);
            var written: u32 = 0;
            if ansi.len > 0 { WriteConsoleW(output, ansi[0], (ansi.len - 1) as u32, written, 0); }
            SetConsoleMode(input, saved_input);
            SetConsoleMode(output, saved_output);
        }
    }
    if trapped { interrupt_release(); }
    return status as! i32;
}

fn detail_process(_session: const Session&, executable: const u8[:], packed: const u8[:], recovery: const u8[:]) -> i32 {
    return process(executable, packed, recovery);
}

// The console reports key releases and size changes itself and does not answer escape queries.
fn detail_queries(_session: const Session&) -> bool { return false; }

// Change which mouse, focus and key modes are on. Console key releases are always available.
fn set_input(session: Session&, modes: loon::InputModes) -> bool {
    if !session.active { return false; }
    var mode: u32 = 0;
    if GetConsoleMode(session.stdin, mode) == 0 { return false; }
    mode = if modes.mouse != loon::MouseMode.Off { mode | 0x10 } else { mode & ~(0x10 as u32) };
    if SetConsoleMode(session.stdin, mode) == 0 { return false; }
    session.options.input = modes;
    return true;
}

fn area(session: const Session&) -> loon::Rect {
    return loon_terminal::area(session);
}

fn refresh_size(session: Session&) -> bool {
    if !session.active { return false; }
    let size, valid = detail_console_size(session.stdout);
    if !valid || size == session.options.size { return false; }
    session.options.size = size;
    session.presentation.known = false;
    return true;
}

fn detail_modifiers(controls: u32) -> i32 {
    return (if (controls & 16) != 0 { 1 } else { 0 }) | (if (controls & 3) != 0 { 2 } else { 0 })
           | (if (controls & 12) != 0 { 4 } else { 0 });
}

fn detail_extended_key(record: ConsoleRecord, parameter: i64, final: u8, out: u8[>..]&) {
    let repeat = clamp(record.repeat, 1, 256);
    for i in repeat {
        out.append("\x1b[");
        loon::detail_number(out, parameter);
        out.push(';');
        loon::detail_number(out, detail_modifiers(record.controls) + 1);
        if record.down == 0 { out.append(":3"); }
        else if i > 0 { out.append(":2"); }
        out.push(final);
    }
}

fn detail_extended_navigation(record: ConsoleRecord, out: u8[>..]&) {
    let direct: u8 = match record.key {
        0x23 => 'F', 0x24 => 'H', 0x25 => 'D', 0x26 => 'A', 0x27 => 'C', 0x28 => 'B',
        0x70 => 'P', 0x71 => 'Q', 0x72 => 'R', 0x73 => 'S', _ => 0,
    };
    if direct != 0 { detail_extended_key(record, 1, direct, out); return; }
    let parameter = match record.key {
        0x21 => 5, 0x22 => 6, 0x2d => 2, 0x2e => 3,
        0x74 => 15, 0x75 => 17, 0x76 => 18, 0x77 => 19,
        0x78 => 20, 0x79 => 21, 0x7a => 23, 0x7b => 24, _ => 0,
    };
    if parameter != 0 { detail_extended_key(record, parameter, '~', out); }
}

fn detail_key(session: Session&, record: ConsoleRecord, out: u8[>..]&) {
    // Console key-up records always exist, so all_keys means the same as extended_keys here.
    let extended = session.options.input.extended_keys || session.options.input.all_keys;
    if record.down == 0 && !extended { return; }
    let unit = record.unit;
    if unit >= 0xd800 && unit <= 0xdbff {
        if session.surrogate != 0 { push_utf8(out, 0xfffd); }
        session.surrogate = unit;
        return;
    }
    var code = unit as i64;
    if session.surrogate != 0 {
        if unit >= 0xdc00 && unit <= 0xdfff {
            code = 0x10000 + (session.surrogate as i64 - 0xd800) * 1024 + (code - 0xdc00);
        } else { push_utf8(out, 0xfffd); }
        session.surrogate = 0;
    } else if unit >= 0xdc00 && unit <= 0xdfff { code = 0xfffd; }
    let repeat = clamp(record.repeat, 1, 256);
    if code != 0 {
        if extended {
            let modifiers = detail_modifiers(record.controls);
            if (modifiers & 4) != 0 && code >= 1 && code <= 26 && code != 8 && code != 9 && code != 13 {
                code += 'a' - 1;
            }
            detail_extended_key(record, code, 'u', out);
            return;
        }
        for i in repeat { push_utf8(out, code); }
        return;
    }
    if extended { detail_extended_navigation(record, out); return; }
    let escape = match record.key {
        0x21 => "\x1b[5~", 0x22 => "\x1b[6~", 0x23 => "\x1b[F", 0x24 => "\x1b[H",
        0x25 => "\x1b[D", 0x26 => "\x1b[A", 0x27 => "\x1b[C", 0x28 => "\x1b[B",
        0x2d => "\x1b[2~", 0x2e => "\x1b[3~", _ => "",
    };
    if escape != "" { for i in repeat { out.append(escape); } }
}

fn detail_mouse_report(out: u8[>..]&, flags: i32, x: i32, y: i32, released: bool = false) {
    out.append("\x1b[<");
    loon::detail_number(out, flags);
    out.push(';');
    loon::detail_number(out, x);
    out.push(';');
    loon::detail_number(out, y);
    out.push(if released { 'm' } else { 'M' });
}

fn detail_mouse(session: Session&, record: ConsoleRecord, out: u8[>..]&) {
    let mode = session.options.input.mouse;
    if mode == loon::MouseMode.Off { return; }
    // The mouse record shares the INPUT_RECORD union with the key record.
    let buttons = (record.repeat as u32) & 7;
    let previous = session.mouse_buttons;
    session.mouse_buttons = buttons;
    var info = ConsoleInfo { .. };
    if GetConsoleScreenBufferInfo(session.stdout, info) == 0 { return; }
    let x = (record.down & 0x7fff) - info.window.left + 1;
    let y = (record.down >> 16) - info.window.top + 1;
    if x < 1 || y < 1 { return; }
    let modifiers = detail_modifiers(record.scan) << 2;
    let masks: u32[3] = [1, 4, 2];
    if record.controls == 4 || record.controls == 8 {
        let negative = (record.key & 0x8000) != 0;
        let wheel: i32 = if record.controls == 4 { if negative { 65 } else { 64 } }
                    else { if negative { 66 } else { 67 } };
        detail_mouse_report(out, wheel | modifiers, x, y);
    } else if record.controls == 1 {
        if mode == loon::MouseMode.Motion || (mode == loon::MouseMode.Drag && buttons != 0) {
            var button = 3;
            for i in masks.len { if (buttons & masks[i]) != 0 { button = i; break; } }
            detail_mouse_report(out, (button as i32) | 32 | modifiers, x, y);
        }
    } else {
        for i in masks.len {
            let mask = masks[i];
            if ((previous ^ buttons) & mask) != 0 {
                detail_mouse_report(out, (i as i32) | modifiers, x, y, (buttons & mask) == 0);
            }
        }
    }
}

fn input(session: Session&, out: u8[>..]&, timeout_ms: i32 = 100) -> loon::Input {
    out.clear();
    if !session.active { return loon::Input.Closed; }
    let limit = clock_ns() + (max(timeout_ms, 0) as i64) * 1000000;
    for i in 256 {
        let remain = max(0, limit - clock_ns());
        let wait = ((remain + 999999) / 1000000) as u32;
        let status = WaitForSingleObject(session.stdin, wait);
        if status == 258 { return loon::Input.Timeout; }
        if status != 0 { return loon::Input.Error; }
        var record = ConsoleRecord { .. };
        var read: u32 = 0;
        if ReadConsoleInputW(session.stdin, record, 1, read) == 0 { return loon::Input.Error; }
        if read == 0 { return loon::Input.Closed; }
        if record.kind == 4 && refresh_size(session) { return loon::Input.Resized; }
        if record.kind == 1 { detail_key(session, record, out); }
        if record.kind == 2 { detail_mouse(session, record, out); }
        if record.kind == 16 && session.options.input.focus { out.append(if record.down != 0 { "\x1b[I" } else { "\x1b[O" }); }
        if out.len > 0 { return loon::Input.Data; }
    }
    return loon::Input.Timeout;
}

fn show(session: Session&, display: loon::Frame&, frame: const loon::Frame&) -> bool {
    return loon_terminal::show(session, display, frame);
}

fn run<Use: fn(Session&) -> bool>(options: loon::TerminalOptions = loon::TerminalOptions { .. }) -> bool {
    return loon_terminal::run<Session>(options, Use);
}

fn draw<Paint: fn(loon::Frame&)>(session: Session&, display: loon::Frame&, frame: loon::Frame&) -> bool {
    return loon_terminal::draw(session, display, frame, Paint);
}

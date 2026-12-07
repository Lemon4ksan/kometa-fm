namespace loon_test;

import .interrupt;
import .session;
import src.core.frame;
import src.core.memory;
import std;

struct WindowSize {
    cells:        loon::TerminalSize,
    pixel_width:  i32 = 0,
    pixel_height: i32 = 0,
}

root struct Session {
    active:         bool                  = false,
    options:        loon::TerminalOptions = loon::TerminalOptions { .. },
    presentation:   loon::Presentation    = loon::Presentation { .. },
    pixel_width:    i32                   = 0,
    pixel_height:   i32                   = 0,
    resized:        bool                  = false,
    pending:        u8[>..]               = [],
    writes:         u8[>..]               = [],
    trapped:        bool                  = false,
    process_calls:  i32                   = 0,
    process_status: i32                   = 0,
}

fn open(session: Session&, options: loon::TerminalOptions) -> bool {
    let view = loon::viewport_area(options.viewport, options.size);
    if session.active || view.width == 0 || view.height == 0 { return false; }
    session.options = options;
    session.presentation = loon::Presentation { .. };
    session.pixel_width = 0;
    session.pixel_height = 0;
    session.resized = false;
    session.pending.clear();
    session.writes.clear();
    session.trapped = loon_terminal::detail_enter(options.interrupts);
    session.active = true;
    return true;
}

fn detail_trap(_session: const Session&) -> bool { return loon_terminal::interrupt_trap(); }
fn detail_untrap(_session: const Session&) { loon_terminal::interrupt_release(); }
fn detail_pending(_session: const Session&) -> i32 { return loon_terminal::native_pending(); }
fn detail_take(_session: const Session&) -> i32 { return loon_terminal::native_take(); }
fn detail_request(_session: const Session&, kind: i32) { loon_terminal::native_request(kind); }

fn close(session: Session&) -> bool {
    session.active = false;
    session.pending.clear();
    loon_terminal::detail_leave(session.trapped);
    session.trapped = false;
    return true;
}

// Everything the session was asked to write since it opened, for tests of what an application sends.
fn detail_write(session: Session&, bytes: const u8[:]) -> bool {
    if session.active { session.writes.append(bytes); }
    return session.active;
}

fn set_input(session: Session&, modes: loon::InputModes) -> bool {
    if !session.active { return false; }
    session.options.input = modes;
    return true;
}

// The test session answers escape queries like a terminal when a reply was queued with `send`.
fn detail_queries(_session: const Session&) -> bool { return true; }

// A scripted child program: the next `run_process` returns this status.
fn detail_process(session: Session&, _executable: const u8[:], _packed: const u8[:], _recovery: const u8[:]) -> i32 {
    session.process_calls++;
    return session.process_status;
}

fn window_size(session: const Session&) -> WindowSize {
    return WindowSize { session.options.size, session.pixel_width, session.pixel_height };
}

fn resize(session: Session&, size: WindowSize) -> bool {
    if !session.active || !loon::valid_terminal_size(size.cells) || size.pixel_width < 0 || size.pixel_height < 0 { return false; }
    if window_size(session) != size {
        session.options.size = size.cells;
        session.pixel_width = size.pixel_width;
        session.pixel_height = size.pixel_height;
        session.presentation.known = false;
        session.resized = true;
    }
    return true;
}

fn refresh_size(session: Session&) -> bool {
    let resized = session.active && session.resized;
    session.resized = false;
    return resized;
}

fn send(session: Session&, data: const u8[:]) -> bool {
    if !session.active { return false; }
    session.pending.append(data);
    return true;
}

fn input(session: Session&, out: u8[>..]&, _timeout_ms: i32) -> loon::Input {
    out.clear();
    if !session.active { return loon::Input.Closed; }
    if refresh_size(session) { return loon::Input.Resized; }
    if session.pending.len == 0 { return loon::Input.Timeout; }
    out.append(session.pending);
    session.pending.clear();
    return loon::Input.Data;
}

fn detail_match_lines(snapshot: const u8[:], expected: const u8[:][:]) -> bool {
    var at = 0;
    for line in expected {
        if line.len >= snapshot.len - at || snapshot[at + line.len] != '\n'
            || snapshot[at..at + line.len] != line { return false; }
        at += line.len + 1;
    }
    return at == snapshot.len;
}

fn assert_frame_lines(frame: const loon::Frame&, expected: const u8[:][:]) {
    var actual: u8[>..] = [];
    loon::snapshot(frame, actual);
    assert(detail_match_lines(actual, expected));
}

fn assert_frame(frame: const loon::Frame&, expected: const loon::Frame&) {
    var changed: loon::Point[>..] = [];
    let damage = loon::diff(expected, frame, changed);
    assert(!damage.full && !damage.cursor_changed && changed.len == 0);
}

fn assert_scrollback_lines(history: const loon::Scrollback&, expected: const u8[:][:]) {
    var actual: u8[>..] = [];
    loon::snapshot_scrollback(history, actual);
    assert(detail_match_lines(actual, expected));
}

fn assert_cursor(frame: const loon::Frame&, expected: loon::Cursor) {
    assert(frame.cursor == expected);
}

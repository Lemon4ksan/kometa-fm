namespace loon_terminal;

import .ansi;
import .events;
import .interrupt;
import os;
import std;
import src.core.frame;
import src.core.layout;

fn open<Session>(session: Session&, options: loon::TerminalOptions = loon::TerminalOptions { .. }) -> bool {
    return session.open(options);
}

fn close<Session>(session: Session&) -> bool {
    return session.close();
}

fn area<Session>(session: const Session&) -> loon::Rect {
    return loon::viewport_area(session.options.viewport, session.options.size);
}

// Change which mouse, focus, paste and keyboard modes are on while the session runs.
fn set_input<Session>(session: Session&, modes: loon::InputModes) -> bool {
    return session.set_input(modes);
}

fn refresh_size<Session>(session: Session&) -> bool {
    return session.refresh_size();
}

fn input<Session>(session: Session&, out: u8[>..]&, timeout_ms: i32 = 100) -> loon::Input {
    return session.input(out, timeout_ms);
}

// Let a terminal sequence finish even when the caller uses short timer waits.
fn detail_escape_deadline(decoder: EventDecoder&, now: i64) -> i64 {
    if decoder.pasting || decoder.consumed == decoder.bytes.len || decoder.bytes[decoder.consumed] != 27 {
        decoder.escape_deadline = 0;
    } else if decoder.escape_deadline == 0 {
        decoder.escape_deadline = now + 50000000;
    }
    return decoder.escape_deadline;
}

// Ctrl+C is an ordinary key while a terminal is in raw mode, on every system. Unless interrupts are Off
// it is the interruption other systems deliver as a signal: the key is consumed and recorded, so
// `run_loop` stops (Quit) or `read_event` reports it once (Report). A second Ctrl+C before the first has
// been cleared reaches the application as a key, so it can still end a program that ignores the first.
fn detail_keyboard_interrupt<Session>(session: Session&, event: Event) -> Event {
    if session.options.interrupts == loon::InterruptMode.Off { return event; }
    match event {
        Key key => {
            let modifiers = key.key.modifiers;
            if key.key.code != KeyCode.Character || !modifiers.control || modifiers.alt || key.key.scalar != 'c' { return event; }
            if key.key.action == KeyAction.Release { return Event.Idle; }
            if session.detail_pending() != 0 { return event; }
            session.detail_request(1);
            return Event.Idle;
        },
        _ => { return event; },
    }
}

fn read_event<Session>(session: Session&, decoder: EventDecoder&, text: u8[>..]&, timeout_ms: i32 = 100) -> Event {
    let deadline = clock_ns() + max(timeout_ms as i64, 0) * 1000000;
    var bytes: u8[>..] = [];
    var read_once = false;
    loop {
        if session.options.interrupts == loon::InterruptMode.Report {
            let kind = kind_of(session.detail_take());
            if kind != Interruption.None { return Event.Interrupt { kind }; }
        }
        let decoded = next_event(decoder, text);
        let event = detail_keyboard_interrupt(session, decoded);
        if event != decoded {
            if session.options.interrupts == loon::InterruptMode.Report { continue; }
            return Event.Idle;
        }
        if event != Event.Idle { return event; }
        let now = clock_ns();
        let escape_at = detail_escape_deadline(decoder, now);
        if read_once && now >= deadline { return Event.Idle; }
        let wake = if escape_at > 0 { min(deadline, escape_at) } else { deadline };
        let wait = (max(0, wake - now) + 999999) / 1000000;
        match session.input(bytes, min(wait, 2147483647) as i32) {
            Timeout => {
                if escape_at > 0 && clock_ns() >= escape_at { return next_event(decoder, text, true); }
                return Event.Idle;
            },
            Closed => {
                let remaining = next_event(decoder, text, true);
                return if remaining == Event.Idle { Event.Closed } else { remaining };
            },
            Error => { return Event.Error; },
            Resized => { return Event.Resize { session.options.size }; },
            Data => {
                if !feed_events(decoder, bytes) {
                    decoder.bytes.clear();
                    decoder.consumed = 0;
                    decoder.pasting = false;
                    decoder.paste_scan = 0;
                    decoder.escape_deadline = 0;
                    return Event.Error;
                }
                read_once = true;
            },
        }
    }
}

fn show<Session>(session: Session&, display: loon::Frame&, frame: const loon::Frame&) -> bool {
    if !session.active { return false; }
    var bytes: u8[>..] = [];
    if !loon::stage_frame(session.presentation, display, frame, session.options, bytes) { return false; }
    if bytes.len == 0 { return true; }
    if !session.detail_write(bytes) {
        session.presentation.known = false;
        return false;
    }
    loon::commit_frame(session.presentation, display, frame, session.options);
    return true;
}

fn run<Session, Use: fn(Session&) -> bool>(options: loon::TerminalOptions = loon::TerminalOptions { .. }) -> bool {
    var session = Session { .. };
    if !session.open(options) { return false; }
    defer { if session.active { session.close(); } }
    let completed = Use(session);
    let restored = session.close();
    return completed && restored;
}

fn draw<Session, Paint: fn(loon::Frame&)>(session: Session&, display: loon::Frame&, frame: loon::Frame&) -> bool {
    return try_draw(session, display, frame) { view =>
        Paint(view);
        true
    };
}

fn try_draw<Session, Paint: fn(loon::Frame&) -> bool>(session: Session&, display: loon::Frame&, frame: loon::Frame&) -> bool {
    if !session.active { return false; }
    let view = area(session);
    if !loon::begin(frame, view.width, view.height) { return false; }
    return Paint(frame) && show(session, display, frame);
}

// Repaint the last displayed frame below the inserted rows.
fn insert_before<Session, Paint: fn(loon::Frame&)>(session: Session&, display: const loon::Frame&, height: i32) -> bool {
    if !session.active || session.options.viewport.mode != loon::ViewportMode.Inline || height <= 0 { return false; }
    let view = area(session);
    if display.area != view { return false; }
    var log = loon::Frame { .. };
    if !loon::begin(log, view.width, height) { return false; }
    Paint(log);
    var bytes: u8[>..] = [];
    if !loon::ansi_insert_before(session.options, log, display, bytes) { return false; }
    let written = session.detail_write(bytes);
    if !written { session.presentation.known = false; }
    return written;
}

// End is exclusive. A positive row count scrolls up and a negative one scrolls down.
fn scroll_region<Session>(session: Session&, start: i32, end: i32, rows: i32) -> bool {
    if !session.active { return false; }
    var bytes: u8[>..] = [];
    if !loon::ansi_scroll_region(session.options, start, end, rows, bytes) { return false; }
    if bytes.len == 0 { return true; }
    session.presentation.known = false;
    return session.detail_write(bytes);
}

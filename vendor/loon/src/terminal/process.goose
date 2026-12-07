namespace loon_terminal;

import .ansi;
import .interrupt;
import .session;
import std;

// NUL-terminated arguments keep paths and user-provided values out of a shell. False if an argument
// contains a NUL byte.
fn detail_pack(executable: const u8[:], args: const u8[:][:], path: u8[>..]&, packed: u8[>..]&) -> bool {
    if executable.len == 0 { return false; }
    for byte in executable { if byte == 0 { return false; } }
    for argument in args {
        for byte in argument { if byte == 0 { return false; } }
        packed.append(argument);
        packed.push(0);
    }
    path.append(executable);
    path.push(0);
    return true;
}

// What puts a terminal right after a child program that crashed in the middle of a session of its own:
// leave the alternate screen, show the cursor, reset styles, and turn off every mouse, focus, paste and
// keyboard mode Loon can enable.
fn detail_recovery(out: u8[>..]&) {
    loon::ansi_end(loon::Viewport { .. }, loon::TerminalSize { 80, 24 }, out);
    for mouse in [loon::MouseMode.Buttons, loon::MouseMode.Drag, loon::MouseMode.Motion] {
        loon::ansi_input_modes(loon::InputModes { mouse: mouse, focus: true, paste: true, extended_keys: true, .. }, false, out);
    }
}

// The terminal as a program that is run from it sees it, before the application starts a session.
struct Suspended {
    ok:      bool                  = false,
    options: loon::TerminalOptions = loon::TerminalOptions { .. },
}

// Give the terminal back, as `close` does: leave the alternate screen or inline region and restore
// the cooked modes. The returned value remembers how to come back with `resume`.
fn suspend<Session>(session: Session&) -> Suspended {
    if !session.active { return Suspended { .. }; }
    let options = session.options;
    return Suspended { session.close(), options };
}

// Enter the session again as it was and invalidate what the terminal shows, so the next `draw` or
// `show` repaints everything. Returns false when the terminal cannot be re-entered.
fn resume<Session>(session: Session&, suspended: Suspended) -> bool {
    if !suspended.ok || session.active { return false; }
    return session.open(suspended.options);
}

// Run a program in this terminal and wait for it, like an editor shelling out. The session is suspended
// first and resumed afterwards, with the next frame repainted in full. A child that fails and leaves the
// terminal's modes changed is cleaned up before the session resumes. Interrupting this process ends the
// child. Returns the child's exit status, 128 plus the signal that killed it (POSIX), 127 if it did not
// start or an argument contains a NUL byte, and -1 if the session could not be suspended or resumed.
fn run_process<Session>(session: Session&, executable: const u8[:], args: const u8[:][:] = []) -> i32 {
    var path:   u8[>..] = [];
    var packed: u8[>..] = [];
    if !detail_pack(executable, args, path, packed) { return 127; }
    var recovery: u8[>..] = [];
    detail_recovery(recovery);
    // Hold one trap across the suspension, so an interruption that arrives while the session is closed
    // is still pending when it resumes.
    let trapped = session.detail_trap();
    defer { if trapped { session.detail_untrap(); } }
    let suspended = suspend(session);
    if !suspended.ok { return -1; }
    let status = session.detail_process(path, packed, recovery);
    if !resume(session, suspended) { return -1; }
    return status;
}

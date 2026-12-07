namespace loon_posix;

import std;
import os;
import .ansi;
import .interrupt;
import .interrupt_state;
import .session;
import src.core.frame;
import src.core.layout;

// Storage for the opaque termios values passed back to the same system libc.
// This covers the 64-bit Linux and Darwin structs without assuming their fields.
struct TerminalAttributes { words: u64[16] }
struct DescriptorSet { words: u64[16] }
struct Timeval { seconds: i64, microseconds: u32, high: u32 = 0 }
// Storage for sigset_t, 128 bytes on Linux and 4 on Darwin.
struct SignalSet { words: u64[16] = [0; 16] }

extern "loon_posix" {
    fn isatty(fd: i32) -> i32;
    fn tcgetattr(fd: i32, attributes: TerminalAttributes&) -> i32;
    fn tcsetattr(fd: i32, actions: i32, attributes: const TerminalAttributes&) -> i32;
    fn cfmakeraw(attributes: TerminalAttributes&);
    fn select(count: i32, read_set: DescriptorSet&, write_set: u64, error_set: u64, timeout: Timeval&) -> i32;
    fn read(fd: i32, buffer: u8&, count: u64) -> i64;
    fn write(fd: i32, buffer: const u8&, count: u64) -> i64;
    fn popen(command: const u8&, mode: const u8&) -> u64;
    fn pclose(stream: u64) -> i32;
    fn fgets(buffer: u8&, limit: i32, stream: u64) -> u64;
    fn fork() -> i32;
    fn execvp(program: const u8&, arguments: const u64&) -> i32;
    fn waitpid(id: i32, status: i32&, options: i32) -> i32;
    fn kill(id: i32, signal: i32) -> i32;
    fn _exit(status: i32);
    fn uname(name: u8&) -> i32;
    fn sigemptyset(set: SignalSet&) -> i32;
    fn sigaddset(set: SignalSet&, signal: i32) -> i32;
    fn sigismember(set: const SignalSet&, signal: i32) -> i32;
    fn sigprocmask(how: i32, set: const SignalSet&, previous: SignalSet&) -> i32;
    fn sigpending(set: SignalSet&) -> i32;
    fn sigwait(set: const SignalSet&, signal: i32&) -> i32;
    fn memchr(bytes: const u8&, byte: i32, count: u64) -> u64;
}

root struct Session {
    active:       bool                  = false,
    saved:        TerminalAttributes    = TerminalAttributes { [0; 16] },
    options:      loon::TerminalOptions = loon::TerminalOptions { .. },
    presentation: loon::Presentation    = loon::Presentation { .. },
    pending:      u8[>..]               = [],
    report_retry: i64                   = 0,
    trapped:      bool                  = false,
}

fn detail_write(_session: const Session&, bytes: const u8[:]) -> bool {
    var at = 0;
    while at < bytes.len {
        let count = write(1, bytes[at], (bytes.len - at) as u64);
        if count <= 0 { return false; }
        at += count;
    }
    return true;
}

fn detail_read(out: u8[>..]&, timeout_ms: i32) -> loon::Input {
    // Interruptions are blocked rather than delivered, so the wait is sliced to notice one promptly.
    let limit = clock_ns() + (max(0, timeout_ms) as i64) * 1000000;
    let known = (interrupt_pending() != 0);
    loop {
        let left = limit - clock_ns();
        let delay = if left <= 0 { 0 } else { min(25, (left + 999999) / 1000000) };
        var descriptors = DescriptorSet { [0; 16] };
        descriptors.words[0] = 1;
        var timeout = Timeval { delay / 1000, ((delay % 1000) * 1000) as u32, .. };
        let ready = select(1, descriptors, 0, 0, timeout);
        if ready < 0 { return loon::Input.Error; }
        if ready > 0 {
            var bytes: u8[256];
            let count = read(0, bytes[0], 256);
            if count < 0 { return loon::Input.Error; }
            if count == 0 { return loon::Input.Closed; }
            out.append(bytes[..count]);
            return loon::Input.Data;
        }
        if (!known && (interrupt_pending() != 0)) || limit - clock_ns() <= 0 { return loon::Input.Timeout; }
    }
}

// Interruptions without signal handlers (Goose has no function pointers to install one). While trapped,
// SIGINT, SIGTERM and SIGHUP are blocked for the calling thread, so the kernel holds them pending and
// the application learns of them by polling `sigpending`. The first one found is consumed with
// `sigwait` and the previous mask restored, so a second interruption before `interrupt_clear` takes
// the default action and an application that never polls can still be stopped.
// Threads started while trapped inherit the block; threads started earlier do not and would take the
// default action, so applications trap before they start threads.
struct InterruptSignals {
    original: SignalSet = SignalSet { .. },
    blocked:  SignalSet = SignalSet { .. },
    darwin:   bool      = false,
    known:    bool      = false,
    blocking: bool      = false,
}

var interrupt_signals = InterruptSignals { .. };

const SIGNAL_HANGUP = 1;
const SIGNAL_INTERRUPT = 2;
const SIGNAL_TERMINATE = 15;

// `how` for sigprocmask: Linux numbers them 0, 1, 2 and Darwin 1, 2, 3.
fn detail_how(offset: i32) -> i32 {
    if !interrupt_signals.known {
        var system: u8[1536] = [0; 1536];
        interrupt_signals.darwin = uname(system[0]) == 0 && system[..6] == "Darwin";
        interrupt_signals.known = true;
    }
    return offset + (if interrupt_signals.darwin { 1 } else { 0 });
}

fn detail_mask(how: i32, set: const SignalSet&) -> bool {
    var previous = SignalSet { .. };
    return sigprocmask(detail_how(how), set, previous) == 0;
}

// Let a second interruption take the default action once the first has been recorded.
fn detail_settle() {
    if !interrupt_signals.blocking { return; }
    var previous = SignalSet { .. };
    sigprocmask(detail_how(2), interrupt_signals.original, previous);
    interrupt_signals.blocking = false;
}

fn interrupt_trap() -> i32 {
    if loon_terminal::interrupt_state.depth == 0 {
        loon_terminal::detail_state_start();
        var blocked = SignalSet { .. };
        sigemptyset(blocked);
        sigaddset(blocked, SIGNAL_HANGUP);
        sigaddset(blocked, SIGNAL_INTERRUPT);
        sigaddset(blocked, SIGNAL_TERMINATE);
        interrupt_signals.blocked = blocked;
        var original = SignalSet { .. };
        if sigprocmask(detail_how(0), blocked, original) != 0 { return 0; }
        interrupt_signals.original = original;
        interrupt_signals.blocking = true;
    }
    loon_terminal::interrupt_state.depth++;
    return 1;
}

fn interrupt_release() {
    if loon_terminal::interrupt_state.depth <= 0 { return; }
    loon_terminal::interrupt_state.depth--;
    if loon_terminal::interrupt_state.depth == 0 { detail_settle(); }
}

// Find a pending interruption and record it.
fn detail_poll() {
    if loon_terminal::interrupt_state.pending != 0 || !interrupt_signals.blocking { return; }
    var pending = SignalSet { .. };
    if sigpending(pending) != 0 { return; }
    let numbers: i32[3] = [SIGNAL_INTERRUPT, SIGNAL_TERMINATE, SIGNAL_HANGUP];
    for number in numbers {
        if sigismember(pending, number) != 1 { continue; }
        var one = SignalSet { .. };
        sigemptyset(one);
        sigaddset(one, number);
        var received: i32 = 0;
        if sigwait(one, received) != 0 { return; }
        loon_terminal::detail_state_record(if number == SIGNAL_INTERRUPT { 1 } else if number == SIGNAL_TERMINATE { 2 } else { 3 });
        detail_settle();
        return;
    }
}

fn interrupt_pending() -> i32 {
    detail_poll();
    return loon_terminal::interrupt_state.pending;
}

fn interrupt_take() -> i32 {
    detail_poll();
    return loon_terminal::detail_state_take();
}

fn interrupt_clear() {
    loon_terminal::detail_state_clear();
    // Trap again, if still trapped, so the next interruption is held for the application too.
    if loon_terminal::interrupt_state.depth > 0 && !interrupt_signals.blocking {
        var previous = SignalSet { .. };
        if sigprocmask(detail_how(0), interrupt_signals.blocked, previous) == 0 { interrupt_signals.blocking = true; }
    }
}

fn interrupt_request(kind: i32) {
    if loon_terminal::detail_state_record(kind) { detail_settle(); }
}

// Used by sessions: whether this session should trap, and the matching release.
fn detail_enter(mode: loon::InterruptMode) -> bool { return mode != loon::InterruptMode.Off && interrupt_trap() == 1; }
fn detail_leave(trapped: bool) { if trapped { interrupt_release(); } }

fn detail_trap(_session: const Session&) -> bool { return interrupt_trap() == 1; }
fn detail_untrap(_session: const Session&) { interrupt_release(); }
fn detail_pending(_session: const Session&) -> i32 { return interrupt_pending(); }
fn detail_take(_session: const Session&) -> i32 { return interrupt_take(); }
fn detail_request(_session: const Session&, kind: i32) { interrupt_request(kind); }

fn interrupt_depth() -> i32 { return loon_terminal::interrupt_state.depth; }

fn open(session: Session&, options: loon::TerminalOptions = loon::TerminalOptions { .. }) -> bool {
    if session.active || isatty(0) != 1 || isatty(1) != 1 { return false; }
    var bytes: u8[>..] = [];
    if !loon::ansi_begin(options.viewport, options.size, bytes) { return false; }
    loon::ansi_input_modes(options.input, true, bytes);
    if tcgetattr(0, session.saved) != 0 { return false; }
    var raw = session.saved;
    cfmakeraw(raw);
    // Trap before the terminal changes, so an interruption can never find it raw and unguarded.
    session.trapped = detail_enter(options.interrupts);
    // TCSANOW is zero on Linux and Darwin.
    if tcsetattr(0, 0, raw) != 0 {
        detail_leave(session.trapped);
        session.trapped = false;
        return false;
    }
    flush_stdout();
    session.active = true;
    session.options = options;
    if options.viewport.mode == loon::ViewportMode.Inline {
        session.options.viewport.area.height = loon::viewport_area(options.viewport, options.size).height;
    }
    session.presentation = loon::Presentation { .. };
    session.pending.clear();
    session.report_retry = 0;
    if !detail_write(session, bytes) {
        close(session);
        return false;
    }
    return true;
}

fn close(session: Session&) -> bool {
    if !session.active { return true; }
    var bytes: u8[>..] = [];
    loon::ansi_end(session.options.viewport, session.options.size, bytes);
    loon::ansi_input_modes(session.options.input, false, bytes);
    let sent = detail_write(session, bytes);
    let restored = tcsetattr(0, 0, session.saved) == 0;
    if restored {
        session.active = false;
        session.presentation.known = false;
        session.pending.clear();
        detail_leave(session.trapped);
        session.trapped = false;
    }
    return sent && restored;
}

// What the kernel says about the terminal's modes, compared before and after a child program so a child
// that crashed with the terminal in raw mode can be put right.
fn detail_modes_differ(saved: const TerminalAttributes&) -> bool {
    var current = TerminalAttributes { [0; 16] };
    if tcgetattr(0, current) != 0 { return false; }
    return current != saved;
}

// Run a program with this process's terminal. `executable` and every argument in `packed` end in a NUL.
// The child is sent SIGTERM when this process is interrupted and SIGKILL if it ignores that for two
// seconds. When it fails and left the terminal's modes changed, `recovery` is written and the modes
// restored. Returns the exit status, 128 plus the signal for a killed child, or 127 if it did not start.
fn process(executable: const u8[:], packed: const u8[:], recovery: const u8[:]) -> i32 {
    if executable.len <= 1 { return 127; }
    var argv: u64[>..] = [];
    // memchr returns an actual C address without exposing Goose's references to code outside the
    // duration of this call.
    argv.push(memchr(executable[0], executable[0], 1));
    var start = 0;
    for byte, end in packed {
        if byte != 0 { continue; }
        argv.push(memchr(packed[start], packed[start], 1));
        start = end + 1;
    }
    argv.push(0);

    var saved = TerminalAttributes { [0; 16] };
    let terminal = recovery.len > 0 && isatty(1) == 1 && tcgetattr(0, saved) == 0;
    let trapped = (interrupt_trap() == 1);
    flush_stdout();
    let child = fork();
    if child == 0 {
        // The child starts with the signal mask this process had before it trapped.
        var inherited = SignalSet { .. };
        sigprocmask(detail_how(2), interrupt_signals.original, inherited);
        execvp(executable[0], argv[0]);
        _exit(127);
        return 127;
    }

    var code: i32 = 127;
    var sent_at = 0;
    while child > 0 {
        let now = clock_ns();
        if trapped && (interrupt_pending() != 0) {
            if sent_at == 0 { kill(child, 15); sent_at = now; }
            else if now - sent_at >= 2000000000 { kill(child, 9); }
        }
        var status: i32 = 0;
        let waited = waitpid(child, status, if trapped { 1 } else { 0 });
        if waited == child {
            let signal = status & 127;
            code = if signal == 0 { (status >> 8) & 255 } else { 128 + signal };
            break;
        }
        if waited < 0 { break; }
        sleep_ms(20);
    }
    if terminal && code != 0 && detail_modes_differ(saved) {
        var at = 0;
        while at < recovery.len {
            let count = write(1, recovery[at], (recovery.len - at) as u64);
            if count <= 0 { break; }
            at += count;
        }
        tcsetattr(0, 0, saved);
    }
    if trapped { interrupt_release(); }
    return code;
}

fn detail_process(_session: const Session&, executable: const u8[:], packed: const u8[:], recovery: const u8[:]) -> i32 {
    return process(executable, packed, recovery);
}

// Terminals answer escape queries (device attributes, keyboard protocol, version).
fn detail_queries(_session: const Session&) -> bool { return true; }

// Change which mouse, focus, paste and keyboard modes are on, for example once the terminal's keyboard
// protocol is known.
fn set_input(session: Session&, modes: loon::InputModes) -> bool {
    if !session.active { return false; }
    var bytes: u8[>..] = [];
    loon::ansi_input_modes(session.options.input, false, bytes);
    loon::ansi_input_modes(modes, true, bytes);
    if bytes.len > 0 && !detail_write(session, bytes) { return false; }
    session.options.input = modes;
    return true;
}

fn area(session: const Session&) -> loon::Rect {
    return loon_terminal::area(session);
}

fn set_size(session: Session&, size: loon::TerminalSize) -> bool {
    if !session.active || !loon::valid_terminal_size(size) { return false; }
    if session.options.size == size { return true; }
    session.options.size = size;
    session.presentation.known = false;
    return true;
}

fn probe_size(session: Session&, timeout_ms: i32 = 75) -> bool {
    if !session.active || timeout_ms <= 0 || session.pending.len != 0 || !detail_write(session, "\x1b[18t") { return false; }
    let limit = clock_ns() + min(timeout_ms, 1000) * 1000000;
    var received: u8[>..] = [];
    while received.len < 4096 {
        let left = limit - clock_ns();
        if left <= 0 { break; }
        let wait = ((left + 999999) / 1000000) as i32;
        if detail_read(received, wait) != loon::Input.Data { break; }
        let report = loon::size_report(received);
        if report.end > 0 {
            session.pending.append(received[..report.start]);
            session.pending.append(received[report.end..]);
            return set_size(session, report.size);
        }
    }
    session.pending.append(received);
    return false;
}

// stty reads the kernel's current tty size on Linux and macOS, including PTYs
// owned by multiplexers. The command and its arguments are fixed.
fn detail_system_size() -> loon::TerminalSize {
    let command = if file_exists("/bin/stty") { "/bin/stty size 2>/dev/null\0" }
                  else { "/usr/bin/stty size 2>/dev/null\0" };
    let mode = "r\0";
    let stream = popen(command[0], mode[0]);
    var size = loon::TerminalSize { 0, 0 };
    if stream == 0 { return size; }
    var bytes: u8[64] = [0; 64];
    let filled = fgets(bytes[0], 64, stream) != 0;
    if pclose(stream) != 0 || !filled { return size; }
    let end = find(bytes[..], "\n");
    let gap = find(bytes[..], " ");
    if gap < 1 || end <= gap + 1 { return size; }
    let height, height_ok = parse_int(bytes[..gap]);
    let width, width_ok = parse_int(bytes[gap + 1..end]);
    if height_ok && width_ok && width > 0 && width <= loon::MAX_FRAME_DIMENSION
        && height > 0 && height <= loon::MAX_FRAME_DIMENSION {
        size = loon::TerminalSize { width as! i32, height as! i32 };
    }
    return size;
}

fn refresh_size(session: Session&) -> bool {
    if !session.active { return false; }
    let previous = session.options.size;
    if set_size(session, detail_system_size()) { return session.options.size != previous; }
    let now = clock_ns();
    if session.pending.len != 0 || now < session.report_retry { return false; }
    if probe_size(session) { return session.options.size != previous; }
    session.report_retry = now + 5000000000;
    return false;
}

fn input(session: Session&, out: u8[>..]&, timeout_ms: i32 = 100) -> loon::Input {
    out.clear();
    if !session.active { return loon::Input.Closed; }
    if session.pending.len > 0 {
        out.append(session.pending);
        session.pending.clear();
        return loon::Input.Data;
    }
    return detail_read(out, timeout_ms);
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

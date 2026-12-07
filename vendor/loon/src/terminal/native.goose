namespace loon_native;

import .ansi;
import .interrupt;
import .process;

struct Session {
    active:       bool                  = false,
    trapped:      bool                  = false,
    options:      loon::TerminalOptions = loon::TerminalOptions { .. },
    presentation: loon::Presentation    = loon::Presentation { .. },
}

extern fn backend_color_default() -> i32 = "loon_backend_color_default";
extern fn backend_open(
    out_w:    i32&,
    out_h:    i32&,
    mouse:    i32,
    focus:    i32,
    ext_keys: i32,
    all_keys: i32,
) -> i32 = "loon_backend_open";
extern fn backend_close() -> i32 = "loon_backend_close";
extern fn backend_write(bytes: const u8[:]) -> i32 = "loon_backend_write";
extern fn backend_input(
    bytes:      u8[:],
    timeout_ms: i32,
    out_kind:   i32&,
    out_w:      i32&,
    out_h:      i32&,
) -> i64 = "loon_backend_input";
extern fn backend_resize(out_w: i32&, out_h: i32&) -> i32 = "loon_backend_resize";
extern fn backend_set_input(
    mouse:    i32,
    focus:    i32,
    ext_keys: i32,
    all_keys: i32,
) -> i32 = "loon_backend_set_input";
extern fn backend_process(executable: const u8[:], packed: const u8[:], recovery: const u8[:]) -> i32 = "loon_backend_process";
extern fn backend_queries() -> i32 = "loon_backend_queries";

fn detail_mouse_code(m: loon::MouseMode) -> i32 {
    return match m {
        Off => 0,
        Buttons => 1,
        Drag => 2,
        Motion => 3,
    };
}

fn options() -> loon::TerminalOptions {
    var options = loon::TerminalOptions { .. };
    let def_prof = if backend_color_default() == 3 {
        loon::ColorProfile.TrueColor
    } else {
        loon::ColorProfile.Ansi16
    };
    options.profile = loon::detect_color_profile(def_prof);
    return options;
}

fn open(session: Session&, options: loon::TerminalOptions = loon::TerminalOptions { .. }) -> bool {
    if session.active { return false; }
    var w: i32 = 0;
    var h: i32 = 0;
    let mouse_code = detail_mouse_code(options.input.mouse);
    let trapped = loon_terminal::detail_enter(options.interrupts);
    if backend_open(
        w,
        h,
        mouse_code,
        if options.input.focus { 1 } else { 0 },
        if options.input.extended_keys { 1 } else { 0 },
        if options.input.all_keys { 1 } else { 0 },
    ) == 0 {
        loon_terminal::detail_leave(trapped);
        return false;
    }
    let size = loon::TerminalSize { w, h };
    if !loon::valid_terminal_size(size) {
        let _ = backend_close();
        loon_terminal::detail_leave(trapped);
        return false;
    }
    var bytes: u8[>..] = [];
    if !loon::ansi_begin(options.viewport, size, bytes) {
        let _ = backend_close();
        loon_terminal::detail_leave(trapped);
        return false;
    }
    session.active = true;
    session.trapped = trapped;
    session.options = options;
    session.options.size = size;
    if options.viewport.mode == loon::ViewportMode.Inline {
        session.options.viewport.area.height = loon::viewport_area(options.viewport, size).height;
    }
    session.presentation = loon::Presentation { .. };
    if bytes.len > 0 && backend_write(bytes[..]) == 0 {
        let _ = close(session);
        return false;
    }
    return true;
}

fn detail_trap(_session: const Session&) -> bool { return loon_terminal::interrupt_trap(); }
fn detail_untrap(_session: const Session&) { loon_terminal::interrupt_release(); }
fn detail_pending(_session: const Session&) -> i32 { return loon_terminal::native_pending(); }
fn detail_take(_session: const Session&) -> i32 { return loon_terminal::native_take(); }
fn detail_request(_session: const Session&, kind: i32) { loon_terminal::native_request(kind); }

fn close(session: Session&) -> bool {
    if !session.active { return true; }
    session.presentation.known = false;
    var bytes: u8[>..] = [];
    loon::ansi_end(session.options.viewport, session.options.size, bytes);
    var sent = true;
    if bytes.len > 0 {
        sent = backend_write(bytes[..]) != 0;
    }
    let restored = backend_close() != 0;
    if restored {
        session.active = false;
        loon_terminal::detail_leave(session.trapped);
        session.trapped = false;
    }
    return sent && restored;
}

fn detail_write(session: const Session&, bytes: const u8[:]) -> bool {
    return session.active && backend_write(bytes) != 0;
}

fn refresh_size(session: Session&) -> bool {
    if !session.active { return false; }
    var w: i32 = 0;
    var h: i32 = 0;
    if backend_resize(w, h) == 0 { return false; }
    let next = loon::TerminalSize { w, h };
    if !loon::valid_terminal_size(next) || next == session.options.size { return false; }
    session.options.size = next;
    session.presentation.known = false;
    return true;
}

fn input(session: Session&, out: u8[>..]&, timeout_ms: i32) -> loon::Input {
    out.clear();
    if !session.active { return loon::Input.Closed; }
    var bytes: u8[8192] = [0; 8192];
    var kind:  i32      = 1;
    var w:     i32      = 0;
    var h:     i32      = 0;
    let count = backend_input(bytes[..], timeout_ms, kind, w, h);
    let inp = match kind {
        0 => loon::Input.Data,
        2 => loon::Input.Resized,
        3 => loon::Input.Closed,
        4 => loon::Input.Error,
        _ => loon::Input.Timeout,
    };
    if inp == loon::Input.Data && count > 0 && count <= bytes.len {
        out.append(bytes[..count]);
    }
    if inp == loon::Input.Resized {
        let next = loon::TerminalSize { w, h };
        if loon::valid_terminal_size(next) {
            session.options.size = next;
            session.presentation.known = false;
        }
    }
    return inp;
}

fn set_input(session: Session&, modes: loon::InputModes) -> bool {
    if !session.active { return false; }
    let ok = backend_set_input(
        detail_mouse_code(modes.mouse),
        if modes.focus { 1 } else { 0 },
        if modes.extended_keys { 1 } else { 0 },
        if modes.all_keys { 1 } else { 0 },
    ) != 0;
    if !ok { return false; }
    session.options.input = modes;
    return true;
}

fn detail_process(_session: const Session&, executable: const u8[:], packed: const u8[:], recovery: const u8[:]) -> i32 {
    return backend_process(executable, packed, recovery);
}

fn detail_queries(_session: const Session&) -> bool {
    return backend_queries() != 0;
}

fn run_attached(executable: const u8[:], args: const u8[:][:] = [], recover: bool = false) -> i32 {
    var path:   u8[>..] = [];
    var packed: u8[>..] = [];
    if !loon_terminal::detail_pack(executable, args, path, packed) { return 127; }
    var recovery: u8[>..] = [];
    if recover { loon_terminal::detail_recovery(recovery); }
    return backend_process(path, packed, recovery);
}

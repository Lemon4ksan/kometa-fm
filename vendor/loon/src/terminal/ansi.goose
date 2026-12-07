namespace loon;

import std;
import os;
import src.core.frame;
import src.core.layout;
import src.core.style;

struct TerminalSize { width: i32, height: i32 }
enum ViewportMode { Fullscreen, Fixed, Inline }
enum ColorProfile { Monochrome, Ansi16, Ansi256, TrueColor }
enum Input { Data, Timeout, Resized, Closed, Error }
enum MouseMode { Off, Buttons, Drag, Motion }

// How a session treats interruptions. Ctrl+C is the same interruption on every system: in raw mode it
// arrives as a key, and a session turns it into `Interruption.Interrupt` instead of delivering the key.
// POSIX adds SIGINT, SIGTERM and SIGHUP (kill, closing the window, a service manager), held pending
// by blocking them, which is also why they are polled for. Windows delivers no event for Ctrl+Break,
// console close, logoff or shutdown to a program that cannot register a callback, so those still end
// the process at once with the console modes left as they were. Off leaves every default action, and
// Ctrl+C an ordinary key. Quit makes `run_loop` and `run_effects` stop cleanly. Report also delivers
// `Event.Interrupt` to the application, which decides. Quit and Report trap from `open` until `close`,
// so a session restores the terminal before the process ends. A second interruption before the first
// is cleared takes the default action (POSIX signals) or reaches the application as a key (Ctrl+C).
enum InterruptMode { Off, Quit, Report }

struct InputModes {
    mouse:         MouseMode = MouseMode.Off,
    focus:         bool      = false,
    paste:         bool      = false,
    extended_keys: bool      = false,
    // Kitty flags 1|2|8|16: every key, including plain text, arrives as CSI u with press, repeat,
    // and release events and the produced text. Implies extended_keys.
    all_keys: bool = false,
}

struct Viewport {
    mode: ViewportMode = ViewportMode.Fullscreen,
    area: Rect         = Rect { .. },
}

struct TerminalOptions {
    viewport: Viewport     = Viewport { .. },
    size:     TerminalSize = TerminalSize { 80, 24 },
    profile:  ColorProfile = ColorProfile.TrueColor,
    input:    InputModes   = InputModes { .. },
    // Quit by default: see `InterruptMode`.
    interrupts: InterruptMode = InterruptMode.Quit,
}

struct Presentation {
    area:    Rect         = Rect { .. },
    known:   bool         = false,
    profile: ColorProfile = ColorProfile.TrueColor,
    mode:    ViewportMode = ViewportMode.Fullscreen,
}

fn fixed_viewport(area: Rect) -> Viewport { Viewport { ViewportMode.Fixed, area } }
fn inline_viewport(height: i32) -> Viewport { Viewport { ViewportMode.Inline, Rect { height: height, .. } } }

fn valid_terminal_size(size: TerminalSize) -> bool {
    size.width > 0 && size.height > 0 && size.width <= MAX_FRAME_DIMENSION && size.height <= MAX_FRAME_DIMENSION
        && (size.width as i64) * size.height <= MAX_FRAME_CELLS
}

fn viewport_area(viewport: Viewport, size: TerminalSize) -> Rect {
    if !valid_terminal_size(size) { return Rect { .. }; }
    let display = Rect { 0, 0, size.width, size.height };
    if viewport.mode == ViewportMode.Fixed {
        let area = intersect(display, viewport.area);
        if area.width == 0 || area.height == 0 { return Rect { .. }; }
        return area;
    }
    if viewport.mode == ViewportMode.Inline {
        return Rect { 0, 0, size.width, clamp(viewport.area.height, 1, size.height) };
    }
    return display;
}

fn detail_number(out: u8[>..]&, value: i64) {
    format_uint(out, value as u64, 10, 0, '0');
}

fn detail_motion(out: u8[>..]&, count: i32, command: u8) {
    if count > 0 {
        out.append("\x1b[");
        detail_number(out, count);
        out.push(command);
    }
}

fn detail_position(out: u8[>..]&, mode: ViewportMode, x: i32, y: i32) {
    if mode == ViewportMode.Inline {
        out.append("\x1b8");
        detail_motion(out, y, 'B');
        detail_motion(out, x, 'C');
    } else {
        out.append("\x1b[");
        detail_number(out, (y as i64) + 1);
        out.push(';');
        detail_number(out, (x as i64) + 1);
        out.push('H');
    }
}

fn detail_reserve_inline(out: u8[>..]&, height: i32) {
    out.push('\r');
    for row in height - 1 { out.append("\r\n"); }
    detail_motion(out, height - 1, 'A');
    out.append("\x1b7");
}

fn ansi_begin(view: Viewport, size: TerminalSize, out: u8[>..]&) -> bool {
    out.clear();
    let area = viewport_area(view, size);
    if area.width == 0 || area.height == 0 { return false; }
    if view.mode == ViewportMode.Fullscreen { out.append("\x1b[?1049h"); }
    out.append("\x1b[0m\x1b[?25l");
    if view.mode == ViewportMode.Inline { detail_reserve_inline(out, area.height); }
    return true;
}

fn ansi_end(view: Viewport, size: TerminalSize, out: u8[>..]&) {
    out.clear();
    if view.mode == ViewportMode.Fullscreen { out.append("\x1b[?1049l"); }
    if view.mode == ViewportMode.Inline {
        detail_position(out, view.mode, 0, viewport_area(view, size).height - 1);
        out.append("\r\n");
    }
    out.append("\x1b[0m\x1b[?25h");
}

fn detail_input_mode(out: u8[>..]&, number: i32, enable: bool) {
    out.append("\x1b[?");
    detail_number(out, number);
    out.push(if enable { 'h' } else { 'l' });
}

fn ansi_input_modes(modes: InputModes, enable: bool, out: u8[>..]&) {
    if modes.mouse != MouseMode.Off {
        detail_input_mode(out, 1006, enable);
        detail_input_mode(out, match modes.mouse { Drag => 1002, Motion => 1003, _ => 1000 }, enable);
    }
    if modes.focus { detail_input_mode(out, 1004, enable); }
    if modes.paste { detail_input_mode(out, 2004, enable); }
    if modes.extended_keys || modes.all_keys {
        out.append(if !enable { "\x1b[<u" } else if modes.all_keys { "\x1b[>27u" } else { "\x1b[>3u" });
    }
}

const ANSI16: u32[16] = [0x000000, 0x800000, 0x008000, 0x808000, 0x000080, 0x800080, 0x008080, 0xc0c0c0,
                        0x808080, 0xff0000, 0x00ff00, 0xffff00, 0x0000ff, 0xff00ff, 0x00ffff, 0xffffff];

fn detail_ansi_rgb(index: i32) -> u32 {
    if index < 16 { return ANSI16[index]; }
    if index >= 232 {
        let level = (8 + 10 * (index - 232)) as u32;
        return (level << 16) | (level << 8) | level;
    }
    let steps: u32[6] = [0, 95, 135, 175, 215, 255];
    let i = index - 16;
    return (steps[i / 36] << 16) | (steps[(i / 6) % 6] << 8) | steps[i % 6];
}

fn detail_color_distance(a: u32, b: u32) -> i32 {
    let r = ((a >> 16) & 255) as i32 - ((b >> 16) & 255) as i32;
    let g = ((a >> 8) & 255) as i32 - ((b >> 8) & 255) as i32;
    let blue = (a & 255) as i32 - (b & 255) as i32;
    return r * r + g * g + blue * blue;
}

fn detail_nearest_color(color: u32, count: i32) -> i32 {
    var result: i32 = 0;
    var best = detail_color_distance(color, detail_ansi_rgb(0));
    for i in 1..count {
        let difference = detail_color_distance(color, detail_ansi_rgb(i));
        if difference < best { best = difference; result = i; }
    }
    return result;
}

fn detail_sgr_param(out: u8[>..]&, param: i64) {
    out.push(';');
    detail_number(out, param);
}

fn detail_ansi_index(out: u8[>..]&, index: i32, param: i32) {
    if index < 16 && param != 58 {
        let base = if param == 48 { 40 } else { 30 };
        detail_sgr_param(out, base + index + (if index >= 8 { 52 } else { 0 }));
    } else {
        detail_sgr_param(out, param);
        detail_sgr_param(out, 5);
        detail_sgr_param(out, index);
    }
}

fn detail_ansi_color(out: u8[>..]&, color: Color, param: i32, profile: ColorProfile) {
    if profile == ColorProfile.Monochrome || (param == 58 && profile == ColorProfile.Ansi16) { return; }
    match color {
        Default => {},
        Indexed index => {
            let at = if profile == ColorProfile.Ansi16 && index.index >= 16 {
                detail_nearest_color(detail_ansi_rgb(index.index), 16)
            } else { index.index as i32 };
            detail_ansi_index(out, at, param);
        },
        Rgb color => {
            if profile == ColorProfile.TrueColor {
                detail_sgr_param(out, param);
                detail_sgr_param(out, 2);
                detail_sgr_param(out, color.red);
                detail_sgr_param(out, color.green);
                detail_sgr_param(out, color.blue);
            } else {
                let rgb = ((color.red as u32) << 16) | ((color.green as u32) << 8) | color.blue;
                let count: i32 = if profile == ColorProfile.Ansi16 { 16 } else { 256 };
                detail_ansi_index(out, detail_nearest_color(rgb, count), param);
            }
        },
    }
}

fn detail_ansi_style(out: u8[>..]&, style: Style, profile: ColorProfile) {
    out.append("\x1b[0");
    if style.bold { detail_sgr_param(out, 1); }
    if style.dim { detail_sgr_param(out, 2); }
    if style.italic { detail_sgr_param(out, 3); }
    if style.underline { detail_sgr_param(out, 4); }
    if style.slow_blink { detail_sgr_param(out, 5); }
    if style.rapid_blink { detail_sgr_param(out, 6); }
    if style.reverse { detail_sgr_param(out, 7); }
    if style.hidden { detail_sgr_param(out, 8); }
    if style.crossed_out { detail_sgr_param(out, 9); }
    detail_ansi_color(out, style.fg, 38, profile);
    detail_ansi_color(out, style.bg, 48, profile);
    detail_ansi_color(out, style.underline_color, 58, profile);
    out.push('m');
}

fn color_profile_for(term: const u8[:], colorterm: const u8[:], no_color: bool = false) -> ColorProfile {
    if no_color || term == "dumb" { return ColorProfile.Monochrome; }
    if colorterm == "truecolor" || colorterm == "24bit" || find(term, "-direct") >= 0 { return ColorProfile.TrueColor; }
    if find(term, "256color") >= 0 { return ColorProfile.Ansi256; }
    return ColorProfile.Ansi16;
}

fn detect_color_profile(fallback: ColorProfile = ColorProfile.Ansi16) -> ColorProfile {
    var term:      u8[>..] = [];
    var colorterm: u8[>..] = [];
    var no_color:  u8[>..] = [];
    env("TERM", term);
    env("COLORTERM", colorterm);
    env("NO_COLOR", no_color);
    if term.len == 0 && colorterm.len == 0 && no_color.len == 0 { return fallback; }
    return color_profile_for(term, colorterm, no_color.len != 0);
}

// Appends plain text with controls escaped to terminal-safe replacement glyphs.
fn detail_safe_ansi_text(out: u8[>..]&, value: const u8[:]) {
    var at = 0;
    while at < value.len {
        let rune = detail_decode(value, at);
        if rune.value == 10 { out.push('\n'); }
        else if !rune.valid || rune.value < 32 || (rune.value >= 127 && rune.value <= 159) { out.append("�"); }
        else { out.append(value[at..rune.end]); }
        at = rune.end;
    }
}

fn ansi_text(out: u8[>..]&, value: const u8[:], style: Style, profile: ColorProfile = ColorProfile.TrueColor) {
    detail_ansi_style(out, style, profile);
    detail_safe_ansi_text(out, value);
    out.append("\x1b[0m");
}

fn ansi_hyperlink(out: u8[>..]&, url: const u8[:], label: const u8[:], style: Style = Style { .. },
                  profile: ColorProfile = ColorProfile.TrueColor) -> bool {
    if url.len == 0 { return false; }
    // OSC arguments may not contain control characters or malformed UTF-8.
    var at = 0;
    while at < url.len {
        let rune = detail_decode(url, at);
        if !rune.valid || rune.value <= 32 || (rune.value >= 127 && rune.value <= 159) { return false; }
        at = rune.end;
    }
    out.append("\x1b]8;;");
    out.append(url);
    out.append("\x1b\\");
    ansi_text(out, label, style, profile);
    out.append("\x1b]8;;\x1b\\");
    return true;
}

fn detail_render_row(frame: const Frame&, row: i32, profile: ColorProfile, out: u8[>..]&) {
    var style = Style { .. };
    for col in frame.area.width {
        let cell = frame.cells[detail_index(frame.area, col, row)];
        if cell.width == 0 { continue; }
        if style != cell.style {
            style = cell.style;
            detail_ansi_style(out, style, profile);
        }
        out.append(glyph_at(frame, col, row));
    }
    out.append("\x1b[0m");
}

fn ansi_snapshot(frame: const Frame&, out: u8[>..]&, profile: ColorProfile = ColorProfile.TrueColor) {
    out.clear();
    out.append("\x1b[0m");
    for row in frame.area.height {
        detail_render_row(frame, row, profile, out);
        out.push('\n');
    }
}

// A frame is staged independently of the write. Commit the memory display
// only once the caller has successfully sent the entire output buffer.
fn encode_frame(before: const Frame&, after: const Frame&, area: Rect, mode: ViewportMode,
                out: u8[>..]&, force: bool = false, profile: ColorProfile = ColorProfile.TrueColor) -> bool {
    out.clear();
    if area.x < 0 || area.y < 0 || area.width != after.area.width || area.height != after.area.height
        || detail_right(area) > MAX_FRAME_DIMENSION || detail_bottom(area) > MAX_FRAME_DIMENSION { return false; }
    let full = force || before.area != after.area;
    if full && mode == ViewportMode.Fullscreen { out.append("\x1b[0m\x1b[2J"); }
    var active = Style { .. };
    var has_style = false;
    var painted = false;
    for row in area.height {
        var next = -1;
        for col in area.width {
            let index = detail_index(after.area, col, row);
            let cell = after.cells[index];
            if cell.width == 0 || (!full && detail_same_cell(before, after, index)) { continue; }
            if !painted {
                out.append("\x1b[?25l");
                painted = true;
            }
            if col != next {
                detail_position(out, mode, area.x + col, area.y + row);
                if mode == ViewportMode.Inline { has_style = false; }
            }
            if !has_style || cell.style != active {
                detail_ansi_style(out, cell.style, profile);
                active = cell.style;
                has_style = true;
            }
            out.append(glyph_at(after, col, row));
            next = col + cell.width;
        }
    }
    if painted { out.append("\x1b[0m"); }
    if after.cursor.visible && (painted || full || before.cursor != after.cursor) {
        detail_position(out, mode, area.x + after.cursor.x, area.y + after.cursor.y);
        if mode == ViewportMode.Inline { out.append("\x1b[0m"); }
        out.append("\x1b[?25h");
    } else if !painted && !after.cursor.visible && (force || before.cursor.visible) {
        out.append("\x1b[?25l");
    }
    return true;
}

fn stage_frame(presentation: const Presentation&, display: const Frame&, frame: const Frame&,
               options: TerminalOptions, out: u8[>..]&) -> bool {
    let area = viewport_area(options.viewport, options.size);
    return encode_frame(display, frame, area, options.viewport.mode, out,
                        !presentation.known || presentation.area != area || presentation.profile != options.profile || presentation.mode != options.viewport.mode, options.profile);
}

fn commit_frame(presentation: Presentation&, display: Frame&, frame: const Frame&, options: TerminalOptions) {
    detail_copy_frame(display, frame);
    presentation.area = viewport_area(options.viewport, options.size);
    presentation.known = true;
    presentation.profile = options.profile;
    presentation.mode = options.viewport.mode;
}

fn ansi_insert_before(options: TerminalOptions, log: const Frame&, display: const Frame&, out: u8[>..]&) -> bool {
    out.clear();
    let area = viewport_area(options.viewport, options.size);
    if options.viewport.mode != ViewportMode.Inline || log.area.width != area.width || log.area.height <= 0 { return false; }
    var repaint: u8[>..] = [];
    if !encode_frame(display, display, area, ViewportMode.Inline, repaint, true, options.profile) { return false; }
    out.append("\x1b8\x1b[0m\x1b[?25l");
    for row in log.area.height {
        out.append("\r\x1b[2K");
        detail_render_row(log, row, options.profile, out);
        out.append("\r\n");
    }
    detail_reserve_inline(out, area.height);
    out.append(repaint);
    return true;
}

fn ansi_scroll_region(options: TerminalOptions, start: i32, end: i32, rows: i32, out: u8[>..]&) -> bool {
    out.clear();
    if options.viewport.mode != ViewportMode.Fullscreen || !valid_terminal_size(options.size)
        || start < 0 || end <= start || end > options.size.height { return false; }
    if rows == 0 { return true; }
    out.append("\x1b7\x1b[0m");
    if end - start == 1 {
        detail_position(out, ViewportMode.Fullscreen, 0, start);
        out.append("\x1b[2K");
    } else {
        out.append("\x1b[");
        detail_number(out, (start as i64) + 1);
        out.push(';');
        detail_number(out, end);
        out.push('r');
        let count = min(if rows > 0 { rows as i64 } else { -(rows as i64) }, end - start) as i32;
        detail_motion(out, count, if rows > 0 { 'S' } else { 'T' });
        out.append("\x1b[r");
    }
    out.append("\x1b8");
    return true;
}

struct SizeReport {
    size:  TerminalSize = TerminalSize { 0, 0 },
    start: i64          = 0,
    end:   i64          = 0,
}

const PASTE_BEGIN = "\x1b[200~";
const PASTE_END = "\x1b[201~";

fn detail_read_number(data: const u8[:], at: i64&) -> i32 {
    let start = at;
    var value: i32 = 0;
    while at < data.len && data[at] >= '0' && data[at] <= '9' {
        if value > MAX_FRAME_DIMENSION { return 0; }
        value = value * 10 + (data[at] - '0');
        at += 1;
    }
    if at == start { return 0; }
    return value;
}

// XTerm's text-area-size response is CSI 8 ; rows ; columns t.
fn size_report(data: const u8[:]) -> SizeReport {
    var pasting = false;
    for start in data.len {
        if data[start] != 27 { continue; }
        if start + PASTE_BEGIN.len <= data.len {
            let marker = data[start..start + PASTE_BEGIN.len];
            if marker == PASTE_BEGIN { pasting = true; continue; }
            if marker == PASTE_END { pasting = false; continue; }
        }
        if pasting { continue; }
        if start + 4 >= data.len || data[start..start + 4] != "\x1b[8;" { continue; }
        var at = start + 4;
        let height = detail_read_number(data, at);
        if height <= 0 || at >= data.len || data[at] != ';' { continue; }
        at += 1;
        let width = detail_read_number(data, at);
        if width <= 0 || at >= data.len || data[at] != 't' { continue; }
        let size = TerminalSize { width, height };
        if valid_terminal_size(size) { return SizeReport { size, start, at + 1 }; }
    }
    return SizeReport { .. };
}

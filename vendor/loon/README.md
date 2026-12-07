<!-- Generated from private documentation source. Do not edit directly. Source SHA256: 19d876979606447d5896d99f4d32d7990efd52600cc12e6830e6ba16bf47aad3 -->

# Loon

Loon is a terminal UI library written in Goose. Build terminal layouts, draw styled text, widgets, and graphics into a cell grid, then inspect or compare frames. Present frames in a terminal or inspect them in memory. The package uses the Goose standard library and calls operating system APIs through Goose declarations.

The documentation site has a quickstart, guides for each area of the library with runnable Goose examples, a complete API reference generated from source, contributor commands, and diagrams for rendering, events, and terminal sessions. [Loon documentation](https://nicodes.github.io/loon/)

## Run the examples

Install [Goose v2026.4](https://github.com/aardappel/goose/releases/tag/v2026.4), then run an example from the [Loon v0.0.1](https://github.com/nicodes/loon/releases/tag/v0.0.1) checkout.

```sh
git clone --branch v0.0.1 https://github.com/nicodes/loon.git
cd loon
goose run examples/operations_dashboard.goose
```

For live sessions, install CMake and a C toolchain accessible to Goose. The first live use builds Loon's Goose backend with the stock compiler. Frame rendering and headless apps need only Goose. After [installing the locked toolchain](#run-checks), use the same example commands on Linux, macOS, and Windows.

| Example source | Live command | Controls |
| --- | --- | --- |
| [Operations dashboard](examples/operations_dashboard.goose) | `mise run example:dashboard` | Left and Right switch views. Up, Down, or the mouse wheel select a service. Space pauses or resumes the metrics. `q` quits. |
| [Incident search](examples/incident_search.goose) | `mise run example:search` | Type or paste a title, ID, or owner. Tab switches status, Ctrl+U clears the query, and Enter opens the selected incident. Escape goes back or quits. |
| [Widget tour](examples/widget_tour.goose) | `mise run example:widgets` | Tab switches among the tree, release calendar, and probe map. Use the arrow keys to browse each panel. The footer shows the available controls. `q` quits. |
| [Pixel surface](examples/pixels.goose) | `mise run example:pixels` | Arrow keys or WASD move the image while held. Tab cycles full-block, half-block, quadrant, sextant, octant, and braille pixels. The status line shows held keys and whether the terminal reports key releases. `q` quits. |
| [File picker](examples/picker/main.goose) | `mise run example:picker` | Use Up and Down to browse files. Enter chooses a name, `r` reloads, and `q` quits. |

The dashboard, incident search, widget tour, and pixel surface also run with `goose run` to print previews. Pass `-- --ansi` for colors. The widget tour previews the tree by default. Run `goose run examples/widget_tour.goose -- calendar` or `goose run examples/widget_tour.goose -- map` to preview either of its other panels. The pixel surface previews sextants by default. Run `goose run examples/pixels.goose -- full`, `half`, `quadrant`, `sextant`, `octant`, or `braille` to preview another mode.

The examples share a theme, use sample data, and adapt to terminal size. The dashboard updates on a timer, incident search redraws as you filter, and the widget tour responds to changes in the tree, month, and map layers. The live examples use `loon_terminal::run_loop`.

## Use Loon in an application

Declare the tagged package in your Goose entry file. Use a relative directory such as `../loon` to develop against a local checkout.

```goose
import loon from "nicodes/loon@v0.0.1";
import os;

fn main() {
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 16, 3));
    let body = loon::panel(frame, frame.area, " Loon ");
    loon::text(frame, body, body.x, body.y, "Hello, Goose!", loon::Style { bold: true, .. });

    var output: u8[>..] = [];
    loon::snapshot(frame, output);
    write_stdout(output);
}
```

`begin` starts a blank frame and returns `false` for negative dimensions, dimensions above 4096 cells, or more than 1,048,576 total cells. A rejected size preserves the frame. Rectangles use zero-based column and row coordinates. `split` divides an area into fixed and weighted tracks. `border`, `panel`, `fill`, and `text` clip to the frame. Write through the drawing functions to keep wide cells intact.

## Draw a screen

| Task | API |
| --- | --- |
| Arrange regions | `split` for fixed and weighted tracks. `arrange` for minimum, maximum, fixed, percentage, ratio, and fill constraints with margins, spacing, overlap, and justification. |
| Style and write text | `Style`, `StylePatch`, `parse_color`, `palette_color`, `text`, `paragraph`, `Span`, `Line`, and `masked_text`. Paragraphs support alignment, wrapping, and scroll offsets. |
| Draw panels and overlays | `draw_block`, `panel`, `draw_border`, `shadow`, `fill`, `clear`, and `style_area`. Blocks support padding, border sides, top and bottom titles, and merged line borders. Custom border glyphs occupy one cell. |
| Organize content | `list`, `table`, `tabs`, `calendar`, and `scrollbar`. Keep selection and scroll state in application code. |
| Show data | `gauge`, `line_gauge`, `sparkline`, `bar_chart`, and `chart`. Gauges accept gradient stops. Charts support line, scatter, bar, and area datasets with axes, ticks, and configurable legend limits. |
| Draw shapes and maps | `Canvas` supports dots, blocks, bars, half blocks, and braille. Add points, lines, rectangles, circles, coastline maps, and labels. Use `canvas_layer` to render and clear a layer before drawing the next one. |
| Draw pixels | `Surface` holds an RGBA pixel per position. Use `surface_fit` or `surface_size_for` to size it for a cell area, draw with `surface_draw`, `surface_line`, `surface_fill_rect`, and `draw_image`, then call `render_surface` with `FullBlock` (1x1 pixel per cell, exact color), `HalfBlock` (1x2), `Quadrant` (2x2), `Sextant` (2x3), `Octant` (2x4 with the Unicode 16 block octants, two colors per cell like Quadrant and Sextant, so the terminal font must include them), or `Braille` (2x4, one color per cell). Transparent pixels keep the frame's background, and colors degrade through `ColorProfile` like any other style. `image_parse` builds a palette-indexed `Image` from rows of text where `.` is transparent. |
| Track held keys | `KeyTracker` turns key events into held keys and per-frame pressed and released edges. It uses real release events when `InputModes.extended_keys` is enabled and the terminal reports them. Arrows and similar keys then report releases, but plain text keys do not on kitty terminals. Enable `InputModes.all_keys` (kitty flags 1, 2, 8, and 16) to get press, repeat, and release for letters, digits, and space too; plain text then arrives as CSI u sequences with the produced character in `Key.scalar`. On Windows, `all_keys` is equivalent to `extended_keys` because key-up records are always available. Without releases, the tracker infers releases from repeat timing: each press or auto-repeat latches the key, a tap holds it for `HeldTimeouts.initial_ns`, and repeats extend it by `repeat_ns` until silence. `key_events` counts the press and repeat events of a frame for applications that step once per event. `tracker_real_releases` reports whether real releases have been seen. |

`text` draws one row. It clips whole grapheme clusters, treats East Asian ambiguous characters as one cell, and replaces controls and malformed UTF-8. `text_width` uses the same width rules. Unicode segmentation data is pinned to 17.0.0. Emoji widths can vary across terminal emulators.

The included coastlines use [Natural Earth public domain data](https://www.naturalearthdata.com/about/terms-of-use/).

## Open a terminal session

Import `loon` and call `loon_terminal::run()` with a session block. Loon selects the terminal backend and restores the terminal modes when the block returns. Run the [counter example](docs/code/counter.goose) with the same Goose commands across supported desktop platforms. For custom options, start with `loon_terminal::options()`, adjust its fields, and pass it to `run`.

Use `loon_terminal::draw` to render a frame at the current viewport size and `loon_terminal::input` to read bytes with a timeout. Call `loon_terminal::refresh_size` to check for a geometry change when running a custom loop.

The default viewport uses the alternate screen. Choose `loon::fixed_viewport(rect)` to draw into an existing rectangle or `loon::inline_viewport(height)` to reserve rows in the normal screen. Pass the viewport and a `ColorProfile` through `TerminalOptions`. Sessions require a terminal on standard input and output.

Loon uses the console or tty size where available, then checks for terminal size reports. `TerminalOptions.size` supplies the fallback and defaults to 80 by 24 cells. To supply fallback dimensions for an example, run `mise run example:dashboard 100 30`.

Use `loon_terminal::insert_before(session, display, height)` with a drawing block to print styled rows above an inline UI and repaint its last frame. `loon_terminal::scroll_region` scrolls a half-open range of rows in a fullscreen session, with positive counts scrolling up. Use `try_draw` when your draw callback can fail before presentation.

### Interruptions, child programs and terminal capabilities

A session turns interruptions into one thing on every system. Ctrl+C is an ordinary key in raw mode, and while interruptions are on the session consumes it and reports `Interruption.Interrupt` instead. On POSIX, SIGINT, SIGTERM and SIGHUP (kill, closing the window, a service manager) are reported too: a session blocks them from `open` until `close`, holds them pending and polls for them, so Loon installs no signal handler. `TerminalOptions.interrupts` chooses the behavior. `InterruptMode.Quit` (the default) makes `run_loop` and `run_effects` stop cleanly. `Report` delivers `Event.Interrupt { kind }` once and the application decides. `Off` keeps every default action and leaves Ctrl+C a key, which leaves the terminal raw if the process is killed. `loon_terminal::interrupted()` and `interruption()` read the first interruption, and `interrupt_request` records one from application code. To set up your own resources around the session (an audio mixer, worker threads), call `loon_terminal::interrupt_trap()` on the main thread before starting any thread and `interrupt_release()` after everything is closed; threads inherit the signal block from the thread that starts them, and the interruption API belongs to the thread that first used Loon. Traps nest. A second interruption before the first is cleared takes the default action (a second signal ends the process; a second Ctrl+C reaches the application as a key). Windows has no signal to block and Goose cannot register the callback its console control events need, so Ctrl+Break, console close, logoff and shutdown are not delivered there: they end the process at once, and the console modes the session changed are not restored by Loon (Ctrl+C, the common case, is handled).

`loon_terminal::run_process(session, program, args)` runs a child program in the same terminal, like an editor shelling out. It gives the terminal back first, runs the program with an interruption forwarded to it, cleans up if a failing child left raw mode, mouse reporting or the alternate screen on, resumes the session and repaints the next frame in full. It returns the exit status, 128 plus the signal on POSIX, or 127 if the program did not start. `suspend` and `resume` do the two halves by hand, and `run_attached` runs a program from a terminal without a session. The arguments never pass through a shell. The Goose standard library has no way to start a program, and a terminal child needs the session's mode handling, so Loon owns it.

`loon_terminal::probe_capabilities(session, decoder)` asks the terminal for the kitty keyboard flags, its name and version, and its device attributes, and falls back to the environment (`detect_capabilities`) when nothing answers within the timeout. The last query is answered by every terminal, so a live terminal ends the wait immediately. The result says whether the terminal reports key releases (`KeyboardProtocol`), its lowercase `name` such as `kitty`, `wezterm` or `ghostty`, the `version`, and whether a multiplexer is in the way. Typed input during the probe reaches `decoder` in order. On a Windows console the answer is `Console` without asking. `loon_terminal::set_input` changes the enabled input modes during a session, and `tracker_configure` gives a `KeyTracker` the probe result so held state is exact from the first key.

## Handle events and edit text

Create an `EventDecoder` and pass it with a byte array to `loon_terminal::read_event`. Keep the decoder across calls so it can assemble split UTF-8 and terminal sequences across timeouts. Escape waits briefly for a possible sequence. A key event contains a key code, modifiers, and an action when the terminal supplies it. Paste events write their text into the byte array. Enable mouse, focus, bracketed paste, or extended key reporting through `TerminalOptions.input` as supported by the terminal. Pair `detect_color_profile()` with `TerminalOptions.profile` to select colors using the environment.

`loon_terminal::run_loop` draws a model, dispatches events to an update callback, and redraws when requested. Use `post` to queue a message and `set_timer` to schedule one-shot or repeating ticks. `Editor` and `editor_handle` support single-line and multiline editing, masking, and whole-grapheme deletion. Compose interactive screens with `fuzzy_filter`, `tree`, `file_picker`, `scroll_view`, `paginator`, `key_help`, `spinner`, and `clock_display`.

Use `run_effects<Result>` when an update starts work that will finish later. Supply a nonblocking poll function that returns `EffectCompletion<Result>`, and handle its result through `AppEvent<Result>`. The file picker example uses a Goose worker to list the current directory while the terminal stays responsive. Build apps that use Goose workers with `goose build`.

## Inspect frames

- `snapshot` appends a newline after each row and returns plain text in the supplied output buffer. It preserves trailing spaces and omits the continuation cells of wide glyphs.
- `cell_at` gives the style and width at a coordinate. `glyph_at` gives the associated UTF-8 text. A width of zero marks the continuation of a wide glyph.
- `diff` returns row-major changed coordinates in a caller-owned buffer. A size change sets `Damage.full`. Cursor changes are reported separately.
- `present` computes the diff and updates a second `Frame` that acts as an in-memory display. `draw` runs a drawing function, presents the frame, and returns its damage.
- `resize` preserves visible content within the new size. `blit` copies a rectangle between frames or between overlapping regions of the same frame. `scroll_up` moves old rows to a `Scrollback` value that tests can inspect or capture as text.
- `join_frames` composes styled frames horizontally or vertically. `ansi_snapshot` renders frame styles into a string. `ansi_text` and `ansi_hyperlink` append styled text and OSC 8 links to a standalone output buffer.
- Run a terminal app with `loon_test::Session` to inject bytes, simulate window sizes, and assert frames, cursor positions, and scrollback without opening a terminal.

## Run checks

Install [mise](https://mise.jdx.dev/getting-started.html) v2026.9.12 or newer to use the same locked Goose toolchain and checks as CI. The test task uses Bash. On Windows, run the checks from Git Bash.

```sh
mise trust
mise install --locked
mise run check
```

Run an individual suite with `mise exec -- goose run --debug tests/events.goose`.

## License

Loon is available under the [MIT License](LICENSE).

### Third-party notices

<details>
<summary>Unicode License V3 for character property data and grapheme test data</summary>

```text
UNICODE LICENSE V3

COPYRIGHT AND PERMISSION NOTICE

Copyright © 1991-2026 Unicode, Inc.

NOTICE TO USER: Carefully read the following legal agreement. BY
DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.

Permission is hereby granted, free of charge, to any person obtaining a
copy of data files and any associated documentation (the "Data Files") or
software and any associated documentation (the "Software") to deal in the
Data Files or Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, and/or sell
copies of the Data Files or Software, and to permit persons to whom the
Data Files or Software are furnished to do so, provided that either (a)
this copyright and permission notice appear with all copies of the Data
Files or Software, or (b) this copyright and permission notice appear in
associated Documentation.

THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
THIRD PARTY RIGHTS.

IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
FILES OR SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall
not be used in advertising or otherwise to promote the sale, use or other
dealings in these Data Files or Software without prior written
authorization of the copyright holder.
```

</details>

<details>
<summary>Ratatui MIT License for Material Design and Tailwind palette data</summary>

```text
The MIT License (MIT)

Copyright (c) 2016-2022 Florian Dehau
Copyright (c) 2023-2025 The Ratatui Developers

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

</details>

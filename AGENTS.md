# Agent rules and repository architecture (Part 1 of 2)

This file (`AGENTS.md`) and [`.agents/AGENTS.md`](file:///.agents/AGENTS.md)
form the two-part rulebook for `kometa-fm`. Both are loaded into `<user_rules>`;
keep each under 13.5 KB (13,500 bytes) so neither is truncated.

- **Part 1 (`AGENTS.md`)**: Repository map, acyclic import DAG, Goose-First
  Design Gate, Goose-Native pattern catalog, and verified compiler idioms.
- **Part 2 ([`.agents/AGENTS.md`](file:///.agents/AGENTS.md))**: CI,
  `goose-lit`, streaming and media invariants, code clarity rules, geometry,
  and communication rules.

## Repository architecture and module map

`kometa-fm` is a zero-allocation audio player daemon, terminal studio deck,
freestanding codec/DSP suite, and pure-Goose Sans-IO media package built on
`goose-wing`.

- [`kometa.goose`](file:///kometa.goose) (`namespace kometa`): Root package
  facade exporting `media.*`, `codec.*`, `dsp.*`, and `player.*`.
- `media/` (`namespace kometa`): Pure-Goose Sans-IO parsers with zero sockets,
  zero filesystem calls, and zero C shims (`cp1251`, `icy`, `frame_sync`,
  `m3u8`, `id3v2`, `ogg`, [`media/mp4.goose`](file:///media/mp4.goose),
  [`media/webm.goose`](file:///media/webm.goose), `asf`, and `tags` over
  `goose-etch`).
- `codec/` (`namespace kometa_codec`): Freestanding pure-Goose audio decoders
  with zero `libm` and zero heap allocations (37 format variants across WAV/PCM,
  ADPCM, AIFF/AIFC, DSD64/128, FLAC, Ogg FLAC, ALAC, MP3, AAC-LC 5.1 & HE-AAC
  SBR/PS, Ogg Vorbis I, Ogg Opus CELT/SILK, AC-3/E-AC-3, WavPack, APE,
  Musepack, and WMA v1/v2/Pro/Lossless), `mime.goose`, and unified
  [`codec/decoder.goose`](file:///codec/decoder.goose); `wasm32`-clean.
- `dsp/` (`namespace kometa_dsp`): Freestanding audio analysis and processing
  compiling to native targets and `wasm32` (`math`, `biquad`, `lufs`, `fft`,
  `scope`, `mixer`, [`dsp/nodes.goose`](file:///dsp/nodes.goose), `eq` + APO,
  `timestretch`, `visualizer`, `generator`).
- `player/` (`namespace kometa`): Sans-IO
  [`player/stream_pipeline.goose`](file:///player/stream_pipeline.goose)
  (`AudioStreamPipeline`, `HlsPlaylistCursor`), `PlaylistQueue`, and
  `DeckSource`; excluded from `kometa_codec.build` and `kometa_dsp.build`.
- `ipc/` (`namespace kometa_ipc`, `ipc/kometa_ipc.build`): Shared flat POD
  snapshots, route constants, `VIS1` codecs, process helpers
  (`ipc/shim/proc_bridge.c`), and `kometa_source_v1` plugin protocol codecs.
- `daemon/` (`namespace kometa_daemon`, `daemon/kometa_daemon.build`): Headless
  `kometa-d` player daemon (dual-deck crossfade `engine`, `MmapFile` + HTTP/ICY/HLS
  `ingest`, 15-second rolling DVR PCM ring + WAV `dvr` recorder, localhost
  HTTP/1.1 + WS `hub`, OS audio via `goose-audio`, `smtc_sync` via `goose-smtc`,
  tags via `goose-etch`, `sources` plugin host, `storage`, `runner`).
- `tui/` (`namespace kometa_tui`, `tui/kometa_tui.build`): Loon studio deck
  (`kometa-tui`) with EQ APO + FFT view, MilkDrop/EEL + optional
  `libprojectM-4` (`tui/shim/projectm_bridge.c`) + sandboxed `.wasm`
  (`gosling`) visualizers, Queue/Playlists, Focus view, Sources, and cover art
  bridge (`tui/shim/cover_bridge.c`).
- `ctl/` (`namespace kometa_ctl`, `ctl/kometa_ctl.build`): One-shot loopback
  HTTP controller (`kometa-ctl`).
- `plugins/` (`plugins/sources/soloist`): External source plugins
  (`kometa-soloist` `kometa_source_v1` Spotify Connect bridge +
  `plugins/sources/soloist/shim/soloist_proc.c`).
- `relay/` (`namespace kometa_relay`, `relay/kometa_relay.build`): Pure-Goose
  zero-global streaming relay vertical slice with `relay_run_sim(seed)`
  (`relay/sim.goose`), excluded from `kometa.build`, `kometa_codec.build`, and
  `kometa_dsp.build`; zero `goose-wing` dep. See
  [`docs/architecture.md`](docs/architecture.md).
- `cli/` ([`cli/main.goose`](file:///cli/main.goose)): Standalone `kometa-fm`
  CLI (`version`, `help`, `probe`, `verify-flac`).
- `benches/` & [`BENCHMARKS.md`](file:///BENCHMARKS.md), `tests/`, `tools/`
  (`licensing.py`, `gcc_noavx.cmd`, `diff_oracle.py`, `bench_codecs.py`,
  `verify_wasm32.py`, `fuzz_kometa.py`).

Note: `server/` and `web/` are future roadmap items in
[`ROADMAP.md`](file:///ROADMAP.md) and do not exist as directories yet.

### Acyclic import rules (strict)

- `media/` may import only `std`, `etch` (in `tags.goose`), and sibling modules
  inside `media/`. Never import `daemon/`, `wing_server`, or `wing_client`.
- `dsp/` and `codec/` may import only freestanding `std` and `binary` (zero
  `math`/libm, zero `os`, zero heap) so both stay `wasm32` freestanding-clean.
- `player/` sits above `media/`, `codec/`, and `dsp/` (imported by
  `kometa.goose`), and must remain in `exclude` of `kometa_codec.build` and
  `kometa_dsp.build`.
- `ipc/` (`kometa_ipc`) imports only `std`, `os`, `binary`, `json`, and
  `ipc/shim/proc_bridge.c`; never import `kometa`, `audio`, or `wing`.
- `daemon/`, `tui/`, `ctl/`, and `plugins/` sit above `kometa`, `kometa_ipc`,
  and `wing` (plus `audio` via `goose-audio` and `smtc` via `goose-smtc` in
  `daemon/`, `loon` and `gosling` in `tui/`), and remain excluded from `kometa*.build`.
- `tests/*_test.goose` imports `std` and target packages from `".."`.
- `relay/` (`kometa_relay`) imports `std`, `etch`, and `kometa from ".."`, and
  is excluded from `kometa*.build`.
- Root-file package rule: Goose requires every package dependency (including
  transitive pins like `etch` and `crypto`, and packages used only via
  sub-namespaces like `wing_*`, `kometa_codec`, `kometa_dsp`) to be declared in
  the root file of each package, test, or binary entrypoint. Never drop a root
  import solely because `alias::` is absent.

## Verified traps and latent bugs (do not fix silently out of scope)

- Do not rename existing public APIs (`DeckSlot`, `DeckSource`,
  `AudioStreamPipeline`, `DeckFeeder`) or refactor `daemon/ingest.goose`'s 26
  globals without user approval.
- `daemon/ingest.goose:1076-1079` (`feeder_handle_tcp_redirect`): HTTP to
  HTTPS/HLS redirect calls `feeder_open_uri`, resetting `allow_initial =
  is_local` (lines 878-879) and `redirects = 0` on subsequent HTTP hops.
  `ingest_split_url:99-108` breaks IPv6 literals on the last `:`, and
  `ingest_is_local_host:227-250` omits `::ffff:` IPv4-mapped IPv6 addresses.
- `ipc/shim/proc_bridge.c:146-155` (`k_append_utf8_quoted`): escapes `L'"'`
  without doubling preceding backslashes (unlike
  `plugins/sources/soloist/shim/soloist_proc.c:179-201`).
- `tests/codec_ac3_wavpack_test.goose:4,6` and
  `tests/codec_alac_test.goose:4,6`: `--debug` build overwrites `%t.exe`.
- Dependency pin drift: `kometa-fm` pins `goose-wing@v0.3.0` and
  `goose-crypto@v0.9.8` (vs `@v0.4.0` and `@v0.9.9` in `anser`/`goose-mcp`).
- External `goose-audio` (`github.com/Lemon4ksan/goose-audio@v0.1.0`) lives
  outside this repo; do not re-introduce local `audio/` paths in docs.
- Explicit workflow guards: do not delete old test files until consolidated
  suites (`docs/test_consolidation_plan.md`) are green; do not silence `SKIP`s;
  do not edit unrelated files or silently fix out-of-scope latent bugs.

## Goose-First Design Gate (mandatory before hot-path or data-structure work)

Never port C/Rust/Go idioms (heap pointers, hash maps, dynamic scratch vectors,
branchy multi-pass parsers) blindly into Goose. Before editing hot streaming or
DSP code, run `goose check --stats --bce-lines --stacks` and answer these
questions:

1. **BCE by construction (`checkfree fn`)**: Can the data layout make bounds
   provable statically (power-of-two ring indices, entry `guard` checks,
   `for i in n` instead of `u64` loops)?
2. **Zero extra data stacks**: Every local `T[>..]` reserves a 2 GB virtual
   data stack and lowers `hardware_threads()`. Keep per-chunk and per-frame
   scratch buffers stack-fixed (`T[..N]`) or hoisted into caller-owned
   `root struct` state.
3. **Compile-time LUTs over giant `match`**: Replace MP3 bitrate tables,
   sampling-rate tables, `Windows-1251` codepoint maps, and ADTS header masks
   with static `const` lookup tables.
4. **C-backend friendliness**: Avoid `u64` loop indices, `while i < s.len`, and
   accidental copies of fixed structs (`for &x in xs`, `.=` binding).
5. **Avoid `root struct` ABI explosion**: Never pass a large `root struct&`
   into hot non-inline helpers; pass narrow slices or a small plain `struct`
   view (1 pointer).

### Anti-pattern -> Goose-Native pattern catalog

| C/Rust/Go default | Goose-Native replacement |
| :--- | :--- |
| Passing `root struct&` to hot non-inline fn | Pass narrow slices, plain `struct` view (1 ptr), or `inline fn` wrapper |
| Dynamic `Vec<u8>` scratch per audio chunk | Stack `u8[..4096]` or `wing_core::PageRingBuffer` |
| Giant `match` for MPEG bitrate or CP1251 | Static `const` LUT arrays indexed by masked bits |
| `while i < s.len` or `u64` loop index | `for &x, i in s` / `i64` index + entry `guard` + `checkfree fn` |
| Runtime closure / function pointer | Compile-time `<T, F>` trailing block or flat state machine |

## Goose language rules and compiler idioms (CI `v2026.5`; local/laptop `v2026.6`)

- **Memory model**: No heap allocator, GC, ref-counting, destructors, or
  lifetime annotations. Fixed types (`T[k]`, `T[..k]`, plain structs) copy on
  `=` and `for x in xs`; bind in place with `.=` and iterate by reference with
  `for &x in xs`. Use `dst.copy_from(src)` (`copy_into` is deprecated).
- **Root owners (`root struct`)**: Multi-array owners (ring indices, station
  tables) must be `root struct` (local or global only, passed as `T&`).
- **Arithmetic**: No implicit cross-width promotion. Unsigned wraps; signed
  overflow aborts in `--debug`. `%` is Euclidean. Narrow explicitly with `as`
  or `as!`. Prefer built-in `min(a, b)` and `max(a, b)`.
- **No integer suffixes or `usize`/`isize`**: `.len` and indexing use
  `i64`/`u64`. Cast hex literals `>= 0x8000000000000000` via `(lit as! i64)`.
- **Slice caret (`^k`)**: `^k` (`len - k`) works only in slice bounds
  (`s[..^1]`); single-element end indexing uses `s[s.len - 1]`.
- **Transactional rollback (`defer`)**: Save cursor and output length before
  parsing; reset in `defer if !committed { ... }` on every early `return`.
- **UFCS receiver-first methods**: Functions whose primary operand is a domain
  struct or enum take it as the first parameter and use short unprefixed names
  overloaded by receiver type (`r.read_u32(src, n)`, `err.ok()`, `d.step(in)`,
  `cur.next(src)`, `m.reset()`, `dec.decode_chunk(in, out)`). Goose resolves
  UFCS via ADL in the receiver's namespace. Keep module prefixes only on
  constants, factory constructors (`icy_init`, `m3u8_open`, `biquad_design`,
  `lufs_init`, `wav_init`), and free functions taking raw slices or scalars
  (`flac_crc8`, `ogg_crc32`, `cp1251_decode_to_utf8`, `dsp_sqrt`, `codec_detect_format`).
- **Zero `import ... as ...`**: Use file-local namespace aliases
  (`namespace core = wing_core;`).
- **`print` spacing in LIT tests**: `print(a, b)` concatenates without spaces;
  pass explicit `" "` separators.

## Build & test acceleration (`clutch`)

- `clutch.toml` configures sharded C compilation and `[profile.dev]` opt
  rules (`"*"` `-O2`, `"kometa*"` `-O0` + debug), keeping Windows linker flags
  out of `clutch.toml` for portability.
- `tools/gcc_noavx.cmd` and `Justfile` auto-use `clutch` when available on
  `PATH` or at `C:\dev\tools\bin\clutch.exe`; set `CLUTCH_DISABLE=1` to fall
  back directly to `clang`/`gcc -mno-avx`.

See [`.agents/AGENTS.md`](file:///.agents/AGENTS.md) for Part 2.

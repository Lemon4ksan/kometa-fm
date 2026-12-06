# Agent rules and repository architecture (Part 1 of 2)

This file (`AGENTS.md`) and [`.agents/AGENTS.md`](file:///.agents/AGENTS.md)
form the two-part rulebook for `kometa-fm`. Both are loaded into `<user_rules>`;
keep each under 13.5 KB so neither is truncated.

- **Part 1 (`AGENTS.md`)**: Repository map, acyclic import DAG, Goose-First
  Design Gate, Goose-Native pattern catalog, and verified compiler idioms.
- **Part 2 ([`.agents/AGENTS.md`](file:///.agents/AGENTS.md))**: CI,
  `goose-lit`, streaming and media invariants, code clarity rules, geometry,
  and communication rules.

## Repository architecture and module map

`kometa` is a zero-allocation live radio time-machine server, `wasm32` audio
DSP suite, and pure-Goose Sans-IO media package built on `goose-wing`. It
exposes a single top-level namespace (`namespace kometa;`) so it composes
cleanly alongside `goose-wing`, `goose-icu`, and `anser`:

- [`kometa.goose`](file:///kometa.goose) (`namespace kometa`): Root package
  facade exporting `media.*`, `codec.*`, `dsp.*`, and
  `player.stream_pipeline`.
- `media/` (`namespace kometa`): Pure-Goose Sans-IO parsers with zero sockets,
  zero filesystem calls, and zero C shims (ICY demuxer, MP3/AAC ADTS `0xFFF`
  frame sync scanner, HLS `.m3u8` parser, ID3v2 writer, Ogg parser, ISO
  BMFF MP4/fMP4 audio demuxer in [`media/mp4.goose`](file:///media/mp4.goose)
  for AAC/Opus(`dOps`)/FLAC(`dfLa`)/MP3 with `mp4_seek_time_us` and
  `mp4_probe_moov_location`, WebM/Matroska EBML audio demuxer in
  [`media/webm.goose`](file:///media/webm.goose) for Opus/Vorbis/FLAC with
  `Cues`/block seeking, and `Windows-1251` decoder).
- `player/` (`namespace kometa`,
  [`player/stream_pipeline.goose`](file:///player/stream_pipeline.goose)):
  Sans-IO `AudioStreamPipeline` (optional `IcyDemuxer` + CP1251 repair,
  progressive MP3/ADTS/Ogg/FLAC/WAV/MP4/fMP4/WebM auto-detect, O(1) prefix
  compaction, `seek_to_ms`) and `HlsPlaylistCursor`; excluded from
  `kometa_codec.build` and `kometa_dsp.build`.
- `server/` (`namespace kometa_server`): Dual-session upstream ingest over
  `goose-wing`, dynamic stream resolvers, 1-writer / N-reader 60-minute
  `PageRingBuffer` DVR, HTTP/1.1 streaming fan-out behind `goose-edge`
  (ACME/H2/H3/QUIC), WebSocket `TopicTree` retained pub/sub, clip cutter, and
  Podcast RSS generator.
- `dsp/` (`namespace kometa_dsp`): Shared audio analysis and processing modules
  compiling to both native targets and `wasm32` (freestanding math, biquad EQ
  & frequency response, EBU R128 LUFS, radix-2 `FftPlan` `[64..2048]` and
  `FftWidePlan` `[32..32768]`, scope/envelope, stereo mixer/resampler, and
  Web Audio nodes in [`dsp/nodes.goose`](file:///dsp/nodes.goose):
  `CompressorStereo`, `DelayLine`/`StereoDelayLine`, `StereoPanner`,
  `WaveShaper`, `IirFilter`, `AudioParamStepper`, and
  `biquad_frequency_response_batch`).
- `codec/` (`namespace kometa_codec`): Freestanding pure-Goose audio decoders
  with zero `libm` and zero heap allocations (MSB `BitReader`, WAV PCM/IEEE
  float, RFC 9639 FLAC up to 6ch + `SEEKTABLE`, MP3 with Xing/CBR seek, RFC
  3533 Ogg packet reassembler with `ogg_seek_granule`/`rebase`, Ogg FLAC, Ogg
  Vorbis I up to 6ch, RFC 6716/7845 Opus up to 6ch, AAC-LC 5.1 & HE-AAC SBR
  in `codec/{aac_tables,aac}.goose`, container/codec MIME prober
  `MimeProbeInfo` in [`codec/mime.goose`](file:///codec/mime.goose), and
  unified `AudioDecoder` facade in
  [`codec/decoder.goose`](file:///codec/decoder.goose) with `rebase_input`,
  raw packet/header entrypoints, `seek_to_frame`/`seek_to_ms`, and ITU stereo
  downmix).
- `audio/` (`namespace kometa_audio`,
  [`audio/kometa_audio.goose`](file:///audio/kometa_audio.goose)): Thin C11 OS
  audio playback sink boundary (`AudioBackend.Null` SPSC ring +
  `AudioBackend.OsNative` dynamic OS loader via `audio/shim/audio_bridge.c`
  for WASAPI/WinMM/AudioQueue/Pulse/ALSA with `played_frames`/`flush`/`drain_pending`
  and zero link-time SDK deps) plus multi-source `MixerBus` with Hermite
  resampling in [`audio/mixer_bus.goose`](file:///audio/mixer_bus.goose);
  excluded from `kometa.build`, `kometa_codec.build`, and `kometa_dsp.build` so
  freestanding packages stay C-free.
- `benches/` & [`BENCHMARKS.md`](file:///BENCHMARKS.md): Reproducible
  single-threaded codec throughput benchmark suite (`benches/codec_bench.goose`
  + `tools/bench_codecs.py`).
- `cli/` ([`cli/main.goose`](file:///cli/main.goose)): Standalone binary
  entrypoint.
- `tests/`: Native `goose-lit` verification suites.
- `tools/`: License checker (`licensing.py`) and Windows GCC alignment wrapper
  (`gcc_noavx.cmd`).

### Acyclic import rules (strict)

- `media/` may import only `std` and sibling modules inside `media/`. Never
  import `server/`, `wing_server`, or `wing_client` from `media/`.
- `dsp/` and `codec/` may import only freestanding `std` and `binary` (zero
  `math`/libm, zero `os`, zero heap) so both stay `wasm32` freestanding-clean.
- `player/` sits above `media/`, `codec/`, and `dsp/` (imported only by
  `kometa.goose`), and must remain in `exclude` of `kometa_codec.build` and
  `kometa_dsp.build`.
- `audio/` (`kometa_audio`, isolated via `audio/kometa_audio.build`) imports
  only `std`, `slice_pool`, sibling `audio/ring_buffer.goose`, and
  `audio/mixer_bus.goose` plus `audio/shim/audio_bridge.c`, and must remain in
  `exclude` of `kometa*.build` (`kometa`, `kometa_codec`, `kometa_dsp`).
- `server/` imports `kometa`, `kometa_dsp`, `kometa_codec`, `wing`, and
  `crypto` (`SorinS/goose-crypto`).
- `tests/*_test.goose` imports `std` and `kometa` / `kometa_dsp` /
  `kometa_codec` from `".."` (and `audio.kometa_audio` for sink tests).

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

## Goose language rules and compiler idioms (`v2026.5`)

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
  (`flac_crc8`, `ogg_crc32`, `cp1251_decode`, `dsp_sqrt`, `codec_detect_format`).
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

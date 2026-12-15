# kometa-fm

[![Goose Language](https://img.shields.io/badge/lang-goose-blue.svg?style=flat-square)](https://github.com/aardappel/goose)
[![License](https://img.shields.io/badge/license-Apache%202.0-lightgrey.svg?style=flat-square)](LICENSE)
[![Platform: Linux x64](https://img.shields.io/badge/platform-Linux%20x64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/kometa-fm)
[![Platform: macOS arm64](https://img.shields.io/badge/platform-macOS%20arm64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/kometa-fm)
[![Platform: Windows x64](https://img.shields.io/badge/platform-Windows%20x64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/kometa-fm)

Zero-allocation audio player daemon, terminal studio deck, freestanding codec
and DSP suite, and reusable Sans-IO media primitives written in the [Goose
programming language](https://github.com/aardappel/goose) on top of
[`goose-wing`](https://github.com/Lemon4ksan/goose-wing).

## Repository layout

`kometa-fm` separates pure-Goose Sans-IO media parsing, freestanding codecs, and
freestanding DSP (`wasm32`-clean) from OS audio shims, daemon IPC, and UI:

- [`kometa.goose`](kometa.goose) (`namespace kometa`): Root package facade
  exporting `media.*`, `codec.*`, `dsp.*`, and `player.*`.
- `media/` (`namespace kometa`): Pure-Goose Sans-IO parsers with zero sockets,
  zero filesystem calls, and zero C shims (`cp1251`, `icy`, `frame_sync`
  MP3/ADTS, `m3u8`, `id3v2`, `ogg`, `mp4`/fMP4, `webm`/Matroska, `asf`, and
  `tags` over `goose-etch`).
- `codec/` (`namespace kometa_codec`): Freestanding pure-Goose audio decoders
  with zero heap allocations and zero `libm` covering 38 format variants across
  WAV/PCM, MS/IMA ADPCM, AIFF/AIFC, DSD64/128 (DSF/DSDIFF), FLAC, Ogg FLAC,
  ALAC, MP3, AAC-LC 5.1 & HE-AAC SBR/PS, Ogg Vorbis I, Ogg Opus (CELT/SILK),
  AC-3/E-AC-3, WavPack, APE, Musepack (SV7/SV8), and WMA (v1/v2/Pro/Lossless),
  plus MIME probing and the unified `AudioDecoder` facade; compiles freestanding
  to `wasm32`.
- `dsp/` (`namespace kometa_dsp`): Freestanding audio analysis and processing
  (`math`, `biquad`, `lufs`, `fft`, `scope`, `mixer`, `nodes`, `eq` + Equalizer
  APO config, `timestretch` WSOLA, `visualizer`, `generator`) targeting both
  native CPUs and `wasm32`.
- `player/` (`namespace kometa`): Sans-IO `AudioStreamPipeline`, `PlaylistQueue`
  (`.m3u`/`.m3u8`), and `DeckSource` random-access file prober/seeker.
- `audio/` (`namespace kometa_audio`): Thin C11 OS playback and capture boundary
  (`AudioBackend.Null` SPSC ring, `AudioBackend.OsNative` dynamic OS loader via
  `audio/shim/audio_bridge.c`, endpoint & process loopback `AudioCapture` via
  `audio/shim/capture_bridge.c`, and multi-source `MixerBus` with Hermite
  resampling).
- `ipc/` (`namespace kometa_ipc`): Shared flat POD structs, `VIS1` telemetry
  codecs, loopback HTTP/WS constants, process helpers (`ipc/shim/proc_bridge.c`),
  and `kometa_source_v1` external plugin protocol/manifest codecs.
- `daemon/` (`namespace kometa_daemon`): Headless `kometa-d` player daemon with
  dual-deck crossfade engine, HTTP/ICY/HLS ingest, 15-second rolling DVR PCM
  ring and WAV recorder, localhost HTTP/1.1 + WebSocket control hub, OS media
  transport sync (`goose-smtc`), metadata tag reading (`goose-etch`), and
  external source plugin hosting.
- `tui/` (`namespace kometa_tui`): Loon studio deck (`kometa-tui`) featuring
  Equalizer APO + FFT analysis, MilkDrop/EEL + optional `libprojectM-4` +
  sandboxed `.wasm` (`gosling`) visualizers, Queue/Playlists, Focus view,
  Sources manager, and album cover art bridge (`tui/shim/cover_bridge.c`).
- `ctl/` (`namespace kometa_ctl`): One-shot CLI controller (`kometa-ctl`) talking
  to `kometa-d` over loopback HTTP.
- `plugins/` (`plugins/sources/soloist`): External source plugins
  (`kometa-soloist` implementing `kometa_source_v1` for Spotify Connect).
- `cli/` ([`cli/main.goose`](cli/main.goose)): Standalone `kometa-fm` CLI
  (`version`, `help`, `probe <file>`, `verify-flac <file>`).
- `benches/`, `tests/`, and `tools/`: Single-threaded codec/DSP benchmarks
  ([`BENCHMARKS.md`](BENCHMARKS.md)), `goose-lit` regression suites, `ffmpeg`
  differential oracle, `wasm32` verifier, and fuzz harnesses.

## Quick start

Prerequisites: Goose `v2026.5+`, `goose-lit`, GCC or Clang (on Windows via
`tools/gcc_noavx.cmd`), Python 3.10+, and optional
[`just`](https://github.com/casey/just).

```bash
just check
just test
just build-cli
just build-daemon
just build-tui
just build-ctl
just build-plugins
just test-plugins
```

Run the standalone inspection CLI:

```bash
./bin/kometa-fm version
./bin/kometa-fm probe path/to/track.flac
./bin/kometa-fm verify-flac path/to/track.flac
```

Verify formatting, SPDX headers, `wasm32`, and oracle checks before committing:

```bash
just fmt-check
just license-check
just lint
just wasm-check
just oracle
```

## Documentation

- [Architecture](ARCHITECTURE.md): Package layering, freestanding `wasm32`
  boundaries, daemon/TUI/IPC design, and `goose-wing` streaming constraints.
- [Roadmap](ROADMAP.md): Implemented foundations and planned future work
  (multi-listener `server/` relay, `web/` UI, `goose-edge` deployment).
- [Benchmarks](BENCHMARKS.md): Single-threaded decode and DSP throughput vs
  `ffmpeg`.
- [Contributing](CONTRIBUTING.md) and [Security policy](SECURITY.md): Coding
  invariants, verification commands, and vulnerability reporting.

## License

`kometa-fm` uses the Apache License, Version 2.0. See [LICENSE](LICENSE) for
details.

Copyright (c) 2026 Lemon4ksan (Komolov Arsenii).

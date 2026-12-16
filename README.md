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
- `ipc/` (`namespace kometa_ipc`): Shared flat POD structs, `VIS1` telemetry
  codecs, loopback HTTP/WS constants, process helpers (`ipc/shim/proc_bridge.c`),
  and `kometa_source_v1` external plugin protocol/manifest codecs.
- `daemon/` (`namespace kometa_daemon`): Headless `kometa-d` player daemon with
  dual-deck crossfade engine, HTTP/ICY/HLS ingest, 15-second rolling DVR PCM
  ring and WAV recorder, localhost HTTP/1.1 + WebSocket control hub, OS audio
  output/capture (`goose-audio`), OS media transport sync (`goose-smtc`),
  metadata tag reading (`goose-etch`), and external source plugin hosting.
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

## Benchmarks

Single-threaded decode throughput (`goose build -O2` via GCC 16.2.0 `-mno-avx`, zero heap allocations, zero `libm`, zero C shims, zero hand-written SIMD) compared against single-threaded `ffmpeg 9.0.2` (`-threads 1 -f null -`) on Intel Core i5-12400F / Windows 11 x86_64; differential oracle passes `107/107` cases in release and `--debug`:

| Format | kometa (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `flac` | 1,482.7x RT | 130.78 MS/s | 628.3x RT | 236.0% | 0 |
| `mp3_128k` | 1,381.8x RT | 121.88 MS/s | 491.3x RT | 281.2% | 0 |
| `aac_adts_128k` | 2,157.1x RT | 190.26 MS/s | 776.0x RT | 278.0% | 0 |
| `he_aac_sbr` | 1,951.1x RT | 93.65 MS/s | 1,562.2x RT | 124.9% | 0 |
| `ogg_vorbis` | 1,407.7x RT | 124.15 MS/s | 636.9x RT | 221.0% | 0 |
| `ogg_opus_celt` | 458.9x RT | 44.06 MS/s | 307.3x RT | 149.3% | 0 |
| `ogg_opus_silk` | 1,727.3x RT | 82.91 MS/s | 640.4x RT | 269.7% | 0 |
| `ogg_opus_51` | 165.4x RT | 47.64 MS/s | 162.4x RT | 101.9% | 0 |
| `mp4_alac` | 504.7x RT | 44.51 MS/s | 304.4x RT | 165.8% | 0 |
| `ac3` | 1,624.0x RT | 155.91 MS/s | 741.8x RT | 218.9% | 0 |
| `eac3` | 2,102.5x RT | 201.84 MS/s | 715.4x RT | 293.9% | 0 |
| `wavpack` | 577.0x RT | 50.89 MS/s | 350.1x RT | 164.8% | 0 |
| `ape` | 795.3x RT | 70.15 MS/s | 802.3x RT | 99.1% | 0 |
| `mpc_sv8` | 3,800.3x RT | 182.41 MS/s | 3,796.2x RT | 100.1% | 0 |
| `wma_v2` | 2,705.5x RT | 238.63 MS/s | 805.8x RT | 335.8% | 0 |
| `wma_pro` | 3,145.0x RT | 277.39 MS/s | 1,404.2x RT | 224.0% | 0 |
| `wma_lossless` | 1,296.6x RT | 114.36 MS/s | 693.2x RT | 187.0% | 0 |
| `dsd_dsf` | 1,443.5x RT | 127.32 MS/s | 372.2x RT | 387.8% | 0 |
| `pipeline_mp4_aac` | 2,093.7x RT | 184.67 MS/s | 787.6x RT | 265.8% | 0 |

Freestanding DSP throughput at 48 kHz (`0` heap allocs): `fft_wide_2048` 645.7x RT, `biquad_stereo` 2,586.5x RT, `compressor_stereo` 978.5x RT, `iir_filter` 1,945.8x RT.

See [`BENCHMARKS.md`](BENCHMARKS.md) for all 38 format variants, DSP kernels, optimization notes, and reproduction commands.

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

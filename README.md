<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/kometa_fm-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset=".github/assets/kometa_fm-light.svg">
    <img alt="kometa-fm" src=".github/assets/kometa_fm-light.svg" width="60">
  </picture>
</p>
<h1 align="center">kometa-fm</h1>
<p align="center">
  Zero-allocation audio player daemon, Loon terminal deck TUI,<br>
  and freestanding (<code>wasm32</code>-clean) codec and DSP suite written in <a href="https://github.com/aardappel/goose">Goose</a>.
</p>
<p align="center">
  <a href="https://github.com/Lemon4ksan/kometa-fm/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Lemon4ksan/kometa-fm/ci.yml?branch=main&style=flat-square" alt="CI"></a>
  <a href="https://github.com/Lemon4ksan/kometa-fm/releases"><img src="https://img.shields.io/github/v/release/Lemon4ksan/kometa-fm?style=flat-square" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-lightgrey.svg?style=flat-square" alt="License"></a>
  <a href="https://github.com/aardappel/goose"><img src="https://img.shields.io/badge/goose-v2026.5+-1f2328.svg?style=flat-square" alt="Goose"></a>
</p>

## Quick start

Prerequisites: Goose `v2026.5+`, `goose-lit`, GCC or Clang (Windows: `tools/gcc_noavx.cmd`), Python 3.10+, and optional `just`.

```bash
just check
just test
just build-cli
just build-daemon
just build-tui
just build-ctl
```

Inspect audio files with the standalone CLI:

```bash
./bin/kometa-fm version
./bin/kometa-fm probe path/to/track.flac
./bin/kometa-fm verify-flac path/to/track.flac
```

## Benchmarks

Single-threaded decode (`goose build -O2`, zero heap allocations, zero `libm`, zero C shims, zero hand-written SIMD) vs single-threaded `ffmpeg 9.0.2` on Intel Core i5-12400F / Windows 11 x86_64; differential oracle passes `107 / 107` cases:

| Format | kometa (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `flac` | 1,482.7x RT | 130.78 MS/s | 628.3x RT | 236.0% | 0 |
| `mp3_128k` | 1,381.8x RT | 121.88 MS/s | 491.3x RT | 281.2% | 0 |
| `aac_adts_128k` | 2,157.1x RT | 190.26 MS/s | 776.0x RT | 278.0% | 0 |
| `ogg_vorbis` | 1,407.7x RT | 124.15 MS/s | 636.9x RT | 221.0% | 0 |
| `ogg_opus_silk` | 1,727.3x RT | 82.91 MS/s | 640.4x RT | 269.7% | 0 |
| `eac3` | 2,102.5x RT | 201.84 MS/s | 715.4x RT | 293.9% | 0 |
| `dsd_dsf` | 1,443.5x RT | 127.32 MS/s | 372.2x RT | 387.8% | 0 |

All 38 codec variants and freestanding 48 kHz DSP numbers are in [`BENCHMARKS.md`](BENCHMARKS.md).

## Repository layout

| Package | Namespace | Scope |
| :--- | :--- | :--- |
| `kometa.goose` | `kometa` | Root facade exporting `media.*`, `codec.*`, `dsp.*`, `player.*`. |
| `media/` | `kometa` | Pure-Goose Sans-IO parsers (`cp1251`, `icy`, MP3/ADTS, `m3u8`, `id3v2`, `ogg`, `mp4`, `webm`, `asf`, `goose-etch`). |
| `codec/` | `kometa_codec` | 38 zero-alloc, zero-`libm` decoders (`wasm32`-clean): WAV, ADPCM, AIFF, DSD, FLAC, ALAC, MP3, AAC, Vorbis, Opus, AC-3/E-AC-3, WavPack, APE, MPC, WMA. |
| `dsp/` | `kometa_dsp` | `wasm32`-clean biquad, LUFS, FFT, scope, mixer, EQ/APO, WSOLA timestretch, visualizer, generator. |
| `player/` | `kometa` | `AudioStreamPipeline`, `PlaylistQueue`, `DeckSource`. |
| `daemon/`, `ctl/`, `ipc/` | `kometa_*` | `kometa-d` dual-deck crossfade daemon, 15s DVR ring, loopback HTTP/WS hub, `goose-audio` + `goose-smtc` + plugins, `kometa-ctl`. |
| `tui/` | `kometa_tui` | Loon studio deck (`kometa-tui`) with EQ/FFT, MilkDrop/EEL + optional `libprojectM-4` + sandboxed `.wasm` visualizers, cover art bridge. |
| `plugins/`, `cli/` | `kometa_*` | `kometa-soloist` external plugin (`kometa_source_v1`), standalone `kometa-fm` CLI. |

## Verification and docs

```bash
just fmt-check
just license-check
just lint
just wasm-check
just oracle
```

See [ARCHITECTURE.md](ARCHITECTURE.md), [BENCHMARKS.md](BENCHMARKS.md), and [ROADMAP.md](ROADMAP.md).

## License

Apache License 2.0. See [LICENSE](LICENSE).

Copyright (c) 2026 Lemon4ksan (Komolov Arsenii).

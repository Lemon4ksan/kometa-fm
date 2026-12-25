<p align="center">
  <img src=".github/assets/kometa_fm-dark.svg#gh-dark-mode-only" alt="kometa-fm" width="60">
  <img src=".github/assets/kometa_fm-light.svg#gh-light-mode-only" alt="kometa-fm" width="60">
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
| `flac` | 1,118.3x RT | 98.63 MS/s | 652.6x RT | 171.4% | 0 |
| `mp3_128k` | 1,024.7x RT | 90.38 MS/s | 652.2x RT | 157.1% | 0 |
| `aac_adts_128k` | 2,036.2x RT | 179.60 MS/s | 675.3x RT | 301.5% | 0 |
| `ogg_vorbis` | 982.9x RT | 86.70 MS/s | 648.9x RT | 151.5% | 0 |
| `ogg_opus_silk` | 1,080.5x RT | 51.87 MS/s | 409.2x RT | 264.1% | 0 |
| `eac3` | 1,887.7x RT | 181.22 MS/s | 386.1x RT | 488.9% | 0 |
| `dsd_dsf` | 1,192.2x RT | 105.15 MS/s | 332.1x RT | 359.0% | 0 |
| `ape` | 1,489.0x RT | 131.33 MS/s | 643.7x RT | 231.3% | 0 |
| `mpc_sv8` | 6,825.8x RT | 327.64 MS/s | 3,400.1x RT | 200.8% | 0 |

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

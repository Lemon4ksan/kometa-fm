# kometa-fm

[![Goose Language](https://img.shields.io/badge/lang-goose-blue.svg?style=flat-square)](https://github.com/aardappel/goose)
[![License](https://img.shields.io/badge/license-Apache%202.0-lightgrey.svg?style=flat-square)](LICENSE)
[![Platform: Linux x64](https://img.shields.io/badge/platform-Linux%20x64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/kometa-fm)
[![Platform: macOS arm64](https://img.shields.io/badge/platform-macOS%20arm64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/kometa-fm)
[![Platform: Windows x64](https://img.shields.io/badge/platform-Windows%20x64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/kometa-fm)

Zero-allocation live internet radio time-machine, frame-accurate stream cutter,
and reusable media primitives written in the [Goose programming
language](https://github.com/aardappel/goose) on top of
[`goose-wing`](https://github.com/Lemon4ksan/goose-wing).

## Architecture

`kometa-fm` (Goose package `namespace kometa;`) separates pure-Goose Sans-IO
media parsers from live networking and UI so the lower media layer composes
directly into both the radio daemon and the
[`anser`](https://github.com/anser-web/anser) web browser engine.

- `media/`: Pure-Goose Sans-IO binary parsers with zero heap allocations
  (`icy` metadata demuxer, MP3/AAC ADTS `0xFFF` frame sync scanner, HLS `.m3u8`
  playlist parser, ID3v2 tag writer, and legacy `Windows-1251` to `UTF-8`
  decoder).
- `server/`: Live streaming ingest (dual-session TLS 1.2 legacy Icecast +
  `PureGoose` CDN resolver), 60-minute multi-reader RAM time-machine buffers
  built on `wing_core::PageRingBuffer` (`total_written` + `page_ring_write` +
  `page_ring_peek_at`), HTTP/1.1 streaming fan-out and WebSocket `TopicTree`
  retained metadata pub/sub behind [`goose-edge`](https://github.com/Lemon4ksan/goose-edge)
  (which terminates ACME, HTTP/2, HTTP/3, and QUIC migration), and private
  Podcast RSS feeds.
- `dsp/`: Goose modules compiled to `wasm32` for 60 FPS browser oscilloscope,
  spectrum analysis, and EBU R128 loudness metering without server-side audio
  transcoding.
- `cli/`: Single-binary server and stream-inspection CLI entrypoint.

## Quick start

Prerequisites: Goose `v2026.5+`, `goose-lit`, GCC or Clang, and optional
[`just`](https://github.com/casey/just).

```bash
just check
just test
just build-cli
./bin/kometa-fm
```

Verify formatting and SPDX headers before committing:

```bash
just fmt-check
just license-check
just lint
```

## Documentation

- [Architecture](ARCHITECTURE.md): Module boundaries, `goose-wing` streaming
  design, RAM ring-buffer math, and browser integration points.
- [Roadmap](ROADMAP.md): Delivery phases from `v0.1` media primitives and RAM
  DVR deck to shared `anser` audio and WebRTC rooms.
- [Contributing](CONTRIBUTING.md) and [Security policy](SECURITY.md): Coding
  invariants, verification commands, and vulnerability reporting.

## License

`kometa-fm` uses the Apache License, Version 2.0. See [LICENSE](LICENSE) for
details.

Copyright (c) 2026 Lemon4ksan (Komolov Arsenii).

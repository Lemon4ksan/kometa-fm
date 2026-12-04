# kometa-fm roadmap

## Phase 1: Pure-Goose media primitives (`v0.1.0`)

- ICY metadata demuxer (`icy-metaint`, `length_byte * 16` block parser,
  `StreamTitle` extractor) and `Windows-1251` to `UTF-8` decoder with mojibake
  repair.
- MP3 MPEG-1/2/2.5 Layer III and AAC ADTS (`0xFFF`) frame header parser with
  2-frame lookahead sync confirmation (`checkfree fn`).
- Zero-allocation HLS `.m3u8` master and media playlist cursor parser.
- Minimal ID3v2.4 header and `APIC` frame writer for frame-exact clip downloads.
- Ogg RFC 3533 page scanner, direct MSB-first CRC-32 verifier, BOS codec
  identification (Opus/Vorbis/FLAC), and chained comment tag cursor.
- Comprehensive `goose-lit` regression suites covering malformed streams,
  truncated frames, and encoding edge cases.

## Phase 2: `goose-wing` streaming core and RAM DVR (`v0.2.0`)

- Dual-session upstream ingest (`session.unlimited_response_stream`):
  - Legacy Icecast 2.4 / SHOUTcast v1 session (`SystemOpenSsl` /
    `SystemSchannel` + `TlsMinVersion.Tls12`, plus `allow_icy_status_line` in
    `wing_client` or thin `wing_net::Transport` dialer).
  - Modern CDN resolver session (`PureGoose` + custom `ClientProfile` or
    external resolver hook) for `stvol.tv` and HLS indie radio hubs.
- 1-writer / N-reader 60-minute RAM ring buffer on `wing_core::PageRingBuffer`
  (`total_written`, `page_ring_write`, `page_ring_peek_at`) with slow-consumer
  cursor recovery.
- HTTP/1.1 streaming fan-out and WebSocket `TopicTree` retained `now_playing`
  events, paired with `goose-edge` in front for ACME, HTTP/2, HTTP/3, and QUIC
  connection migration (also soak-testing `goose-edge` on unbounded audio
  streams).
- Retrospective clip cutter endpoint (`/api/v1/stations/{slug}/clip`) and
  private Podcast RSS feed (`/rss/clips.xml`).

## Phase 3: Studio deck UI and `wasm32` DSP (`v0.3.0`)

- SolidJS hardware-deck frontend with scrubbable 60-minute tape timeline,
  ICY track ticks, and live server telemetry HUD.
- Goose `wasm32` DSP module for 60 FPS phosphor oscilloscope, FFT spectrum, and
  client-side EBU R128 loudness leveling.
- Static GitHub Pages demo mode on CORS-friendly streams and single-command
  Docker image.
- Optional Telegram clip export reusing `tg_api` multipart `sendAudio`.

## Phase 4: Shared `anser` audio and low-latency WebRTC (`v0.4.0+`)

- Share `media/` parsers and PCM decoder shims with `anser` for native
  `<audio>` and Web Audio playback.
- Live WebRTC / WebTransport listening rooms with sub-100 ms sync and one-click
  browser-to-server DJ broadcast.

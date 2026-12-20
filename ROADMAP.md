# kometa-fm roadmap

## Phase 1: Pure-Goose media, codec, DSP, and player core (Implemented)

- `media/` Sans-IO primitives: ICY metadata demuxer, `Windows-1251` decoder with
  mojibake repair, MP3/ADTS `0xFFF` frame sync scanner, HLS `.m3u8` cursor,
  ID3v2 writer, Ogg RFC 3533 page scanner, ISO BMFF MP4/fMP4 demuxer,
  WebM/Matroska EBML demuxer, ASF parser, and `tags` over `goose-etch`.
- `codec/` freestanding pure-Goose decoders (`wasm32`-clean, zero heap, zero
  `libm`): 37 format variants across WAV/PCM, MS/IMA ADPCM, AIFF/AIFC,
  DSD64/128, FLAC, Ogg FLAC, ALAC, MP3, AAC-LC 5.1 & HE-AAC SBR/PS, Ogg Vorbis
  I, Ogg Opus (CELT/SILK), AC-3/E-AC-3, WavPack, APE, Musepack, and WMA
  (v1/v2/Pro/Lossless), plus MIME probing and `AudioDecoder` facade.
- `dsp/` freestanding audio DSP (`wasm32`-clean): biquad EQ, Equalizer APO
  config, EBU R128 LUFS, `FftPlan`/`FftWidePlan`, scope/envelope, mixer, Web
  Audio nodes, WSOLA time-stretch, visualizer, and signal generator.
- `player/` Sans-IO `AudioStreamPipeline`, `PlaylistQueue` (`.m3u`/`.m3u8`), and
  `DeckSource` random-access file prober/seeker.
- `cli/` standalone `kometa-fm` binary (`version`, `help`, `probe`,
  `verify-flac`), `ffmpeg` differential oracle, `wasm32` verification, and
  benchmark suite (`BENCHMARKS.md`).

## Phase 2: Local daemon, TUI studio deck, and plugins (Implemented)

- External `github.com/Lemon4ksan/goose-audio@v0.1.0`: `AudioBackend.Null` SPSC
  ring, `AudioBackend.OsNative` dynamic OS playback (WASAPI/WinMM/AudioQueue/Pulse/ALSA),
  lock-free `AudioCapture` endpoint and process loopback, and multi-source
  `MixerBus` with Hermite resampling (extracted out of `kometa-fm`).
- `ipc/` and `daemon/` (`kometa-d`): dual-deck equal-power crossfade engine,
  `MmapFile` + HTTP/ICY/HLS ingest, 15-second rolling DVR PCM ring and WAV
  recorder/clip saver, localhost HTTP/1.1 + WebSocket control hub, OS media
  transport sync (`goose-smtc`), metadata tag reading (`goose-etch`), and
  `kometa_source_v1` plugin hosting.
- `tui/` (`kometa-tui`) and `ctl/` (`kometa-ctl`): Loon terminal studio deck
  with Equalizer APO + FFT analysis, built-in MilkDrop preset/EEL + optional
  `libprojectM-4` + sandboxed `.wasm` (`gosling`) visualizers, Queue/Playlists,
  Focus view, Sources manager, cover art C11 decode bridge, and one-shot
  loopback CLI controller.
- `plugins/sources/soloist`: `kometa-soloist` external source plugin for
  Spotify Connect (`kometa_source_v1`).

## Phase 3: Multi-listener `server/` relay and `goose-edge` (Future)

- `relay/` (`namespace kometa_relay`, sidecar `relay/kometa_relay.build`): pure
  zero-global streaming relay slice with SSRF Redirect Fence, HLS Sequence
  Anchor, and seeded simulator (`relay/sim.goose`).
- `server/` directory (planned, not yet implemented): dual-session upstream
  ingest (`unlimited_response_stream`, planned split TLS 1.2 + CDN resolver
  sessions), planned 1-writer / N-reader 60-minute `PageRingBuffer` RAM DVR
  (external/not yet wired in `kometa-fm`), HTTP/1.1 streaming fan-out, and
  planned WebSocket `now_playing` pub/sub topic (only the TUI renderer
  `tui_draw_now_playing_card` exists today).
- Fronted by `goose-edge` for ACME, HTTP/2, HTTP/3, and QUIC connection
  migration.
- Frame-exact ID3v2 clip export endpoint (`/api/v1/stations/{slug}/clip`),
  private Podcast RSS feeds (`/rss/clips.xml`), and optional Telegram export.

## Phase 4: `web/` browser deck and shared `anser` integration (Future)

- `web/` directory (planned, not yet implemented): SolidJS hardware-deck UI
  paired with `kometa_dsp` / `kometa_codec` compiled to `wasm32`, scrubbable
  60-minute tape timeline, and static CORS-friendly demo mode.
- Direct integration of `media/`, `codec/`, and `dsp/` into the `anser` web
  browser engine (`<audio>` and Web Audio) plus low-latency WebRTC /
  WebTransport listening rooms.

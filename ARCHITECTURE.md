# kometa-fm architecture

`kometa-fm` is a zero-allocation audio player stack and reusable pure-Goose
media/codec/DSP library. Its layering keeps the core parsers, 38-variant codec
suite, and DSP kernels free of heap allocations, `libm`, sockets, and mandatory
external runtime binaries such as FFmpeg.

## Package layering

1. `media/` (`namespace kometa`, pure-Goose Sans-IO):
   Zero sockets, zero filesystem calls, zero C shims. Parsers accept
   `const u8[:]` slices and write into caller-owned bounded buffers:
   `cp1251` (with mojibake repair), `icy` metadata demuxer, `frame_sync`
   (MP3/ADTS `0xFFF` lookahead), `m3u8` zero-copy HLS cursor, `id3v2` writer,
   `ogg` RFC 3533 page scanner, `mp4` ISO BMFF / fMP4 audio demuxer, `webm`
   EBML / Matroska audio demuxer, `asf` parser, and `tags` over `goose-etch` +
   `frame_sync`.
2. `codec/` (`namespace kometa_codec`, freestanding `wasm32`-clean):
   Zero heap allocations, zero `libm`, zero OS/C shims. Implements MSB
   `BitReader`, WAV/PCM (i16, f32, u-law, a-law), MS/IMA ADPCM, AIFF/AIFC,
   DSD64/128 (DSF/DSDIFF), FLAC (up to 6ch + MD5 + `SEEKTABLE`), Ogg FLAC,
   ALAC, MP3, AAC-LC 5.1 & HE-AAC SBR/PS, Ogg Vorbis I (Floor 0/1, up to 6ch),
   Ogg Opus (CELT & SILK, up to 6ch), AC-3 / E-AC-3 (5.1), WavPack, Monkey's
   Audio (APE), Musepack (SV7/SV8), WMA (v1/v2/Pro/Lossless), MIME probing
   (`mime.goose`), and the unified `AudioDecoder` facade (`decoder.goose`) with
   incremental `rebase_input`, `seek_to_frame`/`seek_to_ms`, and ITU stereo
   downmix. Compiled and tested freestanding under `wasm32-unknown-unknown`
   (`tools/verify_wasm32.py`) and verified against `ffmpeg` via
   `tools/diff_oracle.py`.
3. `dsp/` (`namespace kometa_dsp`, freestanding `wasm32`-clean):
   Shared audio analysis and processing compiling to native targets and
   `wasm32`: freestanding `math`, `biquad`, `lufs` (EBU R128), radix-2/4
   `fft` (`FftPlan` and `FftWidePlan`), `scope`, `mixer`, Web Audio `nodes`
   (`CompressorStereo`, `DelayLine`/`StereoDelayLine`, `StereoPanner`,
   `WaveShaper`, `IirFilter`, `AudioParamStepper`), `eq` (parametric/graphic
   EQ + Equalizer APO config), `timestretch` (WSOLA stereo), `visualizer`
   (spectrum, scope, goniometer), and `generator`.
4. `player/` (`namespace kometa`, pure-Goose Sans-IO):
   Sits above `media/`, `codec/`, and `dsp/` (excluded from `kometa_codec.build`
   and `kometa_dsp.build`):
   - `stream_pipeline.goose`: `AudioStreamPipeline` (optional `IcyDemuxer` +
     CP1251 repair, progressive container/codec auto-detect, O(1) prefix
     compaction, `seek_to_ms`) and `HlsPlaylistCursor`.
   - `playlist.goose`: `.m3u`/`.m3u8` parser/formatter and bounded
     `PlaylistQueue`.
   - `deck_source.goose`: Chunked random-access file prober, duration resolver,
     and seek planner.
5. `audio/` (`namespace kometa_audio`, `audio/kometa_audio.build`):
   Thin C11 OS audio boundary excluded from `kometa*.build` so core/codec/DSP
   packages remain C-free:
   - `kometa_audio.goose` + `shim/audio_bridge.c`: `AudioBackend.Null` SPSC
     ring and `AudioBackend.OsNative` dynamic OS loader (WASAPI, WinMM,
     CoreAudio AudioQueue, PulseAudio, ALSA) with zero link-time SDK deps.
   - `kometa_audio.goose` + `shim/capture_bridge.c`: Lock-free `AudioCapture`
     for OS endpoint capture and Windows WASAPI process loopback (plus
     PulseAudio and AudioQueue backends).
   - `ring_buffer.goose` and `mixer_bus.goose`: SPSC ring buffers and
     multi-source `MixerBus` with Hermite resampling.
6. `ipc/` (`namespace kometa_ipc`, `ipc/kometa_ipc.build`):
   Shared flat POD snapshots, `/api/v1/*` and `/ws*` route constants, `VIS1`
   telemetry codecs, process spawn/arg helpers (`shim/proc_bridge.c`), and
   `kometa_source_v1` external plugin manifest/JSON wire codecs.
7. `daemon/` (`namespace kometa_daemon`, `kometa-d`):
   Headless background player daemon structured around two isolated domains:
   - Main thread (`engine.goose`, `runner.goose`, `ingest.goose`, `dvr.goose`,
     `sources.goose`, `smtc_sync.goose`, `storage.goose`): `PlayerEngine`
     dual-deck equal-power crossfade, EQ/WSOLA/LUFS/limiter chain, chunked
     `MmapFile` and HTTP/ICY/HLS ingest over `goose-wing`, 15-second rolling DVR
     PCM ring + instant WAV clip saver + live WAV recorder, `kometa_source_v1`
     external source plugin host + capture routing, `goose-smtc` OS media
     transport sync, and `goose-etch` tag extraction.
   - Hub worker thread (`hub.goose`): Strictly isolated from `engine.goose` and
     `kometa_audio` so thread workers never pull in non-flat audio globals;
     serves localhost `127.0.0.1` HTTP/1.1 routes and RFC 6455 WebSocket topics
     (`state`, `vis`, `plugin_ui`, `/ws/plugin`).
8. `tui/` (`namespace kometa_tui`, `kometa-tui`), `ctl/` (`kometa-ctl`),
   `plugins/` (`plugins/sources/soloist`), and `cli/` (`kometa-fm`):
   - `tui/`: Loon studio deck connecting to `kometa-d` over loopback HTTP/WS
     with EQ APO + FFT view (`views_eq`), Visualizer deck (`views_vis`:
     built-in MilkDrop preset/EEL renderer, optional `libprojectM-4` C11 bridge
     in `shim/projectm_bridge.c`, and sandboxed `.wasm` `kometa_vis_v1` plugins
     via `gosling`), Queue/Playlists (`views_queue`), Focus expanded cover view
     (`views_focus`), Sources (`views_sources`), and cover art decoding via
     `goose-etch` + C11 bridge (`shim/cover_bridge.c`).
   - `ctl/`: One-shot loopback HTTP controller (`kometa-ctl`).
   - `plugins/sources/soloist`: `kometa-soloist` external source plugin
     implementing `kometa_source_v1` for Spotify Connect (`shim/soloist_proc.c`).
   - `cli/`: Standalone `kometa-fm` binary (`version`, `help`, `probe`,
     `verify-flac`).

## Ingest and `goose-wing` streaming constraints

HTTP/ICY/HLS stream ingest in `daemon/ingest.goose` accounts for real-world
radio server behavior on top of `goose-wing`:

1. Legacy SHOUTcast v1 (`ICY 200 OK`) status lines: normalized without patching
   core RFC 9112 parsers via `allow_icy_status_line` or transport-level
   handling.
2. Unbounded 24/7 response bodies: `session.unlimited_response_stream = true`
   prevents `open_response_stream` from truncating live streams.
3. Split TLS profiles: legacy Icecast 2.4 (`SystemOpenSsl` / `SystemSchannel`
   with `TlsMinVersion.Tls12`) is kept separate from `PureGoose` custom
   `ClientProfile` sessions.
4. SSRF boundary discipline: `wing_security::SsrfGuardPolicy` keeps
   `deny_local_network: true` for untrusted URLs unless explicitly overridden by
   trusted configuration.

Future multi-listener relay components (`server/` on `wing_core::PageRingBuffer`
behind `goose-edge`, and `web/` browser deck) are tracked in
[ROADMAP.md](ROADMAP.md) and are not yet implemented directories in this
repository.

# kometa-fm architecture

`kometa-fm` (Goose package `namespace kometa;`) is a single-binary self-hosted
radio deck and reusable Goose media package. Its design keeps the streaming hot
path free of heap allocations, garbage collection, and mandatory external
binaries such as FFmpeg.

## Package layering

1. `media/` (pure-Goose Sans-IO core):
   Zero sockets, zero filesystem calls, zero C shims. Every parser accepts
   `const u8[:]` slices and writes into caller-owned bounded buffers (`icy`,
   `frame_sync` MP3/ADTS with 2-frame lookahead, `m3u8` zero-copy cursor,
   `id3v2`, `ogg` RFC 3533 with CRC-32 and chained comments, and `cp1251` with
   mojibake repair). Because this layer is self-contained, both `kometa/server`
   and external consumers such as `anser` can import `kometa` media parsers
   without pulling in server runtime code.
2. Dual-profile audio codec and output boundary (future `kometa_codec` /
   `kometa_audio`, mirroring `TlsBackendKind` in `goose-wing`):
   For PC CLI playback (`kometa-fm play`) and `anser` `<audio>` / Web Audio
   integration, PCM decoding exposes two selectable profiles behind one
   Sans-IO frame interface (`decode_frame(in_bytes, out_pcm)`):
   - `PureGoose`: zero-heap, memory-safe native Goose decoders (WAV, FLAC,
     followed by MP3/Vorbis/AAC-LC), identical across OSes and `wasm32`.
   - `SystemOs` / C11 shim: optional platform codecs (`mfplat.dll` Media
     Foundation, `AudioToolbox`, `libopus`, single-header C decoders) and
     `miniaudio.h` OS audio output, also serving as a differential PCM oracle
     for verifying `PureGoose` decoders.
   Server builds (`kometa-fm serve`) omit `kometa_audio` and require zero audio
   drivers or FFmpeg.
2. `server/` (live network engine on `goose-wing` behind `goose-edge`):
   Owns dual-session upstream ingest, dynamic stream resolvers for stations
   without static Icecast URLs, 1-writer / N-reader virtual-memory page-mirrored
   ring buffers (`wing_core::PageRingBuffer`), HTTP/1.1 chunked streaming
   fan-out, WebSocket `TopicTree` retained pub/sub, and clip export (direct
   download, Podcast RSS, and optional Telegram Bot API). Public TLS/ACME,
   HTTP/2, HTTP/3, and QUIC connection migration are terminated in front by
   `goose-edge` so `kometa` does not duplicate an edge H2/H3/ACME reactor.
3. `dsp/` (shared audio analysis targeting `wasm32` and native):
   Computes waveform decimation, FFT bins, and EBU R128 short-term LUFS from
   browser-decoded `f32` PCM frames inside WebAssembly so the server never
   spends CPU decoding MP3 or AAC for web listeners.
4. `web/` (hardware studio deck UI):
   SolidJS interface paired with `kometa` compiled to `wasm32`, providing a
   scrubbable 60-minute tape timeline, ICY track markers, one-click frame-exact
   clip cutting, and live stack telemetry.

## RAM time-machine and frame-exact clipping

A 160 kbps MP3 or AAC stream consumes 20 KB/s (1.2 MB/min, 72 MB/hour).
`wing_core::PageRingBuffer` maps physical pages twice across adjacent virtual
address ranges (`[0..cap)` and `[cap..2*cap)`), up to `0x7FFF0000` bytes.
Any historical slice that wraps past the end of the ring reads as one
contiguous `const u8[:]` slice with zero `memmove` compaction.

DVR fan-out requires the 1-writer / N-reader `PageRingBuffer` mode in
`goose-wing`:

- Monotonic byte counter `total_written: u64`.
- `page_ring_write(pr, chunk)` writing already-decrypted, de-chunked,
  ICY-stripped audio frames and overwriting the oldest tail bytes on wrap.
- `page_ring_peek_at(pr, abs_offset, dst)` (or mirrored slice read) from each
  listener's independent absolute cursor, detecting writer overrun if a slow
  reader falls behind `total_written - capacity`.

As raw audio bytes enter the ring after ICY metadata stripping, the `media/`
frame scanner locates MP3 and AAC ADTS syncwords (`0xFFF`) and records
monotonic `(timestamp_ms, byte_offset)` index entries. Two features come out of
this index without transcoding:

- Live rewind: clients open `/stream/{slug}?offset_sec=-1800` and start reading
  from the nearest valid frame boundary 30 minutes behind live.
- Retrospective clip cut: clients request `[start_ms, end_ms]` from the active
  ring, and the server writes an ID3v2 header followed by the exact frame-aligned
  bytes from RAM in under a millisecond.

## Upstream compatibility constraints with `goose-wing`

Real-world radio servers diverge from strict RFC 9112 and TLS 1.3 defaults.
`kometa/server` handles five integration boundaries explicitly:

1. Legacy SHOUTcast v1 status line (`ICY 200 OK`): `open_response_stream` reads
   response headers directly inside `client_internal::open_h1_response_stream`,
   so callers cannot rewrite the raw status line externally. Legacy SHOUTcast v1
   requires either opt-in `allow_icy_status_line: bool` inside `wing_client` /
   `h1_exchange` or a thin dedicated dialer over `wing_net::Transport`.
2. Unbounded 24/7 response bodies: enable `session.unlimited_response_stream`
   on upstream radio sessions so `open_response_stream` sets
   `out_stream.max_body_bytes = 0` cleanly.
3. Split upstream `Session` pools (TLS 1.2 vs custom fingerprint): `SystemOpenSsl`
   and `SystemSchannel` ignore `ClientProfile.tls` and emit native OpenSSL or
   Schannel JA4 fingerprints, while `profile.goose` only ships `Wing/1.0`
   (no built-in browser presets, and `p0f` does not alter OS SYN options without
   a C/eBPF layer). Keep two distinct ingest sessions:
   - Legacy Icecast 2.4 session using `SystemOpenSsl` (Linux/macOS) or
     `SystemSchannel` (Windows) with `TlsMinVersion.Tls12`.
   - Modern CDN/resolver session (`stvol.tv`, HLS hubs, Twitch) using `PureGoose`
     with a custom `ClientProfile` (or an external resolver proxy).
4. Edge termination via `goose-edge`: `goose-wing`'s built-in `reactor_io_internal`
   serves HTTP/1.1 (`handle_connection_wire_pipelined_stream`), while
   `ResponseStream` and `QuicMigrationManager` are sans-IO primitives. Run
   `goose-edge` in front of `kometa` for ACME, HTTP/2, HTTP/3, and QUIC
   connection migration, keeping `kometa` on plain HTTP/1.1 streaming and
   WebSockets internally.
5. Local-network streams in self-hosted deployments: keep SSRF protection
   enabled for user-submitted URLs, and allow opting out of `deny_local_network`
   only for explicitly trusted admin-configured stations.

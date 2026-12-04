# Security policy

## Supported versions

`kometa-fm` is in alpha (`0.x`). Security fixes apply only to the `main` branch
and the latest tagged release in `version.txt`.

## Reporting a vulnerability

Do not open public GitHub issues or pull requests for suspected vulnerabilities.
Report security bugs through [GitHub Private Vulnerability
Reporting](https://github.com/Lemon4ksan/kometa-fm/security/advisories/new).

Include these details in your report:

- Affected subsystem and source file path (for example, `media/icy.goose`,
  `media/frame_sync.goose`, or `server/ingest.goose`).
- A reproduction test case or raw stream capture that triggers the issue.
- Impact class: SSRF bypass, out-of-bounds read or write, ring-buffer memory
  exhaustion, integer overflow, or malformed-stream denial of service.

Reports receive an initial triage response within 7 days.

## Scope

The security boundary covers untrusted upstream radio streams, dynamic stream
resolvers, user-supplied station manifests, and public HTTP/WebSocket listener
endpoints:

- SSRF protection on upstream station URLs and resolver redirects (blocking
  loopback, private CIDR ranges, and cloud metadata endpoints by default via
  `goose-wing`'s `SsrfGuardPolicy`).
- Untrusted binary parsing in `media/` (ICY metadata framing, MP3/ADTS frame
  headers, HLS `.m3u8` playlists, and ID3v2 tags) under strict bounded buffers.
- Slow-consumer isolation and fixed per-station memory ceilings in
  `PageRingBuffer` so stalled listeners cannot exhaust server RAM or stall
  upstream ingest.
- Header and metadata sanitization before relaying `StreamTitle` over WebSocket
  or writing ID3v2 / Podcast RSS XML outputs.

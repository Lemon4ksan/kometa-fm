# Agent rules: workflow, streaming invariants, and geometry (Part 2 of 2)

This file (`.agents/AGENTS.md`) and root [`AGENTS.md`](file:///AGENTS.md) form
the two-part rulebook for `kometa-fm`. Both are loaded into `<user_rules>`; keep
each under 13.5 KB so neither is truncated.

## Commit conventions and releases

Releases are managed via `release-please` on `main`.

- Follow Conventional Commits (`feat:`, `fix:`, `refactor:`, `perf:`, `style:`,
  `test:`, `docs:`, `chore:`).
- Keep Git history linear (rebase or squash; no merge commits).
- Do not edit `version.txt` or `CHANGELOG.md` by hand on feature branches.

## Verification and `goose-lit`

Run all applicable checks and observe exit code `0` before claiming completion:

```bash
just check                    # goose-lit check .
just test                     # goose-lit tests
just fmt-check                # goose format --check
just license-check            # python tools/licensing.py --check
just lint                     # ruff check tools/
```

Every `tests/*_test.goose` file must start with SPDX headers and LIT directives:

```goose
// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: ...
```

On Windows, `.litconfig` routes compilation through `tools/gcc_noavx.cmd`
(`-mstackrealign`, 32 MiB stack via `kometa.build`). Keep `.lit/cache/` ignored
in `.gitignore`.

## Domain and `goose-wing` streaming invariants

1. **Zero heap or data-stack allocations on the audio hot path**:
   ICY demuxing, MP3/ADTS frame sync scanning, ring-buffer writes, and client
   fan-out must operate on pre-allocated buffers (`PageRingBuffer` and
   stack-fixed `u8[..N]` slices).
2. **1-writer / N-reader `PageRingBuffer` contract**:
   DVR writes only already-decrypted, de-chunked, ICY-stripped frames via
   `page_ring_write(pr, chunk)` with a monotonic `total_written: u64` counter.
   Each listener tracks an independent absolute byte offset via
   `page_ring_peek_at(pr, abs_offset, dst)` and checks against writer overrun
   (`abs_offset + cap < total_written`).
3. **Legacy SHOUTcast v1 (`ICY 200 OK`) handling**:
   `open_response_stream` reads response headers internally in
   `client_internal::open_h1_response_stream`, so callers cannot rewrite
   `"ICY "` externally. Support SHOUTcast v1 either via `allow_icy_status_line`
   inside `wing_client` / `h1_exchange` or via a thin dialer directly over
   `wing_net::Transport`.
4. **Unbounded live streams via `session.unlimited_response_stream`**:
   Enable `session.unlimited_response_stream = true` on upstream radio sessions
   so `open_response_stream` sets `out_stream.max_body_bytes = 0` without
   truncating 24/7 audio streams.
5. **Dual upstream `Session` pools (TLS 1.2 vs custom fingerprint)**:
   Never mix `SystemOpenSsl` / `SystemSchannel` with custom `ClientProfile.tls`
   assumptions (system backends emit native OpenSSL/Schannel JA4, and
   `profile.goose` only provides `Wing/1.0` without browser presets or OS-level
   TCP SYN mutation). Maintain two separate ingest sessions:
   - Legacy Icecast 2.4 session (`SystemOpenSsl` / `SystemSchannel` +
     `TlsMinVersion.Tls12`).
   - Modern CDN resolver session (`PureGoose` + custom `ClientProfile`, or an
     external resolver proxy).
6. **Edge termination via `goose-edge`**:
   Keep `kometa/server` on HTTP/1.1 streaming (`reactor_io_internal`) and
   WebSockets. Delegate ACME, HTTP/2, HTTP/3, and QUIC connection migration to
   `goose-edge` in front of `kometa` rather than building a second H2/H3/ACME
   reactor inside `kometa`.
7. **SSRF boundary discipline**:
   Keep `wing_security::SsrfGuardPolicy` enabled with `deny_local_network: true`
   for user-supplied URLs and resolver redirects. Only allow local-network
   upstreams when explicitly configured by the host administrator.
8. **Slow-consumer isolation and frame-aligned clip output**:
   A stalled listener must never block upstream ingest or drop frames for other
   listeners. Advance slow reader cursors to the next indexed `0xFFF` frame
   boundary on overrun; all rewind responses and cut `.mp3`/`.aac` clips must
   start and end on validated `0xFFF` frame boundaries.

## Code clarity invariants

1. **Zero pass-through wrappers or dead code**:
   Never write 1-line wrapper functions, trivial `new_foo()` constructors when
   `Foo { .. }` suffices, or redundant slice `type` aliases.
2. **UFCS methods over C-style prefixes**:
   Domain struct and enum operations must be receiver-first UFCS methods
   (`recv.reset()`, `cur.next(src)`, `err.ok()`). Keep module prefixes only on
   constants, factory constructors, and raw-slice/scalar free functions.
3. **Concrete `// Example:` docs on binary parsers and cursor mutators**:
   Document input bytes and return values on `parse_*`, `decode_*`, and cursor
   advancing functions. Omit on trivial helpers.
4. **No consecutive `bool` parameter traps**:
   Use enums or config structs instead of `fn f(a: bool, b: bool)`.
5. **Transactional rollback on parse errors**:
   Functions mutating an in-out cursor or output buffer and returning `bool` or
   an error enum must roll back partial state via `defer` on every failure path.
6. **Named protocol constants over magic numbers**:
   Define `ICY_META_BLOCK_MULTIPLIER`, `MPEG_SYNC_MASK`, `ADTS_HEADER_LEN`, and
   frame-rate tables as module-level `const` declarations.
7. **Zero placeholder code or silent buffer drops**:
   Never leave `TODO`/`FIXME` stubs or ignore `try_push`/`try_append` overflow.
8. **SPDX Apache-2.0 headers on every source file**:
   Run `python tools/licensing.py --check` before committing.

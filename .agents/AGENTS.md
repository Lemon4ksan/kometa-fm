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
just logbook-check            # python tools/logbook.py --check
just license-check            # python tools/licensing.py --check
just lint                     # ruff check tools/
```

Run `just logbook` (`python tools/logbook.py`) to regenerate
`docs/internals.md`; do not edit `docs/internals.md` by hand. `logbook` tag
grammar: `// Defense(<class>):`, `// Invariant(<ref>):`, or
`// Quirk(<peer/OS>):` with a reason >= 15 chars and a `Cost:` clause >= 15
chars. Place ASCII diagrams in lines 1-80 only. Avoid Go-style `if/else`
narration, AI buzzwords, and `TODO`/`FIXME`/`HACK`/`XXX`.

Remote `laptop` offload (`laptop-run`): check `laptop-run --status` first.
Use `-j 4` (or `-j 2` if untracked heavy `goose.exe` PIDs are active) and do
not run `kometa-fm` and `kometa-tv` full builds/tests concurrently.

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
2. **1-writer / N-reader `PageRingBuffer` contract (planned Phase 3)**:
   `PageRingBuffer` is not yet wired in `kometa-fm` (`daemon/dvr.goose` uses a
   15-second `i16[>..]` ring today). Planned `server/` DVR writes only
   already-decrypted, de-chunked, ICY-stripped frames with a monotonic
   `total_written: u64` counter and overrun checks per reader.
3. **Legacy SHOUTcast v1 (`ICY 200 OK`) handling**:
   `open_response_stream` reads response headers internally in `goose-wing`.
   Today `daemon/ingest.goose` handles `ICY 200 OK` via `ingest_parse_http_head`
   on plain TCP sockets (`allow_icy_status_line` is a planned external option,
   not present in `kometa-fm`).
4. **Unbounded live streams via `cfg.unlimited_response_stream`**:
   Enable `unlimited_response_stream = true` on upstream radio client configs
   so `open_response_stream` does not truncate 24/7 audio streams.
5. **TLS floor and planned dual `Session` pools**:
   `daemon/ingest.goose` sets `tls_min_version: tls::TlsMinVersion.Tls12`.
   Separate legacy Icecast 2.4 (`SystemOpenSsl`/`SystemSchannel`) and custom
   `PureGoose` `ClientProfile` pools are planned external designs, not yet
   defined in `kometa-fm`.
6. **Edge termination via `goose-edge` (planned Phase 3)**:
   `server/` does not exist yet. When added, delegate ACME, HTTP/2, HTTP/3, and
   QUIC connection migration to `goose-edge` rather than building a second
   H2/H3/ACME reactor inside `kometa-fm`.
7. **SSRF boundary discipline**:
   Keep local-host redirect blocking enabled for user-supplied URLs
   (`allow_loopback_ssrf` in `daemon/ingest.goose`; `wing_security::SsrfGuardPolicy`
   is external). Only allow local-network upstreams when explicitly configured.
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

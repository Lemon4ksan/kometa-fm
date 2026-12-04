# Contributing to kometa-fm

This document describes architectural invariants, local setup, and verification
workflows for `kometa-fm`.

## Architectural invariants

1. Keep `media/` 100% pure-Goose Sans-IO. Do not add sockets, filesystem I/O,
   or C shims inside `media/`.
2. Enforce bounded buffers fail-closed. Every wire, playlist, and audio frame
   parser must return an explicit status or `bool` on overflow or malformed
   input rather than panicking or silently truncating.
3. Avoid heap or unnecessary data-stack growth in hot streaming loops. Use
   stack-fixed buffers (`T[..N]`), caller-owned arenas, and
   `wing_core::PageRingBuffer`.
4. Normalize non-RFC radio quirks (`ICY 200 OK`, `Windows-1251` ICY tags) at
   the ingest edge without patching core `goose-wing` parsers.

## Prerequisites

- Goose compiler `v2026.5+` on `PATH`.
- `goose-lit` (`v0.1.0+`) for checks and native test suites.
- GCC 14+ (MinGW-w64 on Windows via `tools/gcc_noavx.cmd`) or Clang 18+.
- Python 3.10+ for `tools/licensing.py`.
- `just` (optional) for recipes in [`Justfile`](Justfile).

## Verification workflow

Run all relevant checks before opening a pull request:

```bash
just check            # typecheck all entry points and submodules
just test             # compile and run all LIT test suites
just fmt-check        # verify Goose formatting
just license-check    # verify Apache-2.0 SPDX headers
just lint             # lint Python tooling
```

Format code and markdown before committing:

```bash
goose format .
goosemarklint fmt .
goosemarklint check .
```

## Commit conventions

- Use Conventional Commits (`feat:`, `fix:`, `refactor:`, `perf:`, `test:`,
  `docs:`, `chore:`).
- Keep Git history linear (rebase or squash; no merge commits).
- Include regression LIT tests in `tests/` for every bugfix or parser feature.

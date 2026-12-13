#!/usr/bin/env python3

# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Lemon4ksan

"""Verify freestanding `wasm32-unknown-unknown` compilation, linking, and execution
of pure-Goose `kometa_dsp` and `kometa_codec` modules using `clang`, `wasm-ld`, and `bun`."""

from __future__ import annotations

import argparse
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
WASM_DIR = REPO_ROOT / "tools" / "wasm32"
PRELUDE_H = WASM_DIR / "wasm_prelude.h"
RT_C = WASM_DIR / "wasm_rt.c"

DEFAULT_TARGETS = [
    ("tests/dsp_biquad_test.goose", "1M"),
    ("tests/dsp_fft_test.goose", "1M"),
    ("tests/dsp_lufs_test.goose", "1M"),
    ("tests/dsp_nodes_test.goose", "1M"),
    ("tests/dsp_eq_test.goose", "1M"),
    ("tests/dsp_scope_test.goose", "1M"),
    ("tests/dsp_mixer_test.goose", "1M"),
    ("tests/dsp_timestretch_test.goose", "1M"),
    ("tests/dsp_visualizer_test.goose", "1M"),
    ("tests/dsp_generator_test.goose", "1M"),
    ("tests/dsp_webaudio_test.goose", "1M"),
    ("tests/codec_wav_test.goose", "1M"),
    ("tests/codec_adpcm_test.goose", "1M"),
    ("tests/codec_aiff_dsd_test.goose", "2M"),
    ("tests/codec_vorbis_floor0_test.goose", "2M"),
    ("tests/codec_facade_test.goose", "2M"),
]


def parse_wasm_sections(data: bytes) -> list[tuple[int, int]]:
    if len(data) < 8 or data[:8] != b"\x00asm\x01\x00\x00\x00":
        raise ValueError("Invalid WebAssembly magic/version")
    pos = 8
    sections: list[tuple[int, int]] = []
    while pos < len(data):
        sid = data[pos]
        pos += 1
        sz = 0
        shift = 0
        while True:
            b = data[pos]
            pos += 1
            sz |= (b & 0x7F) << shift
            shift += 7
            if not (b & 0x80):
                break
        sections.append((sid, sz))
        pos += sz
    if pos != len(data):
        raise ValueError("Truncated WebAssembly section")
    return sections


def compile_and_check_target(
    rel_src: str, stack_reserve: str, tmpdir: pathlib.Path, bun_exe: str | None
) -> tuple[int, bool]:
    src = REPO_ROOT / rel_src
    stem = src.stem
    c_path = tmpdir / f"{stem}.c"
    obj_path = tmpdir / f"{stem}.o"
    rt_obj = tmpdir / f"{stem}_rt.o"
    wasm_path = tmpdir / f"{stem}.wasm"

    subprocess.run(
        ["goose", "--stack-reserve", stack_reserve, "-o", str(c_path), str(src)],
        cwd=REPO_ROOT,
        check=True,
        capture_output=True,
        text=True,
    )
    c_text = c_path.read_text(encoding="utf-8", errors="replace")
    m = re.search(r"#define\s+GS_RUNTIME_VERSION\s+([0-9A-Za-z_]+)", c_text)
    if not m:
        raise RuntimeError(f"GS_RUNTIME_VERSION not found in {c_path}")
    rt_sym = f"gs_rt_start_{m.group(1)}"

    subprocess.run(
        [
            "clang",
            "--target=wasm32-unknown-unknown",
            "-O2",
            "-ffreestanding",
            "-DGS_EMBEDDED_JIT",
            "-include",
            str(PRELUDE_H),
            "-c",
            str(c_path),
            "-o",
            str(obj_path),
        ],
        check=True,
    )
    subprocess.run(
        [
            "clang",
            "--target=wasm32-unknown-unknown",
            "-O2",
            "-ffreestanding",
            "-fno-builtin",
            f"-DGS_WASM_RT_START={rt_sym}",
            "-c",
            str(RT_C),
            "-o",
            str(rt_obj),
        ],
        check=True,
    )
    subprocess.run(
        [
            "wasm-ld",
            "--no-entry",
            "-z",
            "stack-size=8388608",
            "--export=main",
            str(obj_path),
            str(rt_obj),
            "-o",
            str(wasm_path),
        ],
        check=True,
    )

    wasm_bytes = wasm_path.read_bytes()
    sections = parse_wasm_sections(wasm_bytes)
    has_import = any(sid == 2 for sid, _ in sections)
    if has_import:
        raise RuntimeError(f"{rel_src}: compiled wasm32 binary unexpectedly has import section")

    ran = False
    if bun_exe:
        js = (
            "const b = await Bun.file(process.argv[1]).arrayBuffer();"
            "const { instance } = await WebAssembly.instantiate(b);"
            "const rc = instance.exports.main();"
            "if (rc !== 0) process.exit(rc || 1);"
        )
        subprocess.run([bun_exe, "-e", js, str(wasm_path)], check=True)
        ran = True
    return len(wasm_bytes), ran


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify wasm32 compilation and execution.")
    parser.add_argument("--no-exec", action="store_true", help="Skip Bun WebAssembly execution.")
    parser.add_argument("targets", nargs="*", help="Optional .goose test paths to verify.")
    args = parser.parse_args()

    for tool in ("goose", "clang", "wasm-ld"):
        if shutil.which(tool) is None:
            print(f"error: required tool `{tool}` not found on PATH", file=sys.stderr)
            return 2

    bun_exe = None if args.no_exec else shutil.which("bun")
    targets = [(t, "2M") for t in args.targets] if args.targets else DEFAULT_TARGETS

    with tempfile.TemporaryDirectory() as td:
        tmp = pathlib.Path(td)
        for rel_src, reserve in targets:
            size_b, ran = compile_and_check_target(rel_src, reserve, tmp, bun_exe)
            mode_str = "linked+executed(bun)" if ran else "linked(wasm-ld)"
            print(f"[wasm32] PASS {rel_src} ({size_b:,d} B, 0 imports, {mode_str})", flush=True)

    print(f"[wasm32] ALL {len(targets)}/{len(targets)} targets verified", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

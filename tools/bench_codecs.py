# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Lemon4ksan

"""Reproducible codec benchmark harness: generates deterministic audio fixtures,
runs `benches/codec_bench` (pure Goose) and single-threaded `ffmpeg` baseline,
and prints a Markdown comparison table."""

from __future__ import annotations

import argparse
import math
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = ROOT / "benches" / "data"

DURATION_SEC = 10.0
BENCH_LOOPS = 10  # 100 seconds of audio decoded per format


def generate_pcm(path: Path, sample_rate: int, channels: int, duration_sec: float) -> None:
    """Synthesizes deterministic musical chords + percussive transients (f32le)."""
    n_frames = int(sample_rate * duration_sec)
    buf = bytearray(n_frames * channels * 4)
    pack_into = struct.pack_into
    two_pi = 2.0 * math.pi
    inv_sr = 1.0 / sample_rate

    # Precompute 4-chord progression + 2 Hz beat envelope so encoders exercise
    # long blocks, short transient blocks, MS stereo, and dynamic codebooks.
    freqs_l = (220.0, 277.18, 329.63, 440.0)
    freqs_r = (220.0, 329.63, 440.0, 659.25)

    offset = 0
    for i in range(n_frames):
        t = i * inv_sr
        chord = int(t * 2.0) & 3
        beat_pos = (t * 2.0) % 1.0
        env = math.exp(-beat_pos * 4.5)
        click = 0.65 * math.exp(-beat_pos * 180.0) if beat_pos < 0.02 else 0.0

        fl = freqs_l[chord]
        fr = freqs_r[chord]
        l_val = (
            env
            * (
                0.35 * math.sin(two_pi * fl * t)
                + 0.20 * math.sin(two_pi * fl * 2.0 * t)
                + 0.12 * math.sin(two_pi * fl * 3.0 * t)
            )
            + click
        )
        r_val = (
            env
            * (
                0.35 * math.sin(two_pi * fr * t + 0.3)
                + 0.18 * math.cos(two_pi * fr * 2.0 * t)
                + 0.10 * math.sin(two_pi * fr * 4.0 * t)
            )
            - 0.8 * click
        )

        l_val = max(-0.98, min(0.98, l_val))
        r_val = max(-0.98, min(0.98, r_val))
        if channels == 1:
            pack_into("<f", buf, offset, 0.5 * (l_val + r_val))
            offset += 4
        else:
            pack_into("<ff", buf, offset, l_val, r_val)
            offset += 8

    path.write_bytes(buf)


def run_ffmpeg(args: list[str]) -> None:
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", *args], check=True)


def generate_fixtures() -> dict[str, Path]:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    raw44 = DATA_DIR / "src_44100_stereo.f32"
    raw48_st = DATA_DIR / "src_48000_stereo.f32"
    raw48_mo = DATA_DIR / "src_48000_mono.f32"

    if not raw44.exists():
        print(f"Generating deterministic {DURATION_SEC:.0f}s benchmark audio fixtures...")
        generate_pcm(raw44, 44100, 2, DURATION_SEC)
        generate_pcm(raw48_st, 48000, 2, DURATION_SEC)
        generate_pcm(raw48_mo, 48000, 1, DURATION_SEC)

    targets: list[tuple[str, Path, list[str]]] = [
        (
            "wav_i16",
            DATA_DIR / "bench_wav_i16.wav",
            ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s16le"],
        ),
        (
            "wav_f32",
            DATA_DIR / "bench_wav_f32.wav",
            ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_f32le"],
        ),
        (
            "flac",
            DATA_DIR / "bench_flac.flac",
            [
                "-f",
                "f32le",
                "-ar",
                "44100",
                "-ac",
                "2",
                "-i",
                str(raw44),
                "-c:a",
                "flac",
                "-sample_fmt",
                "s16",
            ],
        ),
        (
            "mp3_128k",
            DATA_DIR / "bench_mp3_128k.mp3",
            [
                "-f",
                "f32le",
                "-ar",
                "44100",
                "-ac",
                "2",
                "-i",
                str(raw44),
                "-c:a",
                "libmp3lame",
                "-b:a",
                "128k",
                "-write_xing",
                "0",
                "-id3v2_version",
                "0",
            ],
        ),
        (
            "ogg_flac",
            DATA_DIR / "bench_ogg_flac.oga",
            [
                "-f",
                "f32le",
                "-ar",
                "44100",
                "-ac",
                "2",
                "-i",
                str(raw44),
                "-c:a",
                "flac",
                "-sample_fmt",
                "s16",
                "-f",
                "ogg",
            ],
        ),
        (
            "ogg_vorbis",
            DATA_DIR / "bench_ogg_vorbis.ogg",
            [
                "-f",
                "f32le",
                "-ar",
                "44100",
                "-ac",
                "2",
                "-i",
                str(raw44),
                "-c:a",
                "libvorbis",
                "-q:a",
                "5",
            ],
        ),
        (
            "ogg_opus_celt",
            DATA_DIR / "bench_ogg_opus_celt.opus",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "2",
                "-i",
                str(raw48_st),
                "-c:a",
                "libopus",
                "-b:a",
                "128k",
                "-application",
                "audio",
            ],
        ),
        (
            "ogg_opus_silk",
            DATA_DIR / "bench_ogg_opus_silk.opus",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "1",
                "-i",
                str(raw48_mo),
                "-c:a",
                "libopus",
                "-b:a",
                "10k",
                "-application",
                "voip",
            ],
        ),
    ]

    files: dict[str, Path] = {}
    for key, out_path, args in targets:
        if not out_path.exists():
            run_ffmpeg([*args, str(out_path)])
        files[key] = out_path
    return files


def bench_ffmpeg_single_thread(path: Path, loops: int = BENCH_LOOPS) -> float:
    """Returns wall-clock seconds to decode `loops` copies of `path` with 1-thread ffmpeg."""
    # Warm up page cache once.
    subprocess.run(
        ["ffmpeg", "-v", "error", "-threads", "1", "-i", str(path), "-f", "null", "-"],
        check=True,
    )
    t0 = time.perf_counter()
    subprocess.run(
        [
            "ffmpeg",
            "-v",
            "error",
            "-threads",
            "1",
            "-stream_loop",
            str(loops - 1),
            "-i",
            str(path),
            "-f",
            "null",
            "-",
        ],
        check=True,
    )
    return time.perf_counter() - t0


def parse_goose_bench_output(stdout: str) -> dict[str, tuple[float, float, float]]:
    """Parses `BENCH <name> <audio_sec> <elapsed_ms> <msamples_per_sec>` lines."""
    results: dict[str, tuple[float, float, float]] = {}
    for line in stdout.splitlines():
        parts = line.strip().split()
        if len(parts) >= 5 and parts[0] == "BENCH":
            name = parts[1]
            audio_sec = float(parts[2])
            elapsed_ms = float(parts[3])
            msamp_s = float(parts[4])
            results[name] = (audio_sec, elapsed_ms, msamp_s)
    return results


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Generate fixtures and run kometa_codec benchmarks."
    )
    parser.add_argument(
        "--fixtures-only", action="store_true", help="Only generate benches/data/ fixtures."
    )
    parser.add_argument(
        "--bench-bin", type=str, default="", help="Path to compiled codec_bench executable."
    )
    parser.add_argument(
        "--loops", type=int, default=BENCH_LOOPS, help="Decode repetitions per format."
    )
    args = parser.parse_args()

    if shutil.which("ffmpeg") is None:
        print(
            "error: ffmpeg is required on PATH to generate benchmark audio fixtures",
            file=sys.stderr,
        )
        return 1

    files = generate_fixtures()
    for k, p in files.items():
        print(f"  fixture {k:14s}: {p.stat().st_size:>9,d} bytes")

    if args.fixtures_only:
        return 0

    bench_bin = Path(args.bench_bin) if args.bench_bin else (ROOT / "benches" / "codec_bench.exe")
    if not bench_bin.exists():
        print(f"error: compiled benchmark binary not found at {bench_bin}", file=sys.stderr)
        return 1

    proc = subprocess.run(
        [str(bench_bin), str(DATA_DIR), str(args.loops)],
        capture_output=True,
        text=True,
        check=True,
    )
    goose_res = parse_goose_bench_output(proc.stdout)

    print("\n| Format | kometa_codec (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg |")
    print("| :--- | ---: | ---: | ---: | ---: |")
    for key, path in files.items():
        if key not in goose_res:
            continue
        audio_sec, elapsed_ms, msamp_s = goose_res[key]
        goose_xrt = audio_sec / max(elapsed_ms / 1000.0, 1e-9)
        ff_sec = bench_ffmpeg_single_thread(path, args.loops)
        ff_xrt = audio_sec / max(ff_sec, 1e-9)
        ratio = (goose_xrt / ff_xrt) * 100.0 if ff_xrt > 0 else 0.0
        print(
            f"| `{key}` | {goose_xrt:,.1f}x RT | {msamp_s:,.2f} MS/s | {ff_xrt:,.1f}x RT | {ratio:,.1f}% |"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

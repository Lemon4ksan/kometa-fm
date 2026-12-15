# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Lemon4ksan

"""Reproducible codec benchmark harness: generates deterministic audio fixtures,
runs `benches/codec_bench` (pure Goose) and single-threaded `ffmpeg` baseline,
and prints a Markdown comparison table."""

from __future__ import annotations

import argparse
import math
import os
import re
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
        elif channels == 2:
            pack_into("<ff", buf, offset, l_val, r_val)
            offset += 8
        else:
            c_val = 0.5 * (l_val + r_val)
            lfe_val = 0.25 * math.sin(two_pi * 60.0 * t) * env
            ls_val = 0.7 * l_val
            rs_val = 0.7 * r_val
            pack_into("<ffffff", buf, offset, l_val, r_val, c_val, lfe_val, ls_val, rs_val)
            offset += 24

    path.write_bytes(buf)


def run_ffmpeg(args: list[str]) -> None:
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", *args], check=True)


def generate_fixtures() -> dict[str, Path]:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    raw44 = DATA_DIR / "src_44100_stereo.f32"
    raw48_st = DATA_DIR / "src_48000_stereo.f32"
    raw48_mo = DATA_DIR / "src_48000_mono.f32"
    raw48_51 = DATA_DIR / "src_48000_51.f32"

    if not raw44.exists():
        print(f"Generating deterministic {DURATION_SEC:.0f}s benchmark audio fixtures...")
        generate_pcm(raw44, 44100, 2, DURATION_SEC)
    if not raw48_st.exists():
        generate_pcm(raw48_st, 48000, 2, DURATION_SEC)
    if not raw48_mo.exists():
        generate_pcm(raw48_mo, 48000, 1, DURATION_SEC)
    if not raw48_51.exists():
        generate_pcm(raw48_51, 48000, 6, DURATION_SEC)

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
        (
            "aac_adts_128k",
            DATA_DIR / "bench_aac_adts_128k.aac",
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
                "aac",
                "-b:a",
                "128k",
                "-f",
                "adts",
            ],
        ),
        (
            "aac_adts_51",
            DATA_DIR / "bench_aac_adts_51.aac",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "6",
                "-i",
                str(raw48_51),
                "-c:a",
                "aac",
                "-b:a",
                "320k",
                "-f",
                "adts",
            ],
        ),
        (
            "mp4_aac_lc",
            DATA_DIR / "bench_mp4_aac_lc.m4a",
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
                "aac",
                "-b:a",
                "128k",
                "-movflags",
                "+faststart",
                "-f",
                "mp4",
            ],
        ),
        (
            "mp4_opus",
            DATA_DIR / "bench_mp4_opus.mp4",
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
                "-movflags",
                "+faststart",
                "-f",
                "mp4",
            ],
        ),
        (
            "mp4_flac",
            DATA_DIR / "bench_mp4_flac.mp4",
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
                "-strict",
                "experimental",
                "-movflags",
                "+faststart",
                "-f",
                "mp4",
            ],
        ),
        (
            "webm_opus",
            DATA_DIR / "bench_webm_opus.webm",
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
                "-f",
                "webm",
            ],
        ),
        (
            "webm_vorbis",
            DATA_DIR / "bench_webm_vorbis.webm",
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
                "-f",
                "webm",
            ],
        ),
        (
            "wav_ms_adpcm",
            DATA_DIR / "bench_wav_ms_adpcm.wav",
            ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "adpcm_ms"],
        ),
        (
            "wav_ima_adpcm",
            DATA_DIR / "bench_wav_ima_adpcm.wav",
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
                "adpcm_ima_wav",
            ],
        ),
        (
            "aiff_i16",
            DATA_DIR / "bench_aiff_i16.aiff",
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
                "pcm_s16be",
                "-f",
                "aiff",
            ],
        ),
        (
            "mp4_alac",
            DATA_DIR / "bench_mp4_alac.mp4",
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
                "alac",
                "-movflags",
                "+faststart",
                "-f",
                "mp4",
            ],
        ),
        (
            "ac3",
            DATA_DIR / "bench_ac3.ac3",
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
                "ac3",
                "-b:a",
                "192k",
                "-f",
                "ac3",
            ],
        ),
        (
            "eac3",
            DATA_DIR / "bench_eac3.eac3",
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
                "eac3",
                "-b:a",
                "192k",
                "-f",
                "eac3",
            ],
        ),
        (
            "wavpack",
            DATA_DIR / "bench_wavpack.wv",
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
                "wavpack",
                "-f",
                "wv",
            ],
        ),
        (
            "wma_v2",
            DATA_DIR / "bench_wma_v2.wma",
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
                "wmav2",
                "-b:a",
                "128k",
                "-f",
                "asf",
            ],
        ),
        (
            "wma_v1",
            DATA_DIR / "bench_wma_v1.wma",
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
                "wmav1",
                "-b:a",
                "128k",
                "-f",
                "asf",
            ],
        ),
        (
            "flac_51",
            DATA_DIR / "bench_flac_51.flac",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "6",
                "-i",
                str(raw48_51),
                "-c:a",
                "flac",
                "-sample_fmt",
                "s16",
            ],
        ),
        (
            "ogg_vorbis_51",
            DATA_DIR / "bench_ogg_vorbis_51.ogg",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "6",
                "-i",
                str(raw48_51),
                "-c:a",
                "libvorbis",
                "-q:a",
                "5",
            ],
        ),
        (
            "ogg_opus_51",
            DATA_DIR / "bench_ogg_opus_51.opus",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "6",
                "-i",
                str(raw48_51),
                "-c:a",
                "libopus",
                "-b:a",
                "256k",
                "-application",
                "audio",
            ],
        ),
        (
            "ac3_51",
            DATA_DIR / "bench_ac3_51.ac3",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "6",
                "-i",
                str(raw48_51),
                "-c:a",
                "ac3",
                "-b:a",
                "448k",
                "-f",
                "ac3",
            ],
        ),
        (
            "eac3_51",
            DATA_DIR / "bench_eac3_51.eac3",
            [
                "-f",
                "f32le",
                "-ar",
                "48000",
                "-ac",
                "6",
                "-i",
                str(raw48_51),
                "-c:a",
                "eac3",
                "-b:a",
                "448k",
                "-f",
                "eac3",
            ],
        ),
    ]

    files: dict[str, Path] = {}
    for key, out_path, args in targets:
        if not out_path.exists():
            run_ffmpeg([*args, str(out_path)])
        files[key] = out_path
    dsf_path = DATA_DIR / "bench_dsd_dsf.dsf"
    if not dsf_path.exists():
        _write_dsf(dsf_path, 2_822_400, 28_224)
    files["dsd_dsf"] = dsf_path

    dsf128_path = DATA_DIR / "bench_dsd128_dsf.dsf"
    if not dsf128_path.exists():
        _write_dsf(dsf128_path, 5_644_800, 56_448)
    files["dsd128_dsf"] = dsf128_path

    dff_path = DATA_DIR / "bench_dsd_dff.dff"
    if not dff_path.exists():
        _write_dff(dff_path, 2_822_400, 28_224)
    files["dsd_dff"] = dff_path

    files["pipeline_mp4_aac"] = files["mp4_aac_lc"]

    short_specs = [
        ("ape", DATA_DIR / "bench_ape.ape", "tests/codec_ape_test.goose", "VEC_LARGE_BYTES"),
        ("mpc_sv8", DATA_DIR / "bench_mpc_sv8.mpc", "tests/codec_mpc_test.goose", "MPC_SV8_MONO"),
        ("he_aac_sbr", DATA_DIR / "bench_he_aac_sbr.aac", "tests/codec_aac_test.goose", "SBR_ST_CRC_ADTS"),
        ("wma_pro", DATA_DIR / "bench_wma_pro.asf", "tests/codec_asf_wma_test.goose", "WMA_PRO_ASF"),
        ("wma_lossless", DATA_DIR / "bench_wma_lossless.asf", "tests/codec_asf_wma_test.goose", "WMA_LL_2F_ASF"),
    ]
    for key, out_p, test_rel, const_name in short_specs:
        if not out_p.exists():
            t = (ROOT / test_rel).read_text(encoding="utf-8")
            m = re.search(rf"const\s+{re.escape(const_name)}\s*:[^=]+=\s*\[(.*?)\];", t, re.S)
            if m:
                out_p.write_bytes(bytes(int(x, 0) for x in re.findall(r"0x[0-9a-fA-F]+|\d+", m.group(1))))
        if out_p.exists():
            files[key] = out_p

    return files


def _generate_dsd_bytes(sr_dsd: int, tile_bits: int, msb_first: bool) -> tuple[int, bytes]:
    """Synthesizes `DURATION_SEC` mono DSD bitstream via tiled 10ms 1st-order delta-sigma tile."""
    total_samples = int(sr_dsd * DURATION_SEC)
    tile_bytes = bytearray(tile_bits // 8)
    err = 0.0
    for i in range(tile_bits):
        x = 0.4 * math.sin(2.0 * math.pi * 200.0 * (i / sr_dsd))
        bit = 1 if (x + err) >= 0.0 else 0
        err += x - (1.0 if bit else -1.0)
        if bit:
            shift = (7 - (i % 8)) if msb_first else (i % 8)
            tile_bytes[i // 8] |= 1 << shift
    raw_dsd = (bytes(tile_bytes) * ((total_samples // tile_bits) + 1))[: (total_samples // 8)]
    return total_samples, raw_dsd


def _write_dsf(path: Path, sr_dsd: int, tile_bits: int) -> None:
    total_samples, raw_dsd = _generate_dsd_bytes(sr_dsd, tile_bits, msb_first=False)
    blk_sz = 4096
    padded_len = ((len(raw_dsd) + blk_sz - 1) // blk_sz) * blk_sz
    data_body = raw_dsd + (b"\x69" * (padded_len - len(raw_dsd)))
    data_hdr = b"data" + struct.pack("<Q", 12 + len(data_body))
    fmt_chunk = (
        b"fmt "
        + struct.pack("<QIIIIIIQI", 52, 1, 0, 1, 1, sr_dsd, 1, total_samples, blk_sz)
        + b"\x00\x00\x00\x00"
    )
    file_sz = 28 + len(fmt_chunk) + len(data_hdr) + len(data_body)
    dsd_hdr = b"DSD " + struct.pack("<QQQ", 28, file_sz, 0)
    path.write_bytes(dsd_hdr + fmt_chunk + data_hdr + data_body)


def _write_dff(path: Path, sr_dsd: int, tile_bits: int) -> None:
    _, raw_dsd = _generate_dsd_bytes(sr_dsd, tile_bits, msb_first=True)
    fver_chunk = b"FVER" + struct.pack(">Q", 4) + b"\x01\x05\x00\x00"
    fs_chunk = b"FS  " + struct.pack(">QI", 4, sr_dsd)
    chnl_chunk = b"CHNL" + struct.pack(">QH", 6, 1) + b"SLFT"
    cmpr_chunk = b"CMPR" + struct.pack(">Q", 19) + b"DSD \x0enot compressed\x00"
    prop_body = b"SND " + fs_chunk + chnl_chunk + cmpr_chunk
    prop_chunk = b"PROP" + struct.pack(">Q", len(prop_body)) + prop_body
    pad = b"\x00" if (len(raw_dsd) & 1) else b""
    dsd_chunk = b"DSD " + struct.pack(">Q", len(raw_dsd)) + raw_dsd + pad
    frm8_body = b"DSD " + fver_chunk + prop_chunk + dsd_chunk
    path.write_bytes(b"FRM8" + struct.pack(">Q", len(frm8_body)) + frm8_body)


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


def parse_goose_bench_output(
    stdout: str,
) -> tuple[dict[str, tuple[float, float, float]], dict[str, tuple[float, float, float]]]:
    """Parses `BENCH` and `DSP_BENCH` metric lines from `codec_bench` stdout."""
    codec_results: dict[str, tuple[float, float, float]] = {}
    dsp_results: dict[str, tuple[float, float, float]] = {}
    for line in stdout.splitlines():
        parts = line.strip().split()
        if len(parts) >= 5 and parts[0] == "BENCH":
            codec_results[parts[1]] = (float(parts[2]), float(parts[3]), float(parts[4]))
        elif len(parts) >= 5 and parts[0] == "DSP_BENCH":
            dsp_results[parts[1]] = (float(parts[2]), float(parts[3]), float(parts[4]))
    return codec_results, dsp_results


def build_bench_binary(bench_bin: Path) -> None:
    """Builds `benches/codec_bench.goose` with `clutch` (falling back to `goose build`)."""
    bench_bin.parent.mkdir(parents=True, exist_ok=True)
    src = ROOT / "benches" / "codec_bench.goose"
    env = os.environ.copy()
    noavx = ROOT / "tools" / "gcc_noavx.cmd"
    if os.name == "nt" and noavx.exists() and "GOOSE_CC" not in env:
        env["GOOSE_CC"] = str(noavx)
    builder = shutil.which("clutch")
    cmd = (
        [builder, "build", "-O2", "-o", str(bench_bin), str(src)]
        if builder
        else ["goose", "build", str(src), "-O2", "-o", str(bench_bin)]
    )
    print(f"[build] {' '.join(cmd)}")
    subprocess.run(cmd, cwd=ROOT, env=env, check=True)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Generate fixtures and run kometa codec/container/DSP benchmarks."
    )
    parser.add_argument(
        "--fixtures-only", action="store_true", help="Only generate benches/data/ fixtures."
    )
    parser.add_argument(
        "--build", action="store_true", help="Build benches/codec_bench.exe before running."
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
        print(f"  fixture {k:16s}: {p.stat().st_size:>9,d} bytes")

    if args.fixtures_only:
        return 0

    bench_bin = Path(args.bench_bin) if args.bench_bin else (ROOT / "benches" / "codec_bench.exe")
    if args.build or not bench_bin.exists():
        build_bench_binary(bench_bin)

    proc = subprocess.run(
        [str(bench_bin), str(DATA_DIR), str(args.loops)],
        capture_output=True,
        text=True,
        check=True,
    )
    goose_res, dsp_res = parse_goose_bench_output(proc.stdout)

    print("\n### Decode & Container Throughput\n")
    print("| Format | kometa (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg |")
    print("| :--- | ---: | ---: | ---: | ---: |")
    ff_cache: dict[tuple[Path, int], float] = {}
    short_keys = {"ape", "mpc_sv8", "he_aac_sbr", "wma_pro", "wma_lossless"}
    for key, path in files.items():
        if key not in goose_res:
            continue
        audio_sec, elapsed_ms, msamp_s = goose_res[key]
        goose_xrt = audio_sec / max(elapsed_ms / 1000.0, 1e-9)
        key_loops = args.loops * 200 if key in short_keys else args.loops
        ck = (path, key_loops)
        if ck not in ff_cache:
            ff_cache[ck] = bench_ffmpeg_single_thread(path, key_loops)
        ff_sec = ff_cache[ck]
        ff_xrt = audio_sec / max(ff_sec, 1e-9)
        ratio = (goose_xrt / ff_xrt) * 100.0 if ff_xrt > 0 else 0.0
        print(
            f"| `{key}` | {goose_xrt:,.1f}x RT | {msamp_s:,.2f} MS/s | {ff_xrt:,.1f}x RT | {ratio:,.1f}% |"
        )

    if dsp_res:
        print("\n### DSP & Spectral Analysis Throughput\n")
        print("| Kernel | Audio (s) | Elapsed (ms) | kometa_dsp (x RT) | Throughput |")
        print("| :--- | ---: | ---: | ---: | ---: |")
        for name, (audio_sec, elapsed_ms, msamp_s) in dsp_res.items():
            xrt = audio_sec / max(elapsed_ms / 1000.0, 1e-9)
            print(
                f"| `{name}` | {audio_sec:,.1f} | {elapsed_ms:,.2f} | {xrt:,.1f}x RT | {msamp_s:,.2f} MS/s |"
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

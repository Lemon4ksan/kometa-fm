# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Lemon4ksan

"""Differential conformance oracle comparing pure-Goose `kometa` / `kometa_codec`
decoders, demuxers (MP4/fMP4/WebM), `AudioStreamPipeline`, downmix, and seek logic
against reference `ffmpeg` PCM output."""

from __future__ import annotations

import argparse
import dataclasses
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
ORACLE_DIR = ROOT / "benches" / "data" / "oracle"
BIN_RELEASE = ROOT / "bin" / ("diff_oracle_runner.exe" if os.name == "nt" else "diff_oracle_runner")
BIN_DEBUG = ROOT / "bin" / ("diff_oracle_runner_debug.exe" if os.name == "nt" else "diff_oracle_runner_debug")
DURATION_SEC = 2.0


@dataclasses.dataclass
class CaseSpec:
    name: str
    fixture: Path
    mode: str
    kind: str  # "lossless" | "lossy" | "sbr" | "seek" | "downmix"
    chunk_bytes: int = 257
    seek_ms: int = 0
    ffmpeg_ac: int = 0  # override channels passed to ffmpeg (e.g. downmix=2)
    channel_perm: tuple[int, ...] | None = None
    ffmpeg_ar: int = 0  # override output sample rate passed to ffmpeg (e.g. DSD 88200 Hz)


def parse_goose_int_const(test_file: Path, const_name: str) -> list[int]:
    text = test_file.read_text(encoding="utf-8")
    pattern = rf"const\s+{re.escape(const_name)}\s*:[^=]+=\s*\[(.*?)\];"
    m = re.search(pattern, text, re.DOTALL)
    if not m:
        raise RuntimeError(f"Could not find {const_name} in {test_file}")
    return [int(tok, 0) for tok in re.findall(r"0x[0-9a-fA-F]+|\d+", m.group(1))]


def parse_goose_byte_const(test_file: Path, const_name: str) -> bytes:
    return bytes(parse_goose_int_const(test_file, const_name))


def ebml_vint(val: int) -> bytes:
    if val < 0x7F:
        return bytes([0x80 | val])
    if val < 0x3FFF:
        return struct.pack(">H", 0x4000 | val)
    if val < 0x1FFFFF:
        b = struct.pack(">I", val)[1:]
        return bytes([0x20 | b[0], b[1], b[2]])
    return struct.pack(">I", 0x10000000 | val)


def ebml_elem(eid: int, data: bytes) -> bytes:
    if eid <= 0xFF:
        hdr = bytes([eid])
    elif eid <= 0xFFFF:
        hdr = struct.pack(">H", eid)
    elif eid <= 0xFFFFFF:
        hdr = struct.pack(">I", eid)[1:]
    else:
        hdr = struct.pack(">I", eid)
    return hdr + ebml_vint(len(data)) + data


def ebml_uint(eid: int, val: int) -> bytes:
    if val <= 0xFF:
        b = bytes([val])
    elif val <= 0xFFFF:
        b = struct.pack(">H", val)
    elif val <= 0xFFFFFFFF:
        b = struct.pack(">I", val)
    else:
        b = struct.pack(">Q", val)
    return ebml_elem(eid, b)


def build_minimal_mkv(
    codec_id: str,
    sample_rate: float,
    channels: int,
    frames: list[bytes],
    dur_ms: int,
    codec_private: bytes = b"",
    strip_prefix: bytes = b"",
) -> bytes:
    """Builds a minimal single-track Matroska file for oracle conformance checks."""
    ebml_hdr = ebml_elem(
        0x1A45DFA3,
        b"".join([
            ebml_uint(0x4286, 1),
            ebml_uint(0x42F7, 1),
            ebml_uint(0x42F2, 4),
            ebml_uint(0x42F3, 8),
            ebml_elem(0x4282, b"matroska"),
            ebml_uint(0x4287, 4),
            ebml_uint(0x4285, 2),
        ]),
    )
    info = ebml_elem(0x1549A966, ebml_uint(0x2AD7B1, 1_000_000))
    aud = ebml_elem(0xE1, ebml_elem(0xB5, struct.pack(">d", sample_rate)) + ebml_uint(0x9F, channels))
    te_parts = [
        ebml_uint(0xD7, 1),
        ebml_uint(0x83, 2),
        ebml_elem(0x86, codec_id.encode("ascii")),
        aud,
    ]
    if codec_private:
        te_parts.append(ebml_elem(0x63A2, codec_private))
    if strip_prefix:
        cc = ebml_elem(0x5034, ebml_uint(0x4254, 3) + ebml_elem(0x4255, strip_prefix))
        ce = ebml_elem(
            0x6240,
            ebml_uint(0x5031, 0) + ebml_uint(0x5032, 1) + ebml_uint(0x5033, 0) + cc,
        )
        te_parts.append(ebml_elem(0x6D80, ce))
    tracks = ebml_elem(0x1654AE6B, ebml_elem(0xAE, b"".join(te_parts)))
    cl_parts = [ebml_uint(0xE7, 0)]
    for idx, fr in enumerate(frames):
        payload = fr[len(strip_prefix) :] if strip_prefix and fr.startswith(strip_prefix) else fr
        blk = b"\x81" + struct.pack(">h", idx * dur_ms) + b"\x80" + payload
        cl_parts.append(ebml_elem(0xA3, blk))
    cluster = ebml_elem(0x1F43B675, b"".join(cl_parts))
    return ebml_hdr + ebml_elem(0x18538067, info + tracks + cluster)


def generate_pcm_stereo_or_mono(path: Path, sample_rate: int, channels: int, duration_sec: float) -> None:
    n_frames = int(sample_rate * duration_sec)
    t = np.arange(n_frames, dtype=np.float64) / float(sample_rate)
    two_pi = 2.0 * math.pi
    chords_l = np.array([220.0, 277.18, 329.63, 440.0])
    chords_r = np.array([220.0, 329.63, 440.0, 659.25])
    chord_idx = (np.floor(t * 2.0).astype(np.int64)) & 3
    beat_pos = (t * 2.0) % 1.0
    env = np.exp(-beat_pos * 4.0)
    click = np.where(beat_pos < 0.02, 0.55 * np.exp(-beat_pos * 180.0), 0.0)
    fl = chords_l[chord_idx]
    fr = chords_r[chord_idx]

    left = env * (0.35 * np.sin(two_pi * fl * t) + 0.18 * np.sin(two_pi * 2.0 * fl * t)) + click
    right = env * (0.35 * np.sin(two_pi * fr * t + 0.3) + 0.16 * np.cos(two_pi * 2.0 * fr * t)) - 0.75 * click

    left = np.clip(left, -0.95, 0.95)
    right = np.clip(right, -0.95, 0.95)
    if channels == 1:
        pcm = (0.5 * (left + right)).astype("<f4")
    else:
        pcm = np.column_stack([left, right]).astype("<f4")
    path.write_bytes(pcm.tobytes())


def generate_pcm_51(path: Path, sample_rate: int, duration_sec: float) -> None:
    """Generates 6 independent channels (FL, FR, FC, LFE, BL, BR) so layout swaps show up."""
    n_frames = int(sample_rate * duration_sec)
    t = np.arange(n_frames, dtype=np.float64) / float(sample_rate)
    two_pi = 2.0 * math.pi
    env = 0.5 + 0.5 * np.sin(two_pi * 1.5 * t)
    fl = 0.45 * env * np.sin(two_pi * 220.0 * t)
    fr = 0.45 * env * np.sin(two_pi * 330.0 * t + 0.4)
    fc = 0.40 * np.cos(two_pi * 440.0 * t) * np.exp(-((t * 2.0) % 1.0) * 3.0)
    lfe = 0.35 * np.sin(two_pi * 55.0 * t)
    bl = 0.30 * np.sin(two_pi * 587.33 * t + 0.8)
    br = 0.30 * np.sin(two_pi * 783.99 * t + 1.2)
    pcm = np.column_stack([fl, fr, fc, lfe, bl, br]).astype("<f4")
    path.write_bytes(pcm.tobytes())


def run_ffmpeg(args: list[str]) -> None:
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", *args], check=True)


def ffmpeg_encoders() -> str:
    res = subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True, check=True)
    return res.stdout


def decode_with_ffmpeg(path: Path, ac: int = 0, ar: int = 0) -> tuple[np.ndarray, int, int]:
    probe = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "a:0",
            "-show_entries",
            "stream=sample_rate,channels",
            "-of",
            "default=noprint_wrappers=1:nokey=1",
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    lines = [ln.strip() for ln in probe.stdout.splitlines() if ln.strip()]
    sr = ar if ar > 0 else int(lines[0])
    ch = ac if ac > 0 else int(lines[1])
    cmd = ["ffmpeg", "-v", "error", "-i", str(path)]
    if ac > 0:
        cmd.extend(["-ac", str(ac)])
    if ar > 0:
        cmd.extend(["-ar", str(ar)])
    cmd.extend(["-f", "f32le", "-acodec", "pcm_f32le", "-"])
    proc = subprocess.run(cmd, capture_output=True, check=True)
    samples = np.frombuffer(proc.stdout, dtype="<f4").astype(np.float64)
    n_frames = len(samples) // ch
    return samples[: n_frames * ch].reshape(n_frames, ch), sr, ch


def build_runner(debug: bool) -> Path:
    out_bin = BIN_DEBUG if debug else BIN_RELEASE
    out_bin.parent.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    if os.name == "nt":
        cmd_wrapper = ROOT / "tools" / "gcc_noavx.cmd"
        if cmd_wrapper.exists():
            env["GOOSE_CC"] = str(cmd_wrapper)
    flags = ["-O0", "--debug"] if debug else ["-O2"]
    rel_out = out_bin.relative_to(ROOT).as_posix()
    cmd = ["goose", "build", *flags, "-o", rel_out, "tools/diff_oracle_runner.goose"]
    print(f"[build] {' '.join(cmd)}", flush=True)
    subprocess.run(cmd, cwd=ROOT, env=env, check=True)
    return out_bin


def build_fixtures_and_cases(include_sbr_51: bool = True) -> list[CaseSpec]:
    ORACLE_DIR.mkdir(parents=True, exist_ok=True)
    raw44 = ORACLE_DIR / "src_44100_st.f32"
    raw48 = ORACLE_DIR / "src_48000_st.f32"
    raw48_mo = ORACLE_DIR / "src_48000_mo.f32"
    raw48_51 = ORACLE_DIR / "src_48000_51.f32"
    raw22 = ORACLE_DIR / "src_22050_st.f32"
    raw11 = ORACLE_DIR / "src_11025_st.f32"

    generate_pcm_stereo_or_mono(raw44, 44100, 2, DURATION_SEC)
    generate_pcm_stereo_or_mono(raw48, 48000, 2, DURATION_SEC)
    generate_pcm_stereo_or_mono(raw48_mo, 48000, 1, DURATION_SEC)
    generate_pcm_51(raw48_51, 48000, DURATION_SEC)
    generate_pcm_stereo_or_mono(raw22, 22050, 2, DURATION_SEC)
    generate_pcm_stereo_or_mono(raw11, 11025, 2, DURATION_SEC)

    raw_defs: list[tuple[str, str, list[str], str, str, int, int, int, tuple[int, ...] | None]] = [
        # (name, filename, ffmpeg_args, mode, kind, chunk_bytes, seek_ms, ac, ff_slice)
        ("wav_i16", "wav_i16.wav", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s16le"], "decoder", "lossless", 257, 0, 0, None),
        ("wav_f32", "wav_f32.wav", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_f32le"], "decoder", "lossless", 257, 0, 0, None),
        ("wav_ms_adpcm", "wav_ms_adpcm.wav", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "adpcm_ms"], "decoder", "lossless", 257, 0, 0, None),
        ("wav_ima_adpcm", "wav_ima_adpcm.wav", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "adpcm_ima_wav"], "decoder", "adpcm", 257, 0, 0, None),
        ("wav_ulaw", "wav_ulaw.wav", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_mulaw"], "decoder", "lossless", 257, 0, 0, None),
        ("wav_alaw", "wav_alaw.wav", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_alaw"], "decoder", "lossless", 257, 0, 0, None),
        ("flac_stereo", "flac_st.flac", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "flac", "-sample_fmt", "s16"], "decoder", "lossless", 257, 0, 0, None),
        ("flac_51", "flac_51.flac", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "flac", "-sample_fmt", "s16"], "decoder", "lossless", 257, 0, 0, None),
        ("mp3_cbr_128k", "mp3_cbr.mp3", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libmp3lame", "-b:a", "128k", "-id3v2_version", "0"], "decoder", "lossy", 257, 0, 0, None),
        ("mp3_vbr_q4", "mp3_vbr.mp3", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libmp3lame", "-q:a", "4", "-id3v2_version", "0"], "decoder", "lossy", 257, 0, 0, None),
        ("mp3_mpeg2", "mp3_mpeg2.mp3", ["-f", "f32le", "-ar", "22050", "-ac", "2", "-i", str(raw22), "-c:a", "libmp3lame", "-b:a", "64k", "-id3v2_version", "0"], "decoder", "lossy", 257, 0, 0, None),
        ("mp3_mpeg25", "mp3_mpeg25.mp3", ["-f", "f32le", "-ar", "11025", "-ac", "2", "-i", str(raw11), "-c:a", "libmp3lame", "-b:a", "32k", "-id3v2_version", "0"], "decoder", "lossy", 257, 0, 0, None),
        ("ogg_flac", "ogg_flac.oga", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "flac", "-sample_fmt", "s16", "-f", "ogg"], "decoder", "lossless", 257, 0, 0, None),
        ("ogg_vorbis_stereo", "ogg_vorbis_st.ogg", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libvorbis", "-q:a", "5"], "decoder", "lossy", 257, 0, 0, None),
        ("ogg_vorbis_51", "ogg_vorbis_51.ogg", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "libvorbis", "-q:a", "5"], "decoder", "lossy", 257, 0, 0, None),
        ("ogg_opus_celt", "ogg_opus_celt.opus", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "libopus", "-b:a", "128k", "-application", "audio"], "decoder", "lossy", 257, 0, 0, None),
        ("ogg_opus_hybrid_36k", "ogg_opus_hybrid_36k.opus", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "libopus", "-application", "voip", "-b:a", "36k"], "decoder", "lossy", 257, 0, 0, None),
        ("ogg_opus_silk", "ogg_opus_silk.opus", ["-f", "f32le", "-ar", "48000", "-ac", "1", "-i", str(raw48_mo), "-c:a", "libopus", "-b:a", "12k", "-application", "voip"], "decoder", "silk", 257, 0, 0, None),
        ("ogg_opus_silk_24k", "ogg_opus_silk_24k.opus", ["-f", "f32le", "-ar", "48000", "-ac", "1", "-i", str(raw48_mo), "-c:a", "libopus", "-b:a", "24k", "-application", "voip"], "decoder", "silk", 257, 0, 0, None),
        ("ogg_opus_51", "ogg_opus_51.opus", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "libopus", "-b:a", "256k"], "decoder", "lossy", 257, 0, 0, None),
        ("aac_lc_adts_st", "aac_st.aac", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "aac", "-b:a", "128k", "-f", "adts"], "decoder", "lossy", 257, 0, 0, None),
        ("aac_lc_adts_51", "aac_51.aac", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "aac", "-b:a", "384k", "-f", "adts"], "decoder", "lossy", 257, 0, 0, None),
        # Streaming containers through AudioStreamPipeline (257-byte chunks)
        ("mp4_aac_lc", "mp4_aac.m4a", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart"], "pipeline", "lossy", 257, 0, 0, None),
        ("mp4_opus", "mp4_opus.mp4", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "libopus", "-b:a", "128k", "-movflags", "+faststart"], "pipeline", "lossy", 257, 0, 0, None),
        ("mp4_flac", "mp4_flac.mp4", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "flac", "-sample_fmt", "s16", "-strict", "-2", "-movflags", "+faststart"], "pipeline", "lossless", 257, 0, 0, None),
        ("mp4_mp3", "mp4_mp3.mp4", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libmp3lame", "-b:a", "128k", "-movflags", "+faststart"], "pipeline", "lossy", 257, 0, 0, None),
        ("fmp4_aac_lc", "fmp4_aac.mp4", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "aac", "-b:a", "128k", "-movflags", "frag_keyframe+empty_moov+default_base_moof"], "pipeline", "lossy", 257, 0, 0, None),
        ("fmp4_opus", "fmp4_opus.mp4", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "libopus", "-b:a", "128k", "-movflags", "frag_keyframe+empty_moov+default_base_moof"], "pipeline", "lossy", 257, 0, 0, None),
        ("webm_opus", "webm_opus.webm", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "libopus", "-b:a", "128k", "-f", "webm"], "pipeline", "lossy", 257, 0, 0, None),
        ("webm_vorbis", "webm_vorbis.webm", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libvorbis", "-q:a", "5", "-f", "webm"], "pipeline", "lossy", 257, 0, 0, None),
        ("webm_flac", "webm_flac.mkv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "flac", "-sample_fmt", "s16", "-f", "matroska"], "pipeline", "lossless", 257, 0, 0, None),
        ("mkv_aac", "mkv_aac.mkv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "aac", "-b:a", "128k", "-f", "matroska"], "pipeline", "lossy", 257, 0, 0, None),
        ("mkv_mp3", "mkv_mp3.mkv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libmp3lame", "-b:a", "128k", "-f", "matroska"], "pipeline", "lossy", 257, 0, 0, None),
        ("mkv_pcm_s16le", "mkv_pcm.mkv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s16le", "-f", "matroska"], "pipeline", "lossless", 257, 0, 0, None),
        ("mkv_opus", "mkv_opus.mkv", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "libopus", "-b:a", "128k", "-f", "matroska"], "pipeline", "lossy", 257, 0, 0, None),
        ("mkv_ms_adpcm", "mkv_ms_adpcm.mkv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "adpcm_ms", "-f", "matroska"], "pipeline", "lossless", 257, 0, 0, None),
        # AIFF / AIFC PCM & ADPCM
        ("aiff_s16be", "aiff_s16be.aiff", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s16be", "-f", "aiff"], "decoder", "lossless", 257, 0, 0, None),
        ("aiff_s24be", "aiff_s24be.aiff", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s24be", "-f", "aiff"], "decoder", "lossless", 257, 0, 0, None),
        ("aiff_51", "aiff_51.aiff", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "pcm_s16be", "-f", "aiff"], "decoder", "lossless", 257, 0, 0, None),
        ("aifc_f32be", "aifc_f32be.aifc", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_f32be", "-f", "aiff"], "decoder", "lossless", 257, 0, 0, None),
        ("aifc_sowt", "aifc_sowt.aifc", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s16le", "-f", "aiff"], "decoder", "lossless", 257, 0, 0, None),
        ("aifc_ima4", "aifc_ima4.aifc", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "adpcm_ima_qt", "-f", "aiff"], "decoder", "lossless", 257, 0, 0, None),
    ]

    encs = ffmpeg_encoders()
    if re.search(r"\balac\b", encs):
        raw_defs.extend([
            ("mp4_alac_16", "mp4_alac_16.m4a", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "alac", "-sample_fmt", "s16p", "-movflags", "+faststart"], "pipeline", "lossless", 257, 0, 0, None),
            ("mp4_alac_24", "mp4_alac_24.m4a", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "alac", "-sample_fmt", "s32p", "-movflags", "+faststart"], "pipeline", "lossless", 257, 0, 0, None),
            ("mp4_alac_51", "mp4_alac_51.m4a", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "alac", "-sample_fmt", "s16p", "-movflags", "+faststart"], "pipeline", "lossless", 257, 0, 0, None),
            ("mkv_alac", "mkv_alac.mkv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "alac", "-sample_fmt", "s16p", "-f", "matroska"], "pipeline", "lossless", 257, 0, 0, None),
        ])
    if re.search(r"\bac3\b", encs):
        raw_defs.extend([
            ("ac3_st48", "ac3_st48.ac3", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "ac3", "-b:a", "192k", "-f", "ac3"], "decoder", "lossy", 257, 0, 0, None),
            ("ac3_51", "ac3_51.ac3", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "ac3", "-b:a", "448k", "-f", "ac3"], "decoder", "lossy", 257, 0, 0, None),
            ("mp4_ac3", "mp4_ac3.mp4", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "ac3", "-b:a", "192k", "-movflags", "+faststart"], "pipeline", "lossy", 257, 0, 0, None),
            ("mkv_ac3", "mkv_ac3.mkv", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "ac3", "-b:a", "192k", "-f", "matroska"], "pipeline", "lossy", 257, 0, 0, None),
        ])
    if re.search(r"\beac3\b", encs):
        raw_defs.extend([
            ("eac3_st48", "eac3_st48.eac3", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "eac3", "-b:a", "192k", "-f", "eac3"], "decoder", "lossy", 257, 0, 0, None),
            ("eac3_51", "eac3_51.eac3", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "eac3", "-b:a", "448k", "-f", "eac3"], "decoder", "lossy", 257, 0, 0, None),
            ("mp4_eac3", "mp4_eac3.mp4", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "eac3", "-b:a", "192k", "-movflags", "+faststart"], "pipeline", "lossy", 257, 0, 0, None),
            ("mkv_eac3", "mkv_eac3.mkv", ["-f", "f32le", "-ar", "48000", "-ac", "2", "-i", str(raw48), "-c:a", "eac3", "-b:a", "192k", "-f", "matroska"], "pipeline", "lossy", 257, 0, 0, None),
        ])
    if re.search(r"\bwavpack\b", encs):
        raw_defs.extend([
            ("wavpack_s16", "wavpack_s16.wv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "wavpack", "-sample_fmt", "s16p", "-f", "wv"], "decoder", "lossless", 257, 0, 0, None),
            ("wavpack_f32", "wavpack_f32.wv", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "wavpack", "-sample_fmt", "fltp", "-f", "wv"], "decoder", "lossless", 257, 0, 0, None),
            ("wavpack_51", "wavpack_51.wv", ["-f", "f32le", "-ar", "48000", "-ac", "6", "-i", str(raw48_51), "-c:a", "wavpack", "-sample_fmt", "s16p", "-f", "wv"], "decoder", "lossless", 257, 0, 0, None),
        ])
    if re.search(r"\bwmav1\b", encs):
        raw_defs.append(
            ("asf_wmav1", "asf_wmav1.wma", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "wmav1", "-b:a", "128k", "-f", "asf"], "pipeline", "wma", 257, 0, 0, None),
        )
    if re.search(r"\bwmav2\b", encs):
        raw_defs.append(
            ("asf_wmav2", "asf_wmav2.wma", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "wmav2", "-b:a", "128k", "-f", "asf"], "pipeline", "wma", 257, 0, 0, None),
        )
    raw_defs.extend([
        ("asf_mp3", "asf_mp3.asf", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libmp3lame", "-b:a", "128k", "-f", "asf"], "pipeline", "lossy", 257, 0, 0, None),
        ("asf_pcm_s16le", "asf_pcm.asf", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s16le", "-f", "asf"], "pipeline", "lossless", 257, 0, 0, None),
        ("mov_pcm_s16le", "mov_pcm.mov", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "pcm_s16le", "-f", "mov"], "pipeline", "lossless", 257, 0, 0, None),
        ("mov_ima4", "mov_ima4.mov", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "adpcm_ima_qt", "-f", "mov"], "pipeline", "lossless", 257, 0, 0, None),
        ("mov_ms_adpcm", "mov_ms_adpcm.mov", ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "adpcm_ms", "-f", "mov"], "pipeline", "lossless", 257, 0, 0, None),
    ])

    cases: list[CaseSpec] = []
    paths_by_name: dict[str, Path] = {}
    for name, fname, fargs, mode, kind, cbytes, sms, ac, fperm in raw_defs:
        p = ORACLE_DIR / fname
        if not p.exists():
            run_ffmpeg([*fargs, str(p)])
        paths_by_name[name] = p
        cases.append(CaseSpec(name, p, mode, kind, cbytes, sms, ac, fperm))

    # HE-AAC v1 SBR ADTS (use libfdk_aac if compiled in, plus golden SBR test vectors vs ffmpeg).
    if "libfdk_aac" in encs:
        sbr_p = ORACLE_DIR / "he_aac_sbr_fdk.aac"
        if not sbr_p.exists():
            run_ffmpeg(
                ["-f", "f32le", "-ar", "44100", "-ac", "2", "-i", str(raw44), "-c:a", "libfdk_aac", "-profile:a", "aac_he", "-b:a", "48k", "-f", "adts", str(sbr_p)]
            )
        cases.append(CaseSpec("he_aac_sbr_fdk", sbr_p, "decoder", "sbr"))

    aac_test_path = ROOT / "tests" / "codec_aac_test.goose"
    if aac_test_path.exists():
        sbr_mono = ORACLE_DIR / "sbr_mono_0d.aac"
        sbr_mono.write_bytes(parse_goose_byte_const(aac_test_path, "SBR_MONO_0D_ADTS"))
        # SBR_MONO_0D_ADTS carries a PS flag that ffmpeg expands to stereo `(ch0, ch1)`; compare ch0 directly to mono core+SBR.
        cases.append(CaseSpec("sbr_mono_0d_adts", sbr_mono, "decoder", "sbr", channel_perm=(0,)))

        sbr_st = ORACLE_DIR / "sbr_st_crc.aac"
        sbr_st.write_bytes(parse_goose_byte_const(aac_test_path, "SBR_ST_CRC_ADTS"))
        cases.append(CaseSpec("sbr_st_crc_adts", sbr_st, "decoder", "sbr"))

        if include_sbr_51:
            sbr_51 = ORACLE_DIR / "sbr_51.aac"
            sbr_51.write_bytes(parse_goose_byte_const(aac_test_path, "SBR_51_ADTS"))
            cases.append(CaseSpec("sbr_51_adts", sbr_51, "decoder", "sbr"))

        ps_raw = parse_goose_byte_const(aac_test_path, "PS_10B_RAW")
        ps_lens = parse_goose_int_const(aac_test_path, "PS_10B_LENS")
        ps_frames: list[bytes] = []
        ps_off = 0
        for flen in ps_lens:
            ps_frames.append(ps_raw[ps_off : ps_off + flen])
            ps_off += flen
        ps_mkv = ORACLE_DIR / "ps_10b.mkv"
        ps_mkv.write_bytes(
            build_minimal_mkv(
                "A_AAC",
                24000.0,
                1,
                ps_frames,
                42,
                codec_private=bytes([0xEB, 0x09, 0x88, 0x00]),
            )
        )
        cases.append(CaseSpec("ps_10b_mkv", ps_mkv, "pipeline", "sbr"))

    vorbis_f0_path = ROOT / "tests" / "codec_vorbis_floor0_test.goose"
    if vorbis_f0_path.exists():
        # `FLOOR0_8192_STEREO_OGG` needs libvorbis (ffmpeg built-in vorbis fails on 8192).
        f0_mono = ORACLE_DIR / "vorbis_floor0_mono.ogg"
        f0_mono.write_bytes(parse_goose_byte_const(vorbis_f0_path, "FLOOR0_MONO_OGG"))
        cases.append(CaseSpec("vorbis_floor0", f0_mono, "decoder", "lossy"))

    if "ac3_st48" in paths_by_name:
        ac3_raw = paths_by_name["ac3_st48"].read_bytes()
        if len(ac3_raw) % 768 != 0:
            raise RuntimeError(f"Unexpected ac3_st48 byte length: {len(ac3_raw)}")
        ac3_frames = [ac3_raw[i : i + 768] for i in range(0, len(ac3_raw), 768)]
        stripped_p = ORACLE_DIR / "mkv_ac3_stripped.mkv"
        stripped_p.write_bytes(
            build_minimal_mkv(
                "A_AC3",
                48000.0,
                2,
                ac3_frames,
                32,
                strip_prefix=b"\x0b\x77",
            )
        )
        cases.append(CaseSpec("mkv_ac3_stripped", stripped_p, "pipeline", "lossy"))

    # DSD (.dsf), Musepack (SV7 / SV8), and Monkey's Audio (.ape) golden vectors vs ffmpeg.
    dsd_test_path = ROOT / "tests" / "codec_aiff_dsd_test.goose"
    if dsd_test_path.exists():
        dsf_p = ORACLE_DIR / "dsf_mono.dsf"
        dsf_p.write_bytes(parse_goose_byte_const(dsd_test_path, "DSF_MONO_BYTES"))
        cases.append(CaseSpec("dsf_mono", dsf_p, "decoder", "lossy", ffmpeg_ar=88200))
        cases.append(CaseSpec("pipeline_dsf_mono", dsf_p, "pipeline", "lossy", ffmpeg_ar=88200))

    mpc_test_path = ROOT / "tests" / "codec_mpc_test.goose"
    if mpc_test_path.exists():
        mpc7_p = ORACLE_DIR / "mpc_sv7_main.mpc"
        mpc7_p.write_bytes(parse_goose_byte_const(mpc_test_path, "MPC_SV7_MAIN"))
        mpc8_m = ORACLE_DIR / "mpc_sv8_mono.mpc"
        mpc8_m.write_bytes(parse_goose_byte_const(mpc_test_path, "MPC_SV8_MONO"))
        mpc8_s = ORACLE_DIR / "mpc_sv8_stereo.mpc"
        mpc8_s.write_bytes(parse_goose_byte_const(mpc_test_path, "MPC_SV8_STEREO_MS"))
        cases.append(CaseSpec("mpc_sv7_main", mpc7_p, "decoder", "lossy"))
        cases.append(CaseSpec("mpc_sv8_mono", mpc8_m, "decoder", "lossy"))
        cases.append(CaseSpec("mpc_sv8_stereo", mpc8_s, "decoder", "lossy"))
        cases.append(CaseSpec("pipeline_mpc_sv8_mono", mpc8_m, "pipeline", "lossy"))
        cases.append(CaseSpec("seek_mpc_sv8_mono", mpc8_m, "decoder", "seek", seek_ms=50))

    ape_test_path = ROOT / "tests" / "codec_ape_test.goose"
    if ape_test_path.exists():
        ape_p = ORACLE_DIR / "ape_large.ape"
        ape_p.write_bytes(parse_goose_byte_const(ape_test_path, "VEC_LARGE_BYTES"))
        cases.append(CaseSpec("ape_large", ape_p, "decoder", "lossless"))
        cases.append(CaseSpec("pipeline_ape_large", ape_p, "pipeline", "lossless"))
        cases.append(CaseSpec("seek_ape_large", ape_p, "decoder", "seek", seek_ms=150))

    wma_test_path = ROOT / "tests" / "codec_asf_wma_test.goose"
    if wma_test_path.exists():
        wma_pro_p = ORACLE_DIR / "wma_pro.asf"
        wma_ll16_p = ORACLE_DIR / "wma_lossless_16.asf"
        wma_ll24_p = ORACLE_DIR / "wma_lossless_24.asf"
        wma_ll2f_p = ORACLE_DIR / "wma_lossless_2f.asf"
        wma_pro_p.write_bytes(parse_goose_byte_const(wma_test_path, "WMA_PRO_ASF"))
        wma_ll16_p.write_bytes(parse_goose_byte_const(wma_test_path, "WMA_LL_ASF"))
        wma_ll24_p.write_bytes(parse_goose_byte_const(wma_test_path, "WMA_LL_24_ASF"))
        wma_ll2f_p.write_bytes(parse_goose_byte_const(wma_test_path, "WMA_LL_2F_ASF"))
        cases.append(CaseSpec("asf_wma_pro", wma_pro_p, "pipeline", "wma"))
        cases.append(CaseSpec("asf_wma_lossless_16", wma_ll16_p, "pipeline", "lossless"))
        cases.append(CaseSpec("asf_wma_lossless_24", wma_ll24_p, "pipeline", "lossless"))
        cases.append(CaseSpec("asf_wma_lossless_2f", wma_ll2f_p, "pipeline", "lossless"))

    # Mid-stream seek conformance cases (1000 ms target)
    seek_targets = [
        ("seek_wav_i16", "wav_i16", "decoder"),
        ("seek_wav_ms_adpcm", "wav_ms_adpcm", "decoder"),
        ("seek_wav_ima_adpcm", "wav_ima_adpcm", "decoder"),
        ("seek_aiff_s16be", "aiff_s16be", "decoder"),
        ("seek_flac_st", "flac_stereo", "decoder"),
        ("seek_mp3_cbr", "mp3_cbr_128k", "decoder"),
        ("seek_ogg_vorbis", "ogg_vorbis_stereo", "decoder"),
        ("seek_ogg_opus", "ogg_opus_celt", "decoder"),
        ("seek_mp4_aac", "mp4_aac_lc", "pipeline"),
        ("seek_webm_opus", "webm_opus", "pipeline"),
    ]
    if "mp4_alac_16" in paths_by_name:
        seek_targets.append(("seek_mp4_alac", "mp4_alac_16", "pipeline"))
    if "ac3_st48" in paths_by_name:
        seek_targets.append(("seek_ac3_st48", "ac3_st48", "decoder"))
    if "mkv_ac3" in paths_by_name:
        seek_targets.append(("seek_mkv_ac3", "mkv_ac3", "pipeline"))
    if "eac3_st48" in paths_by_name:
        seek_targets.append(("seek_eac3_st48", "eac3_st48", "decoder"))
    if "wavpack_s16" in paths_by_name:
        seek_targets.append(("seek_wavpack_s16", "wavpack_s16", "decoder"))
    if "asf_wmav2" in paths_by_name:
        seek_targets.append(("seek_asf_wmav2", "asf_wmav2", "pipeline"))
    for cname, src_key, mode in seek_targets:
        cases.append(CaseSpec(cname, paths_by_name[src_key], mode, "seek", chunk_bytes=257, seek_ms=1000))

    # Multi-channel -> stereo ITU downmix cases
    cases.append(CaseSpec("downmix_flac_51", paths_by_name["flac_51"], "pipeline_downmix", "downmix", ffmpeg_ac=2))
    cases.append(CaseSpec("downmix_aac_51", paths_by_name["aac_lc_adts_51"], "pipeline_downmix", "downmix", ffmpeg_ac=2))
    if "mp4_alac_51" in paths_by_name:
        cases.append(CaseSpec("downmix_mp4_alac_51", paths_by_name["mp4_alac_51"], "pipeline_downmix", "downmix", ffmpeg_ac=2))
    if "ac3_51" in paths_by_name:
        cases.append(CaseSpec("downmix_ac3_51", paths_by_name["ac3_51"], "pipeline_downmix", "downmix", ffmpeg_ac=2))
        mkv_ac3_51_p = ORACLE_DIR / "mkv_ac3_51.mkv"
        if not mkv_ac3_51_p.exists():
            run_ffmpeg(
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
                    "matroska",
                    str(mkv_ac3_51_p),
                ]
            )
        cases.append(CaseSpec("downmix_mkv_ac3_51", mkv_ac3_51_p, "pipeline_downmix", "downmix", ffmpeg_ac=2))
    if "eac3_51" in paths_by_name:
        cases.append(CaseSpec("downmix_eac3_51", paths_by_name["eac3_51"], "pipeline_downmix", "downmix", ffmpeg_ac=2))
    if "wavpack_51" in paths_by_name:
        cases.append(CaseSpec("downmix_wavpack_51", paths_by_name["wavpack_51"], "pipeline_downmix", "downmix", ffmpeg_ac=2))

    return cases


def best_lag_align(
    ref: np.ndarray,
    cand: np.ndarray,
    max_lag: int,
    skip_head: int = 0,
) -> tuple[int, float, float, float, float]:
    """Aligns multi-channel `(N, C)` arrays by searching frame lags in `[-max_lag, max_lag]`,
    skipping `skip_head` frames from candidate before computing Pearson correlation, SNR (dB),
    RMS ratio, and max abs difference."""
    c_start = min(skip_head, max(0, len(cand) - 64))
    sub_cand = cand[c_start:]
    if len(sub_cand) < 16 or len(ref) < 16:
        return 0, 0.0, 0.0, 0.0, 999.0

    # Mono energy envelope across channels for fast FFT cross-correlation lag detection.
    r_mono = ref.mean(axis=1)
    c_mono = sub_cand.mean(axis=1)
    n_fft = 1 << math.ceil(math.log2(len(r_mono) + len(c_mono)))
    xc = np.fft.irfft(np.fft.rfft(r_mono, n_fft) * np.conj(np.fft.rfft(c_mono, n_fft)), n_fft)

    best_score = -1e30
    best_lag = 0
    for lag in range(-max_lag, max_lag + 1):
        idx = lag if lag >= 0 else (n_fft + lag)
        r_lo = max(0, lag)
        c_lo = max(0, -lag)
        ov = min(len(ref) - r_lo, len(sub_cand) - c_lo)
        if ov < 64:
            continue
        score = float(xc[idx]) / ov
        if score > best_score:
            best_score = score
            best_lag = lag

    r_lo = max(0, best_lag)
    c_lo = max(0, -best_lag)
    ov = min(len(ref) - r_lo, len(sub_cand) - c_lo)
    a = ref[r_lo : r_lo + ov].reshape(-1)
    b = sub_cand[c_lo : c_lo + ov].reshape(-1)

    norm_a = float(np.linalg.norm(a))
    norm_b = float(np.linalg.norm(b))
    corr = float(np.dot(a, b) / (norm_a * norm_b)) if norm_a > 0 and norm_b > 0 else 0.0
    rms_ratio = (norm_b / norm_a) if norm_a > 0 else 0.0
    diff = a - b
    max_abs = float(np.max(np.abs(diff))) if len(diff) else 0.0
    noise_e = float(np.dot(diff, diff))
    sig_e = float(np.dot(a, a))
    if noise_e <= 1e-24:
        snr_db = 140.0
    elif sig_e <= 1e-24:
        snr_db = 0.0
    else:
        snr_db = 10.0 * math.log10(sig_e / noise_e)
    return best_lag, corr, snr_db, rms_ratio, max_abs


def eval_case(runner_bin: Path, spec: CaseSpec, tmp_dir: Path) -> tuple[bool, dict[str, object]]:
    out_pcm = tmp_dir / f"{spec.name}.f32"
    cmd = [str(runner_bin), spec.mode, str(spec.fixture), str(out_pcm), str(spec.chunk_bytes), str(spec.seek_ms)]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=True)
    oracle_line = ""
    for ln in proc.stdout.splitlines():
        if ln.startswith("ORACLE "):
            oracle_line = ln
            break
    if not oracle_line:
        raise RuntimeError(f"Missing ORACLE output for {spec.name}: {proc.stdout} {proc.stderr}")

    kv: dict[str, str] = {}
    for tok in oracle_line.split()[1:]:
        k, v = tok.split("=", 1)
        kv[k] = v

    k_sr = int(kv["sr"])
    k_ch = int(kv["ch"])
    k_frames = int(kv["frames"])
    k_nan = int(kv["nan"])
    seek_ok = int(kv["seek_ok"])

    raw_bytes = out_pcm.read_bytes()
    k_arr = np.frombuffer(raw_bytes, dtype="<f4").astype(np.float64)
    if k_ch <= 0 or len(k_arr) != k_frames * k_ch:
        raise RuntimeError(f"PCM size mismatch for {spec.name}: got {len(k_arr)} != {k_frames}*{k_ch}")
    k_pcm = k_arr.reshape(k_frames, k_ch)

    ff_pcm, ff_sr, ff_ch = decode_with_ffmpeg(spec.fixture, ac=spec.ffmpeg_ac, ar=spec.ffmpeg_ar)

    if spec.channel_perm is not None:
        ff_pcm = ff_pcm[:, list(spec.channel_perm)]
        ff_ch = len(spec.channel_perm)

    if k_ch != ff_ch or k_frames == 0 or len(ff_pcm) == 0:
        return False, {
            "name": spec.name,
            "mode": spec.mode,
            "sr": k_sr,
            "ff_sr": ff_sr,
            "ch": k_ch,
            "ff_ch": ff_ch,
            "frames": k_frames,
            "nan": k_nan,
            "seek_ok": seek_ok,
            "lag": 0,
            "corr": 0.0,
            "snr_db": 0.0,
            "rms_ratio": 0.0,
            "max_abs": 999.0,
            "container": kv.get("container", "?"),
            "codec": kv.get("codec", "?"),
            "ok": False,
        }

    if spec.kind == "seek":
        # Anchor alignment near the requested `seek_ms` timestamp inside full ffmpeg reference.
        target_frame = int((spec.seek_ms / 1000.0) * ff_sr)
        win_lo = max(0, target_frame - 4096)
        win_hi = min(len(ff_pcm), target_frame + len(k_pcm) + 8192)
        skip_head = (
            0
            if spec.name
            in (
                "seek_wav_i16",
                "seek_wav_ms_adpcm",
                "seek_wav_ima_adpcm",
                "seek_aiff_s16be",
                "seek_flac_st",
                "seek_wavpack_s16",
                "seek_mp4_alac",
                "seek_ape_large",
            )
            else min(2048, len(k_pcm) // 4)
        )
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm[win_lo:win_hi], k_pcm, max_lag=12000, skip_head=skip_head)
        passed = k_sr == ff_sr and k_ch == ff_ch and k_nan == 0 and seek_ok == 1 and corr >= 0.99 and 0.98 <= rms_ratio <= 1.02
    elif spec.kind == "sbr":
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm, k_pcm, max_lag=256, skip_head=0)
        passed = k_sr == ff_sr and k_ch == ff_ch and k_nan == 0 and corr >= 0.96 and 0.95 <= rms_ratio <= 1.05
    elif spec.kind == "silk":
        # SILK low-bitrate VoIP on synthetic tonal chords with Catmull-Rom 32->48k vs libopus 12-tap FIR.
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm, k_pcm, max_lag=2500)
        passed = k_sr == ff_sr and k_ch == ff_ch and k_nan == 0 and corr >= 0.98 and 0.90 <= rms_ratio <= 1.10
    elif spec.kind == "wma":
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm, k_pcm, max_lag=6000)
        passed = k_sr == ff_sr and k_ch == ff_ch and k_nan == 0 and corr >= 0.99 and 0.95 <= rms_ratio <= 1.05
    elif spec.kind == "lossless":
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm, k_pcm, max_lag=256)
        passed = k_sr == ff_sr and k_ch == ff_ch and k_nan == 0 and corr >= 0.999999 and max_abs <= 1e-4
    elif spec.kind == "adpcm":
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm, k_pcm, max_lag=256)
        passed = k_sr == ff_sr and k_ch == ff_ch and k_nan == 0 and corr >= 0.999 and 0.99 <= rms_ratio <= 1.01
    elif spec.kind == "downmix":
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm, k_pcm, max_lag=2500)
        passed = k_sr == ff_sr and k_ch == 2 and k_nan == 0 and corr >= 0.96 and 0.85 <= rms_ratio <= 1.15
    else:
        lag, corr, snr_db, rms_ratio, max_abs = best_lag_align(ff_pcm, k_pcm, max_lag=2500)
        passed = k_sr == ff_sr and k_ch == ff_ch and k_nan == 0 and corr >= 0.98 and 0.95 <= rms_ratio <= 1.05

    return passed, {
        "name": spec.name,
        "mode": spec.mode,
        "sr": k_sr,
        "ff_sr": ff_sr,
        "ch": k_ch,
        "ff_ch": ff_ch,
        "frames": k_frames,
        "nan": k_nan,
        "seek_ok": seek_ok,
        "lag": lag,
        "corr": corr,
        "snr_db": snr_db,
        "rms_ratio": rms_ratio,
        "max_abs": max_abs,
        "container": kv.get("container", "?"),
        "codec": kv.get("codec", "?"),
        "ok": passed,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Differential conformance oracle against ffmpeg.")
    parser.add_argument("--debug", action="store_true", help="Build/run with `-O0 --debug`.")
    parser.add_argument("--skip-build", action="store_true", help="Use existing oracle runner binary.")
    parser.add_argument("--filter", type=str, default="", help="Substring filter for case names.")
    args = parser.parse_args()

    if shutil.which("ffmpeg") is None or shutil.which("ffprobe") is None:
        print("error: ffmpeg and ffprobe must be on PATH", file=sys.stderr)
        return 1

    runner_bin = (BIN_DEBUG if args.debug else BIN_RELEASE) if args.skip_build else build_runner(args.debug)
    if not runner_bin.exists():
        print(f"error: oracle runner binary not found: {runner_bin}", file=sys.stderr)
        return 1

    cases = build_fixtures_and_cases()
    if args.filter:
        cases = [c for c in cases if args.filter in c.name]

    tmp_pcm_dir = ORACLE_DIR / "_pcm_tmp"
    tmp_pcm_dir.mkdir(parents=True, exist_ok=True)

    t0 = time.perf_counter()
    results: list[dict[str, object]] = []
    failures = 0
    for spec in cases:
        ok, info = eval_case(runner_bin, spec, tmp_pcm_dir)
        results.append(info)
        if not ok:
            failures += 1

    print(
        "\n| Case | Mode | Format | Rate/Ch | Frames | Lag | Corr | SNR (dB) | RMS Ratio | MaxDiff | Status |"
    )
    print("| :--- | :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |")
    for r in results:
        status = "PASS" if r["ok"] else "FAIL"
        rate_ch = f"{r['sr']}/{r['ch']}ch"
        fmt = f"{r['container']}/{r['codec']}"
        print(
            f"| `{r['name']}` | `{r['mode']}` | `{fmt}` | {rate_ch} | {r['frames']} | "
            f"{r['lag']} | {r['corr']:.6f} | {r['snr_db']:.1f} | {r['rms_ratio']:.4f} | {r['max_abs']:.2e} | {status} |"
        )

    dt = time.perf_counter() - t0
    print(f"\nOracle summary: {len(results) - failures}/{len(results)} passed in {dt:.2f}s (debug={args.debug}).")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())

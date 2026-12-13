# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Lemon4ksan

"""24/7 hostile fuzz driver for pure-Goose `kometa` / `kometa_codec` demuxers,
bitstream decoders, `AudioStreamPipeline`, HLS/M3U8, ICY/CP1251, and MIME probers.
Requires zero external runtime tools (runs self-contained on remote laptop)."""

from __future__ import annotations

import argparse
import hashlib
import os
import pathlib
import random
import re
import struct
import subprocess
import sys
import tempfile
import time

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
BIN_DIR = REPO_ROOT / "bin"
DEFAULT_BATCH_SIZE = 64
DEFAULT_TIMEOUT_S = 15.0
MAX_INPUT_BYTES = 16384

KIND_NAMES = {
    0: "mp4",
    1: "webm",
    2: "aac",
    3: "codec",
    4: "pipeline",
    5: "icy_m3u8",
    6: "mime",
    7: "asf_wma",
    8: "alac",
    9: "ac3",
    10: "wavpack",
    11: "ape",
    12: "mpc",
    13: "aiff_dsd",
    14: "m3u_playlist",
    15: "ipc_wire",
    16: "ipc_plugin",
}

RUNTIME_KIND_NAMES = {
    0: "tui_eel",
    1: "tui_milk",
    2: "tui_uri_marquee",
    3: "soloist_ws",
    4: "daemon_http",
}

SUITE_TARGETS = {
    "media": ("fuzz_kometa_target", "tools/fuzz_kometa_target.goose"),
    "runtime": ("fuzz_runtime_target", "tools/fuzz_runtime_target.goose"),
}


def kind_names_for_suite(suite: str) -> dict[int, str]:
    return RUNTIME_KIND_NAMES if suite == "runtime" else KIND_NAMES


def target_path_for_mode(mode: str, suite: str = "media") -> pathlib.Path:
    suffix = ".exe" if os.name == "nt" else ""
    stem, _ = SUITE_TARGETS[suite]
    return BIN_DIR / f"{stem}_{mode}{suffix}"


def build_env() -> dict[str, str]:
    env = os.environ.copy()
    if os.name == "nt":
        wrapper = REPO_ROOT / "tools" / "gcc_noavx.cmd"
        if wrapper.exists():
            env["GOOSE_CC"] = str(wrapper)
    return env


def build_target(mode: str, suite: str = "media") -> pathlib.Path:
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    target = target_path_for_mode(mode, suite)
    _, src_rel = SUITE_TARGETS[suite]
    rel_target = target.relative_to(REPO_ROOT).as_posix()
    flags = ["-O0", "--debug"] if mode == "debug" else ["-O2"]
    cmd = ["goose", "build", *flags, "-o", rel_target, src_rel]
    print(f"[fuzz-build] {' '.join(cmd)}", flush=True)
    subprocess.run(cmd, cwd=REPO_ROOT, env=build_env(), check=True)
    return target


def box(tag: bytes, payload: bytes) -> bytes:
    return struct.pack(">I", 8 + len(payload)) + tag + payload


def full_box(tag: bytes, version_flags: int, payload: bytes) -> bytes:
    return box(tag, struct.pack(">I", version_flags) + payload)


def make_mp4_seed(codec_tag: bytes = b"mp4a") -> bytes:
    if codec_tag == b"mp4a":
        # ESDS with AudioSpecificConfig 44.1kHz stereo AAC-LC (0x12 0x10)
        esds = full_box(
            b"esds",
            0,
            bytes(
                [
                    0x03,
                    0x19,
                    0x00,
                    0x01,
                    0x00,
                    0x04,
                    0x11,
                    0x40,
                    0x15,
                    0x00,
                    0x00,
                    0x00,
                    0x00,
                    0x01,
                    0xF4,
                    0x00,
                    0x05,
                    0x02,
                    0x12,
                    0x10,
                    0x06,
                    0x01,
                    0x02,
                ]
            ),
        )
        sample_entry = box(
            b"mp4a",
            b"\x00" * 6
            + struct.pack(">H", 1)
            + b"\x00" * 8
            + struct.pack(">HHHI", 2, 16, 0, 44100 << 16)
            + esds,
        )
    elif codec_tag == b"alac":
        cookie = struct.pack(">IBBBBBBHIII", 4096, 0, 16, 40, 10, 14, 2, 255, 8192, 705600, 44100)
        alac_box = full_box(b"alac", 0, cookie)
        sample_entry = box(
            b"alac",
            b"\x00" * 6
            + struct.pack(">H", 1)
            + b"\x00" * 8
            + struct.pack(">HHHI", 2, 16, 0, 44100 << 16)
            + alac_box,
        )
    elif codec_tag == b"ac-3":
        dac3 = box(b"dac3", b"\x10\x3d\xc0")
        sample_entry = box(
            b"ac-3",
            b"\x00" * 6
            + struct.pack(">H", 1)
            + b"\x00" * 8
            + struct.pack(">HHHI", 2, 16, 0, 48000 << 16)
            + dac3,
        )
    elif codec_tag == b"ec-3":
        dec3 = box(b"dec3", struct.pack(">H", 768 << 3) + b"\x20\x0f\x02\x80")
        sample_entry = box(
            b"ec-3",
            b"\x00" * 6
            + struct.pack(">H", 1)
            + b"\x00" * 8
            + struct.pack(">HHHI", 2, 16, 0, 48000 << 16)
            + dec3,
        )
    elif codec_tag == b"sowt":
        sample_entry = box(
            b"sowt",
            b"\x00" * 6
            + struct.pack(">H", 1)
            + b"\x00" * 8
            + struct.pack(">HHHI", 2, 16, 0, 44100 << 16),
        )
    else:
        dops = box(b"dOps", struct.pack(">BBHIHHB", 0, 2, 312, 48000, 0, 0, 0))
        sample_entry = box(
            b"Opus",
            b"\x00" * 6
            + struct.pack(">H", 1)
            + b"\x00" * 8
            + struct.pack(">HHHI", 2, 16, 0, 48000 << 16)
            + dops,
        )

    stsd = full_box(b"stsd", 0, struct.pack(">I", 1) + sample_entry)
    stts = full_box(b"stts", 0, struct.pack(">III", 1, 1, 1024))
    stsc = full_box(b"stsc", 0, struct.pack(">IIII", 1, 1, 1, 1))
    stsz = full_box(b"stsz", 0, struct.pack(">III", 0, 1, 4))
    mdat = box(b"mdat", b"\x21\x10\x04\x60")
    stco_placeholder = full_box(b"stco", 0, struct.pack(">II", 1, 0))
    stbl = box(b"stbl", stsd + stts + stsc + stsz + stco_placeholder)
    minf = box(b"minf", stbl)
    mdhd = full_box(b"mdhd", 0, struct.pack(">IIIIHH", 0, 0, 48000, 1024, 0x55C4, 0))
    hdlr = full_box(b"hdlr", 0, struct.pack(">II", 0, 0x736F756E) + b"\x00" * 13 + b"Sound\x00")
    mdia = box(b"mdia", mdhd + hdlr + minf)
    tkhd = full_box(
        b"tkhd", 3, b"\x00" * 12 + struct.pack(">II", 1, 0) + struct.pack(">I", 1024) + b"\x00" * 52
    )
    trak = box(b"trak", tkhd + mdia)
    mvhd = full_box(b"mvhd", 0, struct.pack(">IIII", 0, 0, 48000, 1024) + b"\x00" * 80)
    moov = box(b"moov", mvhd + trak)
    ftyp = box(b"ftyp", b"M4A \x00\x00\x02\x00M4A mp42isom")
    chunk_off = len(ftyp) + len(moov) + 8
    raw = bytearray(ftyp + moov + mdat)
    pos = len(ftyp) + len(moov) - 4
    struct.pack_into(">I", raw, pos, chunk_off)
    return bytes(raw)


def make_fmp4_seed() -> bytes:
    ftyp = box(b"ftyp", b"iso5\x00\x00\x02\x00iso5dash")
    mvhd = full_box(b"mvhd", 0, struct.pack(">IIII", 0, 0, 48000, 0) + b"\x00" * 80)
    trex = full_box(b"trex", 0, struct.pack(">IIIII", 1, 1, 960, 0, 0))
    mvex = box(b"mvex", trex)
    moov = box(b"moov", mvhd + mvex)
    mfhd = full_box(b"mfhd", 0, struct.pack(">I", 1))
    tfhd = full_box(b"tfhd", 0x020000, struct.pack(">I", 1))
    tfdt = full_box(b"tfdt", 0x01000000, struct.pack(">Q", 0))
    trun = full_box(b"trun", 0x000201, struct.pack(">IiI", 1, 64, 4))
    traf = box(b"traf", tfhd + tfdt + trun)
    moof = box(b"moof", mfhd + traf)
    mdat = box(b"mdat", b"\xfc\xff\xfe\x00")
    return ftyp + moov + moof + mdat


def ebml_elem(eid: bytes, data: bytes) -> bytes:
    n = len(data)
    if n < 0x7F:
        sz = bytes([0x80 | n])
    else:
        sz = struct.pack(">H", 0x4000 | n)
    return eid + sz + data


def make_webm_seed() -> bytes:
    hdr = ebml_elem(
        b"\x1a\x45\xdf\xa3",
        ebml_elem(b"\x42\x86", b"\x01")
        + ebml_elem(b"\x42\x82", b"webm")
        + ebml_elem(b"\x42\x87", b"\x02"),
    )
    opus_head = b"OpusHead\x01\x02\x38\x01" + struct.pack("<I", 48000) + b"\x00\x00\x00"
    audio = ebml_elem(b"\xb5", struct.pack(">d", 48000.0)) + ebml_elem(b"\x9f", b"\x02")
    tr_entry = (
        ebml_elem(b"\xd7", b"\x01")
        + ebml_elem(b"\x83", b"\x02")
        + ebml_elem(b"\x86", b"A_OPUS")
        + ebml_elem(b"\x63\xa2", opus_head)
        + ebml_elem(b"\xe1", audio)
    )
    info = ebml_elem(b"\x2a\xd7\xb1", b"\x0f\x42\x40") + ebml_elem(
        b"\x44\x89", struct.pack(">f", 40.0)
    )
    tracks = ebml_elem(b"\x16\x54\xae\x6b", tr_entry)
    simple_block = b"\x81\x00\x00\x80\xfc\xff\xfe\x00"
    cluster = ebml_elem(
        b"\x1f\x43\xb6\x75", ebml_elem(b"\xe7", b"\x00") + ebml_elem(b"\xa3", simple_block)
    )
    cues = ebml_elem(
        b"\x1c\x53\xbb\x6b",
        ebml_elem(
            b"\xbb",
            ebml_elem(b"\xb3", b"\x00")
            + ebml_elem(b"\xb7", ebml_elem(b"\xf7", b"\x01") + ebml_elem(b"\xf1", b"\x00")),
        ),
    )
    seg = ebml_elem(
        b"\x18\x53\x80\x67", ebml_elem(b"\x15\x49\xa9\x66", info) + tracks + cluster + cues
    )
    return hdr + seg


def make_wav_seed() -> bytes:
    pcm = struct.pack("<hh", 1000, -1000) * 16
    return (
        struct.pack(
            "<4sI4s4sIHHIIHH4sI",
            b"RIFF",
            36 + len(pcm),
            b"WAVE",
            b"fmt ",
            16,
            1,
            2,
            44100,
            176400,
            4,
            16,
            b"data",
            len(pcm),
        )
        + pcm
    )


def make_flac_seed() -> bytes:
    streaminfo = bytearray(34)
    struct.pack_into(">HH", streaminfo, 0, 16, 16)
    struct.pack_into(">I", streaminfo, 10, (44100 << 12) | (1 << 9) | (15 << 4))
    return b"fLaC\x80\x00\x00\x22" + bytes(streaminfo) + b"\xff\xf8\x69\x10\x00\x00"


def make_mp3_seed() -> bytes:
    # MPEG1 Layer3 128kbps 44.1kHz stereo frame header + 413 bytes padding
    return (
        b"\xff\xfb\x90\x00"
        + (b"\x00" * 60)
        + b"Xing\x00\x00\x00\x03\x00\x00\x00\x01\x00\x00\x01\xa1"
        + (b"\x00" * 340)
    )


def ogg_crc32(data: bytes) -> int:
    crc = 0
    for b in data:
        crc ^= b << 24
        for _ in range(8):
            crc = (
                ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF
                if (crc & 0x80000000)
                else (crc << 1) & 0xFFFFFFFF
            )
    return crc


def make_ogg_page(serial: int, seq: int, bos_flag: int, granule: int, body: bytes) -> bytes:
    hdr = bytearray(
        struct.pack("<4sBBQIII", b"OggS", 0, bos_flag, granule, serial, seq, 0)
        + struct.pack("BB", 1, len(body))
    )
    page = bytearray(hdr) + bytearray(body)
    struct.pack_into("<I", page, 22, ogg_crc32(bytes(page)))
    return bytes(page)


def make_ogg_opus_seed() -> bytes:
    p0 = make_ogg_page(
        1, 0, 2, 0, b"OpusHead\x01\x02\x38\x01" + struct.pack("<I", 48000) + b"\x00\x00\x00"
    )
    p1 = make_ogg_page(1, 1, 0, 0, b"OpusTags\x04\x00\x00\x00test\x00\x00\x00\x00")
    p2 = make_ogg_page(1, 2, 4, 960, b"\xfc\xff\xfe\x00")
    return p0 + p1 + p2


def extract_goose_const_if_present(
    const_name: str, test_rel: str = "tests/codec_aac_test.goose"
) -> bytes | None:
    test_path = REPO_ROOT / test_rel
    if not test_path.exists():
        return None
    text = test_path.read_text(encoding="utf-8")
    m = re.search(rf"const\s+{re.escape(const_name)}\s*:[^=]+=\s*\[(.*?)\];", text, re.DOTALL)
    if not m:
        return None
    return bytes(int(tok, 0) for tok in re.findall(r"0x[0-9a-fA-F]+|\d+", m.group(1)))


def make_adts_aac_seed() -> bytes:
    # Minimal 7-byte ADTS frame header + SIL/END frame + second frame with SBR FIL tag
    return bytes(
        [
            0xFF,
            0xF1,
            0x50,
            0x80,
            0x02,
            0x1F,
            0xFC,
            0x01,
            0x40,
            0x00,
            0x20,
            0xFF,
            0xF1,
            0x58,
            0x40,
            0x02,
            0x3F,
            0xFC,
            0xDE,
            0x03,
            0x00,
            0x00,
            0xE0,
        ]
    )


def make_adpcm_wav_seed(fmt_tag: int) -> bytes:
    sr = 22050
    ch = 1
    block_align = 256
    if fmt_tag == 0x0002:
        coefs = (256, 0, 512, -256, 0, 0, 192, 64, 240, 0, 460, -208, 392, -232)
        fmt_body = struct.pack(
            "<HHIIHHHHH", fmt_tag, ch, sr, (sr * block_align) // 500, block_align, 4, 32, 500, 7
        ) + struct.pack("<14h", *coefs)
        blk = (
            b"\x00" + struct.pack("<Hhh", 256, 200, 100) + (b"\x12\xf0" * ((block_align - 7) // 2))
        )
    else:
        fmt_body = struct.pack(
            "<HHIIHHHH", fmt_tag, ch, sr, (sr * block_align) // 505, block_align, 4, 2, 505
        )
        blk = struct.pack("<hBB", 0, 10, 0) + (b"\x01\x82" * ((block_align - 4) // 2))
    data = blk[:block_align] * 2
    riff_body = (
        b"WAVE"
        + b"fmt "
        + struct.pack("<I", len(fmt_body))
        + fmt_body
        + b"data"
        + struct.pack("<I", len(data))
        + data
    )
    return b"RIFF" + struct.pack("<I", len(riff_body)) + riff_body


def _ebml_elem(eid: bytes, payload: bytes) -> bytes:
    n = len(payload)
    if n < 0x7F:
        vint = bytes([0x80 | n])
    else:
        vint = bytes([0x40 | ((n >> 8) & 0x3F), n & 0xFF])
    return eid + vint + payload


def make_mkv_seed(codec_id: bytes, codec_priv: bytes = b"", strip_hdr: bytes = b"") -> bytes:
    ebml_hdr = _ebml_elem(
        b"\x1a\x45\xdf\xa3", _ebml_elem(b"\x42\x82", b"matroska") + _ebml_elem(b"\x42\x87", b"\x04")
    )
    info = _ebml_elem(b"\x15\x49\xa9\x66", _ebml_elem(b"\x2a\xd7\xb1", struct.pack(">I", 1000000)))
    audio = _ebml_elem(
        b"\xe1", _ebml_elem(b"\xb5", struct.pack(">f", 48000.0)) + _ebml_elem(b"\x9f", b"\x02")
    )
    te_parts = [
        _ebml_elem(b"\xd7", b"\x01"),
        _ebml_elem(b"\x83", b"\x02"),
        _ebml_elem(b"\x86", codec_id),
        audio,
    ]
    if codec_priv:
        te_parts.append(_ebml_elem(b"\x63\xa2", codec_priv))
    if strip_hdr:
        comp = _ebml_elem(b"\x42\x54", b"\x03") + _ebml_elem(b"\x42\x55", strip_hdr)
        enc = _ebml_elem(b"\x50\x34", comp)
        te_parts.append(_ebml_elem(b"\x6d\x80", _ebml_elem(b"\x62\x40", enc)))
    tracks = _ebml_elem(b"\x16\x54\xae\x6b", _ebml_elem(b"\xae", b"".join(te_parts)))
    frame_body = b"\x01\x40\x00\x20"
    block = b"\x81\x00\x00\x80" + frame_body
    cluster = _ebml_elem(
        b"\x1f\x43\xb6\x75", _ebml_elem(b"\xe7", b"\x00") + _ebml_elem(b"\xa3", block)
    )
    return ebml_hdr + _ebml_elem(b"\x18\x53\x80\x67", info + tracks + cluster)


def make_dsdiff_seed() -> bytes:
    prop = (
        b"PROP"
        + struct.pack(">Q", 12)
        + b"SND "
        + b"FS  "
        + struct.pack(">Q", 4)
        + struct.pack(">I", 2822400)
    )
    chnl = b"CHNL" + struct.pack(">Q", 6) + struct.pack(">H", 1) + b"SLFT"
    # Fix PROP size cleanly as valid DSDIFF envelope
    sub_fs = b"FS  " + struct.pack(">Q", 4) + struct.pack(">I", 2822400)
    prop_body = b"SND " + sub_fs + chnl
    prop = b"PROP" + struct.pack(">Q", len(prop_body)) + prop_body
    fver = b"FVER" + struct.pack(">Q", 4) + b"\x01\x05\x00\x00"
    dsd = b"DSD " + struct.pack(">Q", 16) + (b"\x55\xaa" * 8)
    body = b"DSD " + fver + prop + dsd
    return b"FRM8" + struct.pack(">Q", len(body)) + body


def make_vis_seed(v2: bool) -> bytes:
    magic = b"VIS2" if v2 else b"VIS1"
    ver = 2 if v2 else 1
    nb, ns, ng = 8, 8, 4
    hdr = magic + bytes([ver, 0x05, nb, ns, ng])
    meta = struct.pack(
        "<QQQ10f", 42, 1234, 180000, 0.25, -6.0, -7.0, -12.0, -13.0, -4.0, -5.0, -14.0, 0.85, 0.0
    )
    arrays = (
        bytes([60] * nb + [70] * nb) + bytes([10] * ns) + (struct.pack("<bb", 5, -5) * ng)
    )
    if not v2:
        return hdr + meta + arrays
    npcm = 8
    v2_tail = (
        bytes([180, 120, 90, 200])
        + struct.pack("<H", npcm)
        + bytes([50] * (4 * nb))
        + (struct.pack("<b", -10) * ns)
        + (struct.pack("<hh", 100, -100) * npcm)
    )
    return hdr + meta + arrays + v2_tail


def initial_corpus(suite: str = "media") -> list[tuple[int, bytes]]:
    if suite == "runtime":
        return [
            (0, b"q1 = sin(time * 2.5) + bass_att * 0.5; zoom = clamp(1.0 + q1 * 0.02, 0.9, 1.1);"),
            (
                0,
                b"wave_r = if(above(bass, 1.2), 1.0, 0.2); rad = pow(x - 0.5, 2) + pow(y - 0.5, 2);",
            ),
            (
                1,
                b"[preset00]\nfDecay=0.980\nfZoom=1.01\nwave_mode=3\nper_frame_1=rot=0.02*sin(time);\nper_pixel_1=zoom=zoom+0.01*rad;\nwavecode_0_enabled=1\nwave_0_per_point1=x=sample;y=0.5+0.2*value1;\nshapecode_0_enabled=1\n",
            ),
            (1, b"shader_body\n{\n ret = tex2D(sampler_main, uv).xyz;\n}\nper_frame_1=q1=bass;\n"),
            (2, b"file:///C:/Users/senya/Music/%D0%A2%D0%B5%D1%81%D1%82%20Track.flac\r\n"),
            (
                2,
                b"\"'C:\\Music\\Depeche Mode - Enjoy the Silence (Remastered) [24-bit FLAC].flac'\"",
            ),
            (3, b"ws://127.0.0.1:17341/ws/soloist?token=abc"),
            (3, b"wss://localhost:8443/stream"),
            (
                3,
                b'{"type":"host_config","id":"soloist","data_dir":"C:/tmp/kometa","output_device_id":"default","settings":{"auto_pair":true,"poll_ms":250}}',
            ),
            (3, b'{"type":"host_command","command":"seek","position_ms":42000}'),
            (3, b'{"type":"host_ui_action","id":"pair","action":"click","value":""}'),
            (
                3,
                b'{"type":"state","logged_in":true,"is_active":true,"device":{"name":"KOMETA"},"playback":{"is_playing":true,"position_ms":1234,"track":{"uri":"spotify:track:1","name":"Song","duration_ms":180000,"artists":[{"name":"Artist"}],"album":{"name":"Album"}}}}',
            ),
            (
                4,
                b"GET /api/v1/state HTTP/1.1\r\nHost: 127.0.0.1:17340\r\nAuthorization: Bearer tok123\r\n\r\n",
            ),
            (
                4,
                b'POST /api/v1/cmd HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 16\r\n\r\n{"cmd":"toggle"}',
            ),
            (4, b'{"name":"Rock EQ"}'),
            (4, b'{"id":"pair","action":"click","value":"ok"}'),
            (4, b"ICY 200 OK\r\nicy-metaint:16000\r\nice-name:Kometa FM\r\n\r\n\xff\xfb\x90\x00"),
            (4, b"HTTP/1.1 302 Found\r\nLocation: http://stream.example.org:8000/live.mp3\r\n\r\n"),
        ]
    mp4_aac = make_mp4_seed(b"mp4a")
    mp4_opus = make_mp4_seed(b"Opus")
    mp4_alac = make_mp4_seed(b"alac")
    mp4_ac3 = make_mp4_seed(b"ac-3")
    mp4_eac3 = make_mp4_seed(b"ec-3")
    mp4_pcm = make_mp4_seed(b"sowt")
    fmp4 = make_fmp4_seed()
    webm = make_webm_seed()
    wav = make_wav_seed()
    flac = make_flac_seed()
    mp3 = make_mp3_seed()
    ogg = make_ogg_opus_seed()
    adts = make_adts_aac_seed()
    ms_adpcm = make_adpcm_wav_seed(0x0002)
    ima_adpcm = make_adpcm_wav_seed(0x0011)
    mkv_aac = make_mkv_seed(b"A_AAC", bytes([0x12, 0x10]))
    mkv_strip = make_mkv_seed(b"A_AAC", bytes([0x12, 0x10]), adts[:7])
    mkv_ac3 = make_mkv_seed(b"A_AC3")
    dsdiff = make_dsdiff_seed()
    vis1 = make_vis_seed(False)
    vis2 = make_vis_seed(True)
    m3u_playlist = b"#EXTM3U\n#EXTINF:245,Depeche Mode - Enjoy the Silence\nC:\\Music\\track1.flac\n#EXTINF:-1,Live Stream\nhttp://127.0.0.1:8000/radio.mp3\nrelative/song.opus\n"
    ipc_cmd_json = (
        b'{"cmd":"eq_band","u8":3,"u8_b":1,"f64":1200.0,"f64_b":1.414,"f32":-3.5,"b":true}'
    )
    ipc_snap_json = b'{"ver":7,"playing":true,"paused":false,"pos_ms":1234,"dur_ms":240000,"vol":0.85,"eq_mode":1,"eq_bands":[{"e":true,"c":0,"k":5,"f":1000,"q":1.4,"g":3.5}]}'
    ipc_q_json = b'{"rev":3,"cursor":0,"total":1,"items":[{"uri":"track.flac","label":"Track 1","duration_ms":180000,"is_stream":false}]}'
    ipc_presets_json = (
        b'{"presets":["Rock","Jazz"],"playlists":["Mix"],"active":"Mix","rev":1,"count":2}'
    )
    plugin_manifest = b'{"id":"soloist","name":"Soloist","version":"0.1.0","abi":"kometa_source_v1","entry":{"windows":"kometa_soloist.exe","linux":"kometa_soloist"},"capabilities":["playback","queue"],"policy":{"allow_dvr":false,"require_attribution":true},"settings_schema":[{"key":"host","label":"Host","type":"string","default":"127.0.0.1"}]}'
    plugin_ui_json = b'{"type":"plugin_ui","plugin_id":"soloist","revision":2,"ui":{"kind":"window","id":"root","title":"Soloist","children":[{"kind":"row","children":[{"kind":"button","id":"pair","label":"Pair","action":"pair"},{"kind":"slider","id":"vol","value":75,"min":0,"max":100}]}]}}'
    plugin_hello = b'{"type":"plugin_hello","id":"soloist","target_pid":1234,"audio_route_hint":"loopback","policy":{"allow_dvr":false,"allow_record":false}}'
    plugin_state = b'{"type":"plugin_state","id":"soloist","connected":true,"logged_in":true,"status":1,"title":"Song","duration_ms":180000,"position_ms":4200}'

    # Prefixed raw ASC (len byte + ASC + RDB) for kind=2
    raw_asc_aac = bytes([2, 0x12, 0x10]) + adts[7:11]
    raw_asc_sbr = bytes([5, 0x2B, 0x92, 0x08, 0x00, 0x00]) + adts[7:]

    icy = (
        (b"\x00" * 16)
        + b"\x02StreamTitle='Live \xd2\xe5\xf1\xf2';StreamUrl='http://x';\x00"
        + mp3[:64]
    )
    m3u8 = b'#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:4\n#EXT-X-MAP:URI="init.mp4",BYTERANGE="512@0"\n#EXTINF:4.0,Track 1\nseg0.m4s\n#EXT-X-ENDLIST\n'
    m3u8_master = b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=128000,CODECS="mp4a.40.5"\nlow.m3u8\n'

    corpus: list[tuple[int, bytes]] = [
        (0, mp4_aac),
        (0, mp4_opus),
        (0, mp4_alac),
        (0, mp4_ac3),
        (0, mp4_eac3),
        (0, mp4_pcm),
        (0, fmp4),
        (1, webm),
        (1, mkv_aac),
        (1, mkv_strip),
        (1, mkv_ac3),
        (2, adts),
        (2, raw_asc_aac),
        (2, raw_asc_sbr),
        (3, wav),
        (3, ms_adpcm),
        (3, ima_adpcm),
        (3, flac),
        (3, mp3),
        (3, ogg),
        (4, mp4_aac),
        (4, mp4_alac),
        (4, mp4_ac3),
        (4, mp4_pcm),
        (4, fmp4),
        (4, webm),
        (4, mkv_aac),
        (4, mkv_strip),
        (4, ms_adpcm),
        (4, ima_adpcm),
        (4, ogg),
        (4, adts),
        (4, icy),
        (5, icy),
        (5, m3u8),
        (5, m3u8_master),
        (13, dsdiff),
        (14, m3u_playlist),
        (15, vis1),
        (15, vis2),
        (15, ipc_cmd_json),
        (15, ipc_snap_json),
        (15, ipc_q_json),
        (15, ipc_presets_json),
        (16, plugin_manifest),
        (16, plugin_ui_json),
        (16, plugin_hello),
        (16, plugin_state),
        (6, b'audio/mp4; codecs="mp4a.40.5"'),
        (6, b'audio/mp4; codecs="alac, ac-3, ec-3"'),
        (6, b'audio/webm; codecs="opus, vorbis"'),
        (6, b'audio/ogg; codecs="flac"'),
        (6, b"audio/aacp"),
        (6, b"audio/x-ms-wma"),
        (6, b"audio/x-wavpack"),
        (6, b"audio/x-ape"),
        (6, b"audio/x-musepack"),
        (6, b"audio/aiff"),
        (6, b"audio/dsf"),
    ]

    for cname in ("SBR_MONO_0D_ADTS", "SBR_ST_CRC_ADTS", "SBR_51_ADTS"):
        vec = extract_goose_const_if_present(cname, "tests/codec_aac_test.goose")
        if vec:
            corpus.append((2, vec[:MAX_INPUT_BYTES]))
            corpus.append((3, vec[:MAX_INPUT_BYTES]))
            corpus.append((4, vec[:MAX_INPUT_BYTES]))

    for cname in (
        "WMA_V1_ASF",
        "WMA_V2_ASF",
        "WMA_PRO_ASF",
        "WMA_LL_ASF",
        "WMA_V2_VARBLK_ASF",
        "WMA_V1_LSP_ASF",
    ):
        vec = extract_goose_const_if_present(cname, "tests/codec_asf_wma_test.goose")
        if vec:
            corpus.append((7, vec[:MAX_INPUT_BYTES]))
            corpus.append((4, vec[:MAX_INPUT_BYTES]))

    for ck_name, pkt_name in (
        ("V16_MONO_COOKIE", "V16_MONO_PKT_0"),
        ("V16_STEREO_COOKIE", "V16_STEREO_PKT_0"),
        ("V24_51_COOKIE", "V24_51_PKT_0"),
        ("V16_UNCOMP_COOKIE", "V16_UNCOMP_PKT_0"),
    ):
        ck = extract_goose_const_if_present(ck_name, "tests/codec_alac_test.goose")
        pk = extract_goose_const_if_present(pkt_name, "tests/codec_alac_test.goose")
        if ck and pk:
            corpus.append((8, (ck + pk)[:MAX_INPUT_BYTES]))

    for cname in ("AC3_ST48", "EAC3_ST48", "AC3_C51", "EAC3_C51", "AC3_M44"):
        vec = extract_goose_const_if_present(cname, "tests/codec_ac3_wavpack_test.goose")
        if vec:
            corpus.append((9, vec[:MAX_INPUT_BYTES]))
            corpus.append((3, vec[:MAX_INPUT_BYTES]))
            corpus.append((4, vec[:MAX_INPUT_BYTES]))

    for cname in ("WV_ST16", "WV_ST24", "WV_ST32F", "WV_C51", "WV_LVL3"):
        vec = extract_goose_const_if_present(cname, "tests/codec_ac3_wavpack_test.goose")
        if vec:
            corpus.append((10, vec[:MAX_INPUT_BYTES]))
            corpus.append((3, vec[:MAX_INPUT_BYTES]))
            corpus.append((4, vec[:MAX_INPUT_BYTES]))

    for cname in (
        "VEC_3950_1000_M16_BYTES",
        "VEC_3970_2000_S16_EX_BYTES",
        "VEC_3990_3000_S16_BYTES",
        "VEC_3990_PSEUDO_S24_BYTES",
        "VEC_LARGE_BYTES",
    ):
        vec = extract_goose_const_if_present(cname, "tests/codec_ape_test.goose")
        if vec:
            corpus.append((11, vec[:MAX_INPUT_BYTES]))
            corpus.append((3, vec[:MAX_INPUT_BYTES]))

    for cname in ("MPC_SV7_MAIN", "MPC_SV7_0X17", "MPC_SV8_MONO", "MPC_SV8_STEREO_MS"):
        vec = extract_goose_const_if_present(cname, "tests/codec_mpc_test.goose")
        if vec:
            corpus.append((12, vec[:MAX_INPUT_BYTES]))
            corpus.append((3, vec[:MAX_INPUT_BYTES]))

    for cname in (
        "AIFF_S16BE_BYTES",
        "AIFF_S24BE_BYTES",
        "AIFF_6CH_BYTES",
        "AIFC_SOWT_BYTES",
        "AIFC_FL32_BYTES",
        "DSF_MONO_BYTES",
    ):
        vec = extract_goose_const_if_present(cname, "tests/codec_aiff_dsd_test.goose")
        if vec:
            corpus.append((13, vec[:MAX_INPUT_BYTES]))
            corpus.append((3, vec[:MAX_INPUT_BYTES]))

    for cname in ("FLOOR0_MONO_OGG", "FLOOR0_8192_STEREO_OGG", "VORBIS_6CH_OGG"):
        vec = extract_goose_const_if_present(cname, "tests/codec_vorbis_floor0_test.goose")
        if vec:
            corpus.append((3, vec[:MAX_INPUT_BYTES]))
            corpus.append((4, vec[:MAX_INPUT_BYTES]))

    data_dir = REPO_ROOT / "benches" / "data"
    if data_dir.exists():
        ext_map = {
            ".m4a": [0, 4],
            ".mp4": [0, 4],
            ".webm": [1, 4],
            ".mkv": [1, 4],
            ".aac": [2, 3, 4],
            ".wav": [3, 4],
            ".flac": [3, 4],
            ".mp3": [3, 4],
            ".oga": [3, 4],
            ".ogg": [3, 4],
            ".opus": [3, 4],
            ".asf": [4, 7],
            ".wma": [4, 7],
            ".ac3": [3, 4, 9],
            ".eac3": [3, 4, 9],
            ".wv": [3, 4, 10],
            ".ape": [3, 11],
            ".mpc": [3, 12],
            ".aiff": [3, 4, 13],
            ".aif": [3, 4, 13],
            ".dsf": [3, 4, 13],
            ".dff": [3, 4, 13],
        }
        for p in sorted(data_dir.rglob("*")):
            if p.is_file() and p.suffix.lower() in ext_map:
                raw = p.read_bytes()[:MAX_INPUT_BYTES]
                for k in ext_map[p.suffix.lower()]:
                    corpus.append((k, raw))

    return corpus


def mutate_payload(
    rng: random.Random,
    kind: int,
    base: bytes,
    corpus: list[tuple[int, bytes]],
    suite: str = "media",
) -> bytes:
    if not base:
        return b"\x00\x01\x02\x03"
    buf = bytearray(base[:MAX_INPUT_BYTES])
    ops = rng.randint(1, 6)
    for _ in range(ops):
        choice = rng.randrange(7)
        if choice == 0 and len(buf) > 0:
            buf[rng.randrange(len(buf))] ^= 1 << rng.randrange(8)
        elif choice == 1 and len(buf) > 0:
            buf[rng.randrange(len(buf))] = rng.choice([0, 1, 0x7F, 0x80, 0xFF])
        elif choice == 2 and len(buf) >= 4:
            off = rng.randrange(len(buf) - 3)
            val = rng.choice([0, 1, 4, 8, 255, 0x7FFF, 0xFFFF, 0x7FFFFFFF, 0xFFFFFFFF])
            big = suite == "media" and kind in (0, 1, 2, 13)
            struct.pack_into(">" + "I" if big else "<I", buf, off, val)
        elif choice == 3 and len(buf) > 4:
            cut = rng.randrange(1, len(buf))
            del buf[cut : min(len(buf), cut + rng.randint(1, 64))]
        elif choice == 4 and len(buf) < MAX_INPUT_BYTES - 32:
            ins = bytes(rng.randrange(256) for _ in range(rng.randint(1, 32)))
            pos = rng.randrange(len(buf) + 1)
            buf[pos:pos] = ins
        elif choice == 5 and len(buf) < MAX_INPUT_BYTES - 32:
            media_tokens = {
                0: [
                    b"moov",
                    b"moof",
                    b"mdat",
                    b"trun",
                    b"tfdt",
                    b"dOps",
                    b"dfLa",
                    b"esds",
                    b"stsz",
                    b"alac",
                    b"dac3",
                    b"dec3",
                    b"pcmC",
                ],
                1: [
                    b"\x1a\x45\xdf\xa3",
                    b"\x1f\x43\xb6\x75",
                    b"\xa3",
                    b"\xa0",
                    b"A_OPUS",
                    b"A_VORBIS",
                    b"A_AAC",
                    b"A_AC3",
                    b"\x6d\x80",
                ],
                2: [b"\xff\xf1", b"\xff\xf9", b"\xd0", b"\xe0"],
                3: [
                    b"OggS",
                    b"fLaC",
                    b"OpusHead",
                    b"\xff\xfb",
                    b"ID3",
                    b"wvpk",
                    b"MAC ",
                    b"MPCK",
                    b"MP+",
                    b"FORM",
                    b"DSD ",
                    b"\x0b\x77",
                ],
                4: [
                    b"StreamTitle='",
                    b"OggS",
                    b"moof",
                    b"\xff\xf1",
                    b"\x30\x26\xb2\x75",
                    b"RIFF",
                    b"matroska",
                ],
                5: [b"StreamTitle=", b"#EXTM3U\n", b"#EXT-X-MAP:", b"BYTERANGE=", b"\r\n"],
                6: [
                    b'; codecs="',
                    b"mp4a.40.5",
                    b"alac",
                    b"ac-3",
                    b"ec-3",
                    b"opus",
                    b"flac",
                    b"wma",
                    b'"',
                ],
                7: [
                    b"\x30\x26\xb2\x75\x8e\x66\xcf\x11",
                    b"\x36\x26\xb2\x75\x8e\x66\xcf\x11",
                    b"\x82",
                    b"\x00\x00",
                ],
                8: [b"alac", b"wave", b"frma", b"\x00\x00\x10\x00"],
                9: [b"\x0b\x77", b"\x77\x0b", b"\x00\x00"],
                10: [b"wvpk", b"\xff\xff", b"\x00\x00\x00\x00"],
                11: [b"MAC ", b"APETAGEX", b"\x00\x00"],
                12: [b"MPCK", b"MP+", b"SH", b"AP", b"SE"],
                13: [b"FORM", b"AIFF", b"AIFC", b"COMM", b"SSND", b"DSD ", b"FRM8", b"FVER"],
                14: [b"#EXTM3U\n", b"#EXTINF:123,", b"file:///", b"http://", b"../", b"\r\n"],
                15: [
                    b"VIS1\x01",
                    b"VIS2\x02",
                    b'{"cmd":',
                    b'"eq_bands":[',
                    b'"items":[',
                    b'"ver":',
                ],
                16: [
                    b'"abi":"kometa_source_v1"',
                    b'"kind":"window"',
                    b'"children":[',
                    b'"type":"plugin_ui"',
                    b'"settings_schema":[',
                ],
            }
            runtime_tokens = {
                0: [b"sin(", b"clamp(", b"q1=", b";", b"while(", b"loop("],
                1: [
                    b"[preset00]\n",
                    b"per_frame_1=",
                    b"per_pixel_1=",
                    b"wavecode_0_enabled=1\n",
                    b"shader_body\n",
                ],
                2: [b"file:///", b"%20", b"%D0%90", b'"', b"\n", b"\xef\xbf\xbd"],
                3: [
                    b"ws://",
                    b"wss://",
                    b'"type":"host_config"',
                    b'"type":"state"',
                    b'"track":{',
                    b'"playback":{',
                ],
                4: [
                    b"HTTP/1.1 ",
                    b"ICY 200 OK\r\n",
                    b"icy-metaint:",
                    b"Location: ",
                    b"\r\n\r\n",
                    b'{"name":"',
                ],
            }
            tok_map = runtime_tokens if suite == "runtime" else media_tokens
            tok = rng.choice(tok_map.get(kind, [b"\x00"]))
            pos = rng.randrange(len(buf) + 1)
            buf[pos:pos] = tok
        elif choice == 6:
            _, donor = rng.choice(corpus)
            if len(donor) > 4 and len(buf) > 4:
                d_lo = rng.randrange(len(donor) // 2)
                d_hi = min(len(donor), d_lo + rng.randint(1, 128))
                pos = rng.randrange(len(buf))
                buf[pos:pos] = donor[d_lo:d_hi]
    return bytes(buf[:MAX_INPUT_BYTES])


def pack_batch(items: list[tuple[int, bytes]]) -> bytes:
    parts = [struct.pack("<I", len(items))]
    for kind, data in items:
        parts.append(struct.pack("<BI", kind, len(data)))
        parts.append(data)
    return b"".join(parts)


def run_batch(
    target: pathlib.Path, batch_path: pathlib.Path, items: list[tuple[int, bytes]], timeout_s: float
) -> tuple[str, str]:
    batch_path.write_bytes(pack_batch(items))
    try:
        proc = subprocess.run(
            [str(target), str(batch_path)],
            cwd=REPO_ROOT,
            env=build_env(),
            capture_output=True,
            timeout=timeout_s,
        )
    except subprocess.TimeoutExpired:
        return "timeout", "batch timed out"
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout).decode("utf-8", errors="replace").strip()
        return "crash", f"rc={proc.returncode} {msg}"
    return "ok", ""


def isolate_culprit(
    target: pathlib.Path, batch_path: pathlib.Path, items: list[tuple[int, bytes]], timeout_s: float
) -> tuple[str, tuple[int, bytes], str]:
    lo = 0
    hi = len(items)
    last_kind = "crash"
    last_msg = ""
    while hi - lo > 1:
        mid = (lo + hi) // 2
        res, msg = run_batch(target, batch_path, items[lo:mid], timeout_s)
        if res != "ok":
            last_kind = res
            last_msg = msg
            hi = mid
        else:
            lo = mid
    res, msg = run_batch(target, batch_path, [items[lo]], timeout_s)
    if res != "ok":
        return res, items[lo], msg
    return last_kind, items[lo], last_msg


def save_artifact(
    crash_dir: pathlib.Path, suite: str, kind_status: str, item: tuple[int, bytes]
) -> pathlib.Path:
    crash_dir.mkdir(parents=True, exist_ok=True)
    tkind, data = item
    framed = bytes([tkind]) + data
    digest = hashlib.sha256(framed).hexdigest()[:12]
    kname = kind_names_for_suite(suite).get(tkind, "unk")
    prefix = "timeout" if kind_status == "timeout" else "crash"
    out = crash_dir / f"{prefix}-{suite}-{kname}-{digest}.bin"
    out.write_bytes(framed)
    return out


def repro_single(
    target: pathlib.Path, suite: str, crash_file: pathlib.Path, timeout_s: float
) -> int:
    raw = crash_file.read_bytes()
    if len(raw) < 1:
        print(f"Empty artifact: {crash_file}", file=sys.stderr)
        return 2
    kind = raw[0]
    payload = raw[1:]
    kmap = kind_names_for_suite(suite)
    with tempfile.TemporaryDirectory() as td:
        bp = pathlib.Path(td) / "repro.bin"
        status, msg = run_batch(target, bp, [(kind, payload)], timeout_s)
        print(
            f"[repro] suite={suite} file={crash_file} kind={kmap.get(kind, kind)} len={len(payload)} -> {status} {msg}"
        )
        return 0 if status == "ok" else 1


def main() -> int:
    parser = argparse.ArgumentParser(
        description="24/7 fuzzer harness for kometa-fm parsers and decoders."
    )
    parser.add_argument("--suite", choices=["media", "runtime"], default="media")
    parser.add_argument("--max-iters", type=int, default=0, help="0 runs forever (24/7 mode).")
    parser.add_argument("--seed", type=int, default=20261206)
    parser.add_argument("--mode", choices=["debug", "release"], default="debug")
    parser.add_argument("--batch-size", type=int, default=DEFAULT_BATCH_SIZE)
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_S)
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument(
        "--repro", type=str, default="", help="Reproduce a single saved crash/timeout artifact."
    )
    args = parser.parse_args()

    target = (
        target_path_for_mode(args.mode, args.suite)
        if args.skip_build
        else build_target(args.mode, args.suite)
    )
    if args.repro:
        return repro_single(target, args.suite, pathlib.Path(args.repro), args.timeout)

    rng = random.Random(args.seed)
    corpus = initial_corpus(args.suite)
    crash_dir = pathlib.Path(os.environ.get("LAPTOP_CRASH_DIR", str(REPO_ROOT / "crashes")))

    iters = 0
    crashes = 0
    timeouts = 0
    started = time.monotonic()
    last_log = started
    print(
        f"[fuzz-start] suite={args.suite} mode={args.mode} seeds={len(corpus)} target={target}",
        flush=True,
    )

    with tempfile.TemporaryDirectory() as td:
        batch_path = pathlib.Path(td) / "batch.bin"
        while args.max_iters == 0 or iters < args.max_iters:
            n_items = (
                args.batch_size
                if args.max_iters == 0
                else min(args.batch_size, args.max_iters - iters)
            )
            items: list[tuple[int, bytes]] = []
            for _ in range(n_items):
                k, base = rng.choice(corpus)
                if rng.randrange(12) == 0:
                    items.append((k, base[:MAX_INPUT_BYTES]))
                else:
                    items.append((k, mutate_payload(rng, k, base, corpus, args.suite)))

            res, _ = run_batch(target, batch_path, items, args.timeout)
            if res != "ok":
                fkind_s, fitem, fmsg = isolate_culprit(target, batch_path, items, args.timeout)
                if fkind_s == "timeout":
                    timeouts += 1
                else:
                    crashes += 1
                art = save_artifact(crash_dir, args.suite, fkind_s, fitem)
                print(f"[!] {fkind_s} ({fmsg}) saved: {art}", flush=True)
            iters += n_items

            now = time.monotonic()
            if now - last_log >= 10.0 or (args.max_iters > 0 and iters >= args.max_iters):
                dt = max(now - started, 1e-6)
                print(
                    f"[fuzz] suite={args.suite} mode={args.mode} iters={iters} rate={iters / dt:.1f}/s "
                    f"crashes={crashes} timeouts={timeouts} elapsed={dt:.1f}s",
                    flush=True,
                )
                last_log = now

    return 0 if (crashes == 0 and timeouts == 0) else 1


if __name__ == "__main__":
    raise SystemExit(main())

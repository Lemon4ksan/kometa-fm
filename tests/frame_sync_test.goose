// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: frame_sync tests ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

fn append_mp3_frame(out: u8[>..]&, b1: u8, b2: u8, b3: u8, frame_len: i64) {
    out.push(0xFF);
    out.push(b1);
    out.push(b2);
    out.push(b3);
    for i in 4..frame_len {
        out.push(0x55);
    }
}

fn build_adts_header(
    protection_absent: u8,
    object_type:       u8,
    sr_idx:            u8,
    ch_cfg:            u8,
    frame_len:         u32,
    num_rdb:           u8,
) -> u8[7] {
    let b0:      u8 = 0xFF;
    let b1:      u8 = 0xF0 | (protection_absent & 0x01);
    let b2:      u8 = ((object_type & 0x03) << 6) | ((sr_idx & 0x0F) << 2) | ((ch_cfg >> 2) & 0x01);
    let len_hi:  u8 = ((frame_len >> 11) & 0x03) as u8;
    let len_mid: u8 = ((frame_len >> 3) & 0xFF) as u8;
    let len_lo:  u8 = (frame_len & 0x07) as u8;
    let b3:      u8 = ((ch_cfg & 0x03) << 6) | len_hi;
    let b4:      u8 = len_mid;
    let b5:      u8 = (len_lo << 5) | 0x1F;
    let b6:      u8 = 0xFC | (num_rdb & 0x03);
    return [b0, b1, b2, b3, b4, b5, b6];
}

fn append_adts_frame(
    out:               u8[>..]&,
    protection_absent: u8,
    object_type:       u8,
    sr_idx:            u8,
    ch_cfg:            u8,
    frame_len:         u32,
    num_rdb:           u8,
) {
    let hdr = build_adts_header(protection_absent, object_type, sr_idx, ch_cfg, frame_len, num_rdb);
    out.append(hdr);
    let total: i64 = frame_len;
    for i in 7..total {
        out.push(0x33);
    }
}

fn test_mp3_mpeg1_streams() {
    // MPEG-1 Layer III 128 kbps 44100 Hz stereo:
    // frame 0: padding=0 (417 B), frame 1: padding=1 (418 B),
    // frame 2: VBR 192 kbps 44100 Hz padding=0 (626 B, same profile_key).
    var buf: u8[>..] = [];
    append_mp3_frame(buf, 0xFB, 0x90, 0x00, 417);
    append_mp3_frame(buf, 0xFB, 0x92, 0x00, 418);
    append_mp3_frame(buf, 0xFB, 0xB0, 0x00, 626);

    let f0, s0 = kometa::frame_sync_next(buf, 0, kometa::FrameSyncMode.Streaming);
    assert(s0 == kometa::FrameSyncStatus.Found);
    assert(f0.codec == kometa::AudioCodec.Mp3);
    assert(f0.offset == 0);
    assert(f0.length == 417);
    assert(f0.sample_rate == 44100);
    assert(f0.bitrate_kbps == 128);
    assert(f0.samples == 1152);
    assert(f0.duration_us == 26122);
    assert(f0.channels == 2);

    let f1, s1 = kometa::frame_sync_next(buf, f0.offset + f0.length, kometa::FrameSyncMode.Streaming);
    assert(s1 == kometa::FrameSyncStatus.Found);
    assert(f1.offset == 417);
    assert(f1.length == 418);
    assert(f1.sample_rate == 44100);
    assert(f1.bitrate_kbps == 128);
    assert(f1.samples == 1152);
    assert(f1.duration_us == 26122);
    assert(f1.channels == 2);
    assert(f1.profile_key == f0.profile_key);

    // Final VBR frame: Streaming needs more, EndOfStream accepts.
    let f2_wait, s2_stream = kometa::frame_sync_next(buf, f1.offset + f1.length, kometa::FrameSyncMode.Streaming);
    assert(s2_stream == kometa::FrameSyncStatus.NeedMore);
    assert(f2_wait.length == 0);

    let f2, s2_eos = kometa::frame_sync_next(buf, f1.offset + f1.length, kometa::FrameSyncMode.EndOfStream);
    assert(s2_eos == kometa::FrameSyncStatus.Found);
    assert(f2.offset == 835);
    assert(f2.length == 626);
    assert(f2.bitrate_kbps == 192);
    assert(f2.profile_key == f0.profile_key);

    // MPEG-1 Layer III 320 kbps 48000 Hz stereo (960 B, 24000 us).
    var buf320: u8[>..] = [];
    append_mp3_frame(buf320, 0xFB, 0xE4, 0x00, 960);
    append_mp3_frame(buf320, 0xFB, 0xE4, 0x00, 960);

    let f320, s320 = kometa::frame_sync_next(buf320, 0, kometa::FrameSyncMode.Streaming);
    assert(s320 == kometa::FrameSyncStatus.Found);
    assert(f320.codec == kometa::AudioCodec.Mp3);
    assert(f320.offset == 0);
    assert(f320.length == 960);
    assert(f320.sample_rate == 48000);
    assert(f320.bitrate_kbps == 320);
    assert(f320.samples == 1152);
    assert(f320.duration_us == 24000);
    assert(f320.channels == 2);
}

fn test_mp3_mpeg2_and_25_streams() {
    // MPEG-2 Layer III 64 kbps 22050 Hz mono (208 B, 576 samples, 26122 us).
    var buf2: u8[>..] = [];
    append_mp3_frame(buf2, 0xF3, 0x80, 0xC0, 208);
    append_mp3_frame(buf2, 0xF3, 0x80, 0xC0, 208);

    let f0, s0 = kometa::frame_sync_next(buf2, 0, kometa::FrameSyncMode.Streaming);
    assert(s0 == kometa::FrameSyncStatus.Found);
    assert(f0.codec == kometa::AudioCodec.Mp3);
    assert(f0.offset == 0);
    assert(f0.length == 208);
    assert(f0.sample_rate == 22050);
    assert(f0.bitrate_kbps == 64);
    assert(f0.samples == 576);
    assert(f0.duration_us == 26122);
    assert(f0.channels == 1);

    // MPEG-2.5 Layer III 32 kbps 11025 Hz stereo (208 B, 576 samples, 52244 us).
    var buf25: u8[>..] = [];
    append_mp3_frame(buf25, 0xE3, 0x40, 0x00, 208);
    append_mp3_frame(buf25, 0xE3, 0x40, 0x00, 208);

    let f25, s25 = kometa::frame_sync_next(buf25, 0, kometa::FrameSyncMode.Streaming);
    assert(s25 == kometa::FrameSyncStatus.Found);
    assert(f25.codec == kometa::AudioCodec.Mp3);
    assert(f25.length == 208);
    assert(f25.sample_rate == 11025);
    assert(f25.bitrate_kbps == 32);
    assert(f25.samples == 576);
    assert(f25.duration_us == 52244);
    assert(f25.channels == 2);
    assert(f25.profile_key != f0.profile_key);
}

fn test_adts_streams() {
    // AAC ADTS LC (object_type=1), 44100 Hz (sr_idx=4), stereo (ch_cfg=2):
    // 7-byte header (protection_absent=1), 256-byte frames.
    var buf7: u8[>..] = [];
    append_adts_frame(buf7, 1, 1, 4, 2, 256, 0);
    append_adts_frame(buf7, 1, 1, 4, 2, 300, 0);

    let f0, s0 = kometa::frame_sync_next(buf7, 0, kometa::FrameSyncMode.Streaming);
    assert(s0 == kometa::FrameSyncStatus.Found);
    assert(f0.codec == kometa::AudioCodec.AacAdts);
    assert(f0.offset == 0);
    assert(f0.length == 256);
    assert(f0.sample_rate == 44100);
    assert(f0.samples == 1024);
    assert(f0.duration_us == 23219);
    assert(f0.channels == 2);

    let f1, s1 = kometa::frame_sync_next(buf7, f0.offset + f0.length, kometa::FrameSyncMode.EndOfStream);
    assert(s1 == kometa::FrameSyncStatus.Found);
    assert(f1.offset == 256);
    assert(f1.length == 300);
    assert(f1.profile_key == f0.profile_key);

    // 9-byte CRC header (protection_absent=0), 44100 Hz stereo, 2 raw data blocks (2048 samples).
    var buf9: u8[>..] = [];
    append_adts_frame(buf9, 0, 1, 4, 2, 258, 1);
    append_adts_frame(buf9, 0, 1, 4, 2, 258, 1);

    let c0, cs0 = kometa::frame_sync_next(buf9, 0, kometa::FrameSyncMode.Streaming);
    assert(cs0 == kometa::FrameSyncStatus.Found);
    assert(c0.codec == kometa::AudioCodec.AacAdts);
    assert(c0.offset == 0);
    assert(c0.length == 258);
    assert(c0.sample_rate == 44100);
    assert(c0.samples == 2048);
    assert(c0.duration_us == 46439);
    assert(c0.channels == 2);

    // 7.1 channel configuration (ch_cfg=7 -> 8 channels) at 48000 Hz (sr_idx=3).
    let hdr71 = build_adts_header(1, 1, 3, 7, 128, 0);
    let info71, ok71 = kometa::frame_parse_adts_header(hdr71, 0);
    assert(ok71);
    assert(info71.sample_rate == 48000);
    assert(info71.channels == 8);
    assert(info71.length == 128);
    assert(info71.duration_us == 21333);
}

fn test_false_sync_rejection() {
    // Plant a valid-looking MP3 header (0xFF 0xFB 0x90 0x00, L=417) inside garbage
    // prefix before two real MP3 frames (417 B + 418 B).
    var buf: u8[>..] = [];
    let prefix: u8[10] = [0x12, 0x34, 0xFF, 0xFB, 0x90, 0x00, 0xAA, 0xBB, 0xCC, 0xDD];
    buf.append(prefix);
    append_mp3_frame(buf, 0xFB, 0x90, 0x00, 417);
    append_mp3_frame(buf, 0xFB, 0x92, 0x00, 418);

    let f0, s0 = kometa::frame_sync_next(buf, 0, kometa::FrameSyncMode.Streaming);
    assert(s0 == kometa::FrameSyncStatus.Found);
    assert(f0.codec == kometa::AudioCodec.Mp3);
    assert(f0.offset == 10);
    assert(f0.length == 417);

    // Also test false ADTS sync planted before two real ADTS frames.
    var abuf: u8[>..] = [];
    let fake_adts = build_adts_header(1, 1, 4, 2, 32, 0);
    let pre: u8[2] = [0x01, 0x02];
    let mid: u8[3] = [0x03, 0x04, 0x05];
    abuf.append(pre);
    abuf.append(fake_adts);
    abuf.append(mid);
    append_adts_frame(abuf, 1, 1, 4, 2, 128, 0);
    append_adts_frame(abuf, 1, 1, 4, 2, 128, 0);

    let af0, as0 = kometa::frame_sync_next(abuf, 0, kometa::FrameSyncMode.Streaming);
    assert(as0 == kometa::FrameSyncStatus.Found);
    assert(af0.codec == kometa::AudioCodec.AacAdts);
    assert(af0.offset == 12);
    assert(af0.length == 128);

    // Profile mismatch lookahead: 44100 Hz MP3 frame followed by two 48000 Hz MP3 frames.
    // The lone 44100 Hz frame must be skipped because the next header's profile_key differs.
    var mbuf: u8[>..] = [];
    append_mp3_frame(mbuf, 0xFB, 0x90, 0x00, 417);
    append_mp3_frame(mbuf, 0xFB, 0xE4, 0x00, 960);
    append_mp3_frame(mbuf, 0xFB, 0xE4, 0x00, 960);

    let mf, ms = kometa::frame_sync_next(mbuf, 0, kometa::FrameSyncMode.Streaming);
    assert(ms == kometa::FrameSyncStatus.Found);
    assert(mf.offset == 417);
    assert(mf.sample_rate == 48000);
    assert(mf.length == 960);
}

fn test_streaming_vs_eos_boundaries() {
    // Exact single MP3 frame: NeedMore in Streaming, Found in EndOfStream.
    var single_mp3: u8[>..] = [];
    append_mp3_frame(single_mp3, 0xFB, 0x90, 0x00, 417);

    var info, st = kometa::frame_sync_next(single_mp3, 0, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.NeedMore);

    info, st = kometa::frame_sync_next(single_mp3, 0, kometa::FrameSyncMode.EndOfStream);
    assert(st == kometa::FrameSyncStatus.Found);
    assert(info.offset == 0);
    assert(info.length == 417);

    // Exact single ADTS frame: NeedMore in Streaming, Found in EndOfStream.
    var single_adts: u8[>..] = [];
    append_adts_frame(single_adts, 1, 1, 4, 2, 160, 0);

    info, st = kometa::frame_sync_next(single_adts, 0, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.NeedMore);

    info, st = kometa::frame_sync_next(single_adts, 0, kometa::FrameSyncMode.EndOfStream);
    assert(st == kometa::FrameSyncStatus.Found);
    assert(info.offset == 0);
    assert(info.length == 160);

    // Complete frame + 2 bytes of next header (419 B < 417 + 4): NeedMore in Streaming.
    var partial_next: u8[>..] = [];
    append_mp3_frame(partial_next, 0xFB, 0x90, 0x00, 417);
    let next_hdr_prefix: u8[2] = [0xFF, 0xFB];
    partial_next.append(next_hdr_prefix);
    info, st = kometa::frame_sync_next(partial_next, 0, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.NeedMore);

    // Truncated frame (200 B < 417 B): NeedMore in both modes.
    let trunc = single_mp3[..200];
    info, st = kometa::frame_sync_next(trunc, 0, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.NeedMore);
    info, st = kometa::frame_sync_next(trunc, 0, kometa::FrameSyncMode.EndOfStream);
    assert(st == kometa::FrameSyncStatus.NeedMore);

    // Trailing lone 0xFF byte: NeedMore in Streaming, Invalid in EndOfStream.
    let tail_ff: u8[3] = [0x00, 0x01, 0xFF];
    info, st = kometa::frame_sync_next(tail_ff, 0, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.NeedMore);
    info, st = kometa::frame_sync_next(tail_ff, 0, kometa::FrameSyncMode.EndOfStream);
    assert(st == kometa::FrameSyncStatus.Invalid);

    // Invalid negative start_pos and at-end start_pos.
    info, st = kometa::frame_sync_next(single_mp3, -1, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.Invalid);
    info, st = kometa::frame_sync_next(single_mp3, single_mp3.len, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.NeedMore);
}

fn test_id3v2_skip_helper() {
    // Valid ID3v2.3 tag: synchsafe body size = (2 << 7) | 1 = 257 -> total 267.
    let id3_v23: u8[10] = ['I', 'D', '3', 3, 0, 0x00, 0x00, 0x00, 0x02, 0x01];
    assert(kometa::frame_skip_id3v2_prefix(id3_v23) == 267);

    // Valid ID3v2.4 tag with footer flag (0x10): body 128 + header 10 + footer 10 = 148.
    let id3_v24_footer: u8[10] = ['I', 'D', '3', 4, 0, 0x10, 0x00, 0x00, 0x01, 0x00];
    assert(kometa::frame_skip_id3v2_prefix(id3_v24_footer) == 148);

    // Invalid tags -> 0.
    let short_tag: u8[5] = ['I', 'D', '3', 3, 0];
    assert(kometa::frame_skip_id3v2_prefix(short_tag) == 0);

    let bad_magic: u8[10] = ['I', 'D', '2', 3, 0, 0, 0, 0, 0, 10];
    assert(kometa::frame_skip_id3v2_prefix(bad_magic) == 0);

    let bad_synchsafe: u8[10] = ['I', 'D', '3', 3, 0, 0, 0, 0, 0x80, 0x01];
    assert(kometa::frame_skip_id3v2_prefix(bad_synchsafe) == 0);

    let bad_ver: u8[10] = ['I', 'D', '3', 0xFF, 0, 0, 0, 0, 0, 10];
    assert(kometa::frame_skip_id3v2_prefix(bad_ver) == 0);

    // End-to-end: ID3v2 prefix (10 header + 20 body = 30 B) + two real MP3 frames.
    var stream: u8[>..] = [];
    let tag_hdr: u8[10] = ['I', 'D', '3', 3, 0, 0, 0, 0, 0, 20];
    stream.append(tag_hdr);
    for i in 20 {
        stream.push(0x41);
    }
    append_mp3_frame(stream, 0xFB, 0x90, 0x00, 417);
    append_mp3_frame(stream, 0xFB, 0x90, 0x00, 417);

    let skip = kometa::frame_skip_id3v2_prefix(stream);
    assert(skip == 30);
    let f, st = kometa::frame_sync_next(stream, skip, kometa::FrameSyncMode.Streaming);
    assert(st == kometa::FrameSyncStatus.Found);
    assert(f.offset == 30);
    assert(f.length == 417);
}

fn test_malformed_headers() {
    // MP3 reserved bitrate index 0xF.
    let mp3_bad_br: u8[4] = [0xFF, 0xFB, 0xF0, 0x00];
    var info, ok = kometa::frame_parse_mp3_header(mp3_bad_br, 0);
    assert(!ok);

    // MP3 free bitrate index 0x0.
    let mp3_free_br: u8[4] = [0xFF, 0xFB, 0x00, 0x00];
    info, ok = kometa::frame_parse_mp3_header(mp3_free_br, 0);
    assert(!ok);

    // MP3 reserved sample rate index 0x3.
    let mp3_bad_sr: u8[4] = [0xFF, 0xFB, 0x9C, 0x00];
    info, ok = kometa::frame_parse_mp3_header(mp3_bad_sr, 0);
    assert(!ok);

    // MP3 reserved MPEG version 01 (0xEB = 1110_1011).
    let mp3_bad_ver: u8[4] = [0xFF, 0xEB, 0x90, 0x00];
    info, ok = kometa::frame_parse_mp3_header(mp3_bad_ver, 0);
    assert(!ok);

    // MP3 wrong layer (Layer II: 0xFD = 1111_1101).
    let mp3_layer2: u8[4] = [0xFF, 0xFD, 0x90, 0x00];
    info, ok = kometa::frame_parse_mp3_header(mp3_layer2, 0);
    assert(!ok);

    // ADTS aac_frame_length < 7 (length = 6, protection_absent = 1).
    let adts_too_short = build_adts_header(1, 1, 4, 2, 6, 0);
    info, ok = kometa::frame_parse_adts_header(adts_too_short, 0);
    assert(!ok);

    // ADTS aac_frame_length < 9 with CRC (length = 8, protection_absent = 0).
    let adts_crc_short = build_adts_header(0, 1, 4, 2, 8, 0);
    info, ok = kometa::frame_parse_adts_header(adts_crc_short, 0);
    assert(!ok);

    // ADTS reserved sample rate index 13 and 15.
    let adts_sr13 = build_adts_header(1, 1, 13, 2, 128, 0);
    info, ok = kometa::frame_parse_adts_header(adts_sr13, 0);
    assert(!ok);

    let adts_sr15 = build_adts_header(1, 1, 15, 2, 128, 0);
    info, ok = kometa::frame_parse_adts_header(adts_sr15, 0);
    assert(!ok);

    // ADTS non-zero layer bits (0xF3 has layer = 01).
    var adts_bad_layer = build_adts_header(1, 1, 4, 2, 128, 0);
    adts_bad_layer[1] = 0xF3;
    info, ok = kometa::frame_parse_adts_header(adts_bad_layer, 0);
    assert(!ok);
    assert(info.length == 0);

    // Pure garbage buffer returns Invalid.
    let garbage: u8[64] = [0x42; 64];
    let g_info, st_garb = kometa::frame_sync_next(garbage, 0, kometa::FrameSyncMode.Streaming);
    assert(st_garb == kometa::FrameSyncStatus.Invalid);
    assert(g_info.length == 0);
}

fn main() {
    test_mp3_mpeg1_streams();
    test_mp3_mpeg2_and_25_streams();
    test_adts_streams();
    test_false_sync_rejection();
    test_streaming_vs_eos_boundaries();
    test_id3v2_skip_helper();
    test_malformed_headers();
    print("frame_sync tests ok");
}

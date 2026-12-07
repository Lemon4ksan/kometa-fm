// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: player deck_source tests ok
import std;
import kometa from "..";

var g_file: u8[262144] = [0; 262144];
var g_pcm:  f32[16384] = [0.0; 16384];

fn push_le_u16<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
}

fn push_le_u32<B>(out: B&, v: u32) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
}

fn push_be_u16<B>(out: B&, v: u16) {
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_be_u32<B>(out: B&, v: u32) {
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn patch_be_u32_arr(buf: u8[:], pos: i64, v: u32) {
    buf[pos] = ((v >> 24) & 0xFF) as! u8;
    buf[pos + 1] = ((v >> 16) & 0xFF) as! u8;
    buf[pos + 2] = ((v >> 8) & 0xFF) as! u8;
    buf[pos + 3] = (v & 0xFF) as! u8;
}

fn patch_le_u32_arr(buf: u8[:], pos: i64, v: u32) {
    buf[pos] = (v & 0xFF) as! u8;
    buf[pos + 1] = ((v >> 8) & 0xFF) as! u8;
    buf[pos + 2] = ((v >> 16) & 0xFF) as! u8;
    buf[pos + 3] = ((v >> 24) & 0xFF) as! u8;
}

fn approx_f32(a: f32, b: f32, tol: f32) -> bool {
    let d = a - b;
    let mag = if d < 0.0 { -d } else { d };
    return mag <= tol;
}

// Drives `ds` through `ReadNeed` cycles from `file[..file_len]` using bounded reads <= `max_read`.
fn pump_reads_until_ready(
    ds:       kometa::DeckSource&,
    dec:      kometa_codec::AudioDecoder&,
    file:     const u8[:],
    file_len: i64,
    max_read: i64,
    st_in:    kometa::DeckSourceStatus,
) {
    var st = st_in;
    var loops: i64 = 0;
    while st == kometa::DeckSourceStatus.NeedRead {
        loops += 1;
        assert(loops < 65536);
        let nd = ds.need();
        assert(nd.offset >= 0 && nd.offset < file_len);
        var take = nd.max_bytes;
        if take > max_read {
            take = max_read;
        }
        if take < 1 {
            take = 1;
        }
        if nd.offset + take > file_len {
            take = file_len - nd.offset;
        }
        st = ds.feed_read(dec, nd.offset, file[nd.offset..nd.offset + take]);
    }
    assert(st == kometa::DeckSourceStatus.Ready);
}

fn step_with_reads(
    ds:       kometa::DeckSource&,
    dec:      kometa_codec::AudioDecoder&,
    file:     const u8[:],
    file_len: i64,
    max_read: i64,
    out_pcm:  f32[:],
) -> kometa_codec::DecodeResult, kometa::DeckSourceStatus {
    var loops: i64 = 0;
    loop {
        loops += 1;
        assert(loops < 4096);
        let res, st = ds.step(dec, out_pcm);
        if st == kometa::DeckSourceStatus.NeedRead {
            pump_reads_until_ready(ds, dec, file, file_len, max_read, st);
            continue;
        }
        return res, st;
    }
}

// ---- Test 1: WAV with oversized JUNK chunk + O(1) seek ---------------------

fn test_wav_chunked_and_seek() {
    var pos: i64 = 0;
    // RIFF .... WAVE
    g_file[0] = 'R'; g_file[1] = 'I'; g_file[2] = 'F'; g_file[3] = 'F';
    g_file[8] = 'W'; g_file[9] = 'A'; g_file[10] = 'V'; g_file[11] = 'E';
    pos = 12;

    // 70 KiB JUNK chunk before fmt & data (larger than 64 KiB initial probe!)
    let junk_len: i64 = 70000;
    g_file[pos] = 'J'; g_file[pos + 1] = 'U'; g_file[pos + 2] = 'N'; g_file[pos + 3] = 'K';
    patch_le_u32_arr(g_file[..], pos + 4, junk_len as! u32);
    pos += 8;
    for i in junk_len {
        g_file[pos + i] = 0;
    }
    pos += junk_len;

    // fmt chunk: PCM stereo 48000 Hz 16-bit
    g_file[pos] = 'f'; g_file[pos + 1] = 'm'; g_file[pos + 2] = 't'; g_file[pos + 3] = ' ';
    patch_le_u32_arr(g_file[..], pos + 4, 16);
    pos += 8;
    g_file[pos] = 1; g_file[pos + 1] = 0; // PCM
    g_file[pos + 2] = 2; g_file[pos + 3] = 0; // 2 ch
    patch_le_u32_arr(g_file[..], pos + 4, 48000);
    patch_le_u32_arr(g_file[..], pos + 8, 48000 * 4);
    g_file[pos + 12] = 4; g_file[pos + 13] = 0; // block_align = 4
    g_file[pos + 14] = 16; g_file[pos + 15] = 0; // 16-bit
    pos += 16;

    // data chunk: 4800 frames (100 ms) with deterministic frame-index ramp
    let total_frames: i64 = 4800;
    let data_bytes:   i64 = total_frames * 4;
    g_file[pos] = 'd'; g_file[pos + 1] = 'a'; g_file[pos + 2] = 't'; g_file[pos + 3] = 'a';
    patch_le_u32_arr(g_file[..], pos + 4, data_bytes as! u32);
    pos += 8;
    for f in total_frames {
        let l: i16 = ((f % 3000) * 5) as! i16;
        let r: i16 = -l;
        g_file[pos + f * 4] = (l & 0xFF) as! u8;
        g_file[pos + f * 4 + 1] = ((l >> 8) & 0xFF) as! u8;
        g_file[pos + f * 4 + 2] = (r & 0xFF) as! u8;
        g_file[pos + f * 4 + 3] = ((r >> 8) & 0xFF) as! u8;
    }
    pos += data_bytes;
    patch_le_u32_arr(g_file[..], 4, (pos - 8) as! u32);

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 1024, kometa::DeckSourceStatus.NeedRead);

    let info = ds.info();
    assert(info.format == kometa_codec::AudioFormat.Wav);
    assert(info.sample_rate == 48000 && info.channels == 2);
    assert(info.total_frames == 4800 && info.duration_ms == 100);
    assert(info.seekable);

    // Seek to 50 ms -> frame 2400 -> sample l = (2400 % 3000) * 5 = 12000 -> 12000/32768
    let sst = ds.seek_to_ms(dec, 50);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 1024, sst);
    assert(ds.position_frames(dec) == 2400);

    var rem_frames: i64 = 0;
    var first = true;
    loop {
        let res, st = step_with_reads(ds, dec, g_file[..], pos, 1024, g_pcm[..]);
        if st == kometa::DeckSourceStatus.Eos { break; }
        assert(st == kometa::DeckSourceStatus.PcmFrame);
        if first {
            let exp_l: f32 = 12000.0 / 32768.0;
            assert(approx_f32(g_pcm[0], exp_l, 1e-5));
            assert(approx_f32(g_pcm[1], -exp_l, 1e-5));
            first = false;
        }
        rem_frames += res.frames_written;
    }
    assert(rem_frames == 2400);
}

// ---- Test 2: FLAC with 80KB PADDING + no SEEKTABLE bisection seek --------

fn flac_push_utf8(dst: u8[:], pos: i64&, num: u64) {
    if num < 0x80 {
        dst[pos] = num as! u8;
        pos += 1;
    } else if num < 0x800 {
        dst[pos] = (0xC0 | ((num >> 6) & 0x1F)) as! u8;
        dst[pos + 1] = (0x80 | (num & 0x3F)) as! u8;
        pos += 2;
    } else {
        dst[pos] = (0xE0 | ((num >> 12) & 0x0F)) as! u8;
        dst[pos + 1] = (0x80 | ((num >> 6) & 0x3F)) as! u8;
        dst[pos + 2] = (0x80 | (num & 0x3F)) as! u8;
        pos += 3;
    }
}

fn test_flac_padding_and_bisect() {
    var pos: i64 = 0;
    g_file[0] = 'f'; g_file[1] = 'L'; g_file[2] = 'a'; g_file[3] = 'C';
    pos = 4;

    // STREAMINFO (34 bytes): bs=480, sr=48000, ch=1 (mono), bps=16, total=48000 (100 frames * 480)
    // Wait: RFC 9639 bs_code 7 = 16-bit (block_size - 1) works cleanly with any block size <= 65536
    g_file[pos] = 0x00; g_file[pos + 1] = 0; g_file[pos + 2] = 0; g_file[pos + 3] = 34;
    pos += 4;
    for i in 34 { g_file[pos + i] = 0; }
    // min_bs=480, max_bs=480
    g_file[pos] = 1; g_file[pos + 1] = 224;
    g_file[pos + 2] = g_file[pos]; g_file[pos + 3] = g_file[pos + 1];
    // sr=48000 (0x0BB80) << 12 | ch-1=0 << 9 | bps-1=15 << 4 | total_hi=0
    // Byte 10..13: sr(20b) | ch_m1(3b=0) | bps_m1(5b=15) | total_hi(4b=0)
    let packed_hdr: u32 = ((48000 as u32) << 12) | (15 << 4);
    patch_be_u32_arr(g_file[..], pos + 10, packed_hdr);
    patch_be_u32_arr(g_file[..], pos + 14, 48000);
    pos += 34;

    // 80 KiB PADDING metadata block (last=1)
    let pad_len: i64 = 80000;
    g_file[pos] = 0x81;
    g_file[pos + 1] = ((pad_len >> 16) & 0xFF) as! u8;
    g_file[pos + 2] = ((pad_len >> 8) & 0xFF) as! u8;
    g_file[pos + 3] = (pad_len & 0xFF) as! u8;
    pos += 4;
    for i in pad_len { g_file[pos + i] = 0; }
    pos += pad_len;

    // Append 100 CONSTANT 16-bit mono frames (each padded? ~12 bytes + CRC16) = 48000 samples (1000 ms)
    for f in 100 {
        let f_start = pos;
        g_file[pos] = 0xFF;
        g_file[pos + 1] = 0xF8;
        // bs_code=7 (16-bit block_size-1), sr_code=10 (48000) -> 0x7A
        g_file[pos + 2] = 0x7A;
        // ch_assign=0 (mono), ss_code=4 (16-bit) -> 0x08
        g_file[pos + 3] = 0x08;
        pos += 4;
        flac_push_utf8(g_file[..], pos, f as! u64);
        g_file[pos] = 1;
        g_file[pos + 1] = 223;
        pos += 2;
        g_file[pos] = kometa_codec::flac_crc8(g_file[f_start..pos]);
        pos += 1;
        // Subframe CONSTANT (type 0) -> header byte 0x00, 16-bit value = (f + 1) * 100
        g_file[pos] = 0x00;
        let sample_val: i16 = ((f + 1) * 100) as! i16;
        g_file[pos + 1] = ((sample_val >> 8) & 0xFF) as! u8;
        g_file[pos + 2] = (sample_val & 0xFF) as! u8;
        pos += 3;
        let crc16 = kometa_codec::flac_crc16(g_file[f_start..pos]);
        g_file[pos] = (crc16 >> 8) as! u8;
        g_file[pos + 1] = (crc16 & 0xFF) as! u8;
        pos += 2;
    }

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, kometa::DeckSourceStatus.NeedRead);

    let info = ds.info();
    assert(info.format == kometa_codec::AudioFormat.Flac);
    assert(info.sample_rate == 48000 && info.channels == 1);
    assert(info.total_frames == 48000 && info.duration_ms == 1000);
    assert(info.seekable);

    // Seek to 500 ms -> frame 24000 (exactly start of FLAC frame 50 -> val 5100)
    let sst = ds.seek_to_ms(dec, 500);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, sst);

    var rem: i64 = 0;
    var first = true;
    loop {
        let res, st = step_with_reads(ds, dec, g_file[..], pos, 4096, g_pcm[..]);
        if st == kometa::DeckSourceStatus.Eos { break; }
        assert(st == kometa::DeckSourceStatus.PcmFrame);
        if first {
            let exp: f32 = 5100.0 / 32768.0;
            assert(approx_f32(g_pcm[0], exp, 1e-5));
            first = false;
        }
        rem += res.frames_written;
    }
    assert(rem == 24000);
}

// ---- Test 3: MP3 with large ID3v2 + CBR duration & seek --------------------

const VEC_MP3_ONE_FRAME: u8[209] = [
    0xFF, 0xFB, 0x52, 0x64, 0x72, 0x0F, 0x10, 0x00, 0x00, 0x69, 0x00, 0x00, 0x00, 0x08, 0x2C, 0x21,
    0x19, 0xAD, 0x67, 0xD8, 0x15, 0x00, 0x00, 0x01, 0xA4, 0x00, 0x00, 0x00, 0x20, 0xA3, 0x84, 0xE8,
    0x35, 0x8E, 0xE0, 0x4E, 0x89, 0x22, 0x48, 0x92, 0x24, 0x98, 0x98, 0x98, 0x98, 0x99, 0x19, 0x19,
    0x19, 0x19, 0x1F, 0x2E, 0x5C, 0xB9, 0x6A, 0xD5, 0xAB, 0x56, 0xAD, 0x5A, 0xB5, 0x6B, 0x4B, 0x97,
    0x2E, 0x5C, 0xB9, 0xEB, 0x04, 0x82, 0x82, 0x82, 0x82, 0x85, 0x05, 0x05, 0x05, 0x04, 0x82, 0x82,
    0x82, 0x82, 0x85, 0x05, 0x05, 0x05, 0x15, 0x05, 0x05, 0x05, 0x4C, 0x41, 0x4D, 0x45, 0x33, 0x2E,
    0x31, 0x30, 0x30, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
    0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
    0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
    0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
    0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
    0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
    0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA,
    0xAA,
];

fn test_mp3_large_id3_and_seek() {
    // ID3v2.4 header with synchsafe size 32768 = (0x00 << 21)|(0x02 << 14)|(0x00 << 7)|0x00 -> total 32778 bytes
    g_file[0] = 'I'; g_file[1] = 'D'; g_file[2] = '3';
    g_file[3] = 4; g_file[4] = 0; g_file[5] = 0;
    g_file[6] = 0x00; g_file[7] = 0x02; g_file[8] = 0x00; g_file[9] = 0x00;
    for i in 32768 { g_file[10 + i] = 0; }
    var pos: i64 = 32778;

    // 40 frames of MP3 (~1044 ms at 44100 Hz)
    for _ in 40 {
        for j in 209 {
            g_file[pos + j] = VEC_MP3_ONE_FRAME[j];
        }
        pos += 209;
    }

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 2048, kometa::DeckSourceStatus.NeedRead);

    let info = ds.info();
    assert(info.format == kometa_codec::AudioFormat.Mp3);
    assert(info.sample_rate == 44100 && info.channels == 2);
    assert(info.duration_ms > 900 && info.seekable);

    let sst = ds.seek_to_ms(dec, 500);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 2048, sst);
    let res, st = step_with_reads(ds, dec, g_file[..], pos, 2048, g_pcm[..]);
    assert(st == kometa::DeckSourceStatus.PcmFrame && res.frames_written > 0);
}

// ---- Test 4: Ogg Opus > 64KB tail duration + bisection seek ---------------

fn write_ogg_page(dst: u8[:], pos: i64&, flags: u8, granule: u64, serial: u32, seq: u32, pkts: const u8[:], seg_len: i64, n_segs: i64) {
    let p0 = pos;
    dst[pos] = 'O'; dst[pos + 1] = 'g'; dst[pos + 2] = 'g'; dst[pos + 3] = 'S';
    dst[pos + 4] = 0;
    dst[pos + 5] = flags;
    patch_le_u32_arr(dst, pos + 6, (granule & 0xFFFF_FFFF) as! u32);
    patch_le_u32_arr(dst, pos + 10, (granule >> 32) as! u32);
    patch_le_u32_arr(dst, pos + 14, serial);
    patch_le_u32_arr(dst, pos + 18, seq);
    patch_le_u32_arr(dst, pos + 22, 0);
    dst[pos + 26] = n_segs as! u8;
    pos += 27;
    for s in n_segs {
        dst[pos + s] = seg_len as! u8;
    }
    pos += n_segs;
    for s in n_segs {
        for j in seg_len {
            dst[pos + j] = pkts[j];
        }
        pos += seg_len;
    }
    let crc = kometa::ogg_crc32(dst[p0..pos]);
    patch_le_u32_arr(dst, p0 + 22, crc);
}

fn test_ogg_opus_tail_and_bisect() {
    var pos: i64 = 0;
    let opus_head: u8[19] = [
        'O', 'p', 'u', 's', 'H', 'e', 'a', 'd',
        1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0,
    ];
    let opus_tags: u8[16] = [
        'O', 'p', 'u', 's', 'T', 'a', 'g', 's',
        0, 0, 0, 0, 0, 0, 0, 0,
    ];
    write_ogg_page(g_file[..], pos, 0x02, 0, 0xCAFEBABE, 0, opus_head[..], 19, 1);
    write_ogg_page(g_file[..], pos, 0x00, 0, 0xCAFEBABE, 1, opus_tags[..], 16, 1);

    // 700 Ogg pages each holding 20 Opus packets of 3 bytes [0xFC, 0xFF, 0xFE] -> 107 bytes/page -> ~75 KB total
    // Each page = 20 * 960 = 19200 samples -> total ~ 280s (> 64KB forces tail read + bisection!)
    let opus_sil: u8[3] = [0xFC, 0xFF, 0xFE];
    var gran: u64 = 0;
    for pg in 700 {
        gran += 20 * 960;
        let fl: u8 = if pg == 699 { 0x04 } else { 0x00 };
        write_ogg_page(g_file[..], pos, fl, gran, 0xCAFEBABE, (pg + 2) as! u32, opus_sil[..], 3, 20);
    }

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 2048, kometa::DeckSourceStatus.NeedRead);

    let info = ds.info();
    assert(info.format == kometa_codec::AudioFormat.OggOpus);
    assert(info.sample_rate == 48000 && info.channels == 2);
    assert(info.total_frames == gran);
    assert(info.seekable);

    // Bisection seek to 140s (halfway through 75 KB file)
    let sst = ds.seek_to_ms(dec, 140000);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 2048, sst);
    let res, st = step_with_reads(ds, dec, g_file[..], pos, 2048, g_pcm[..]);
    assert(st == kometa::DeckSourceStatus.PcmFrame && res.frames_written > 0);
}

// ---- Test 5: MP4/M4A with mdat BEFORE moov (`AfterMdat`) + table seek -----

fn mp4_push_be_u32(dst: u8[:], pos: i64&, v: u32) {
    patch_be_u32_arr(dst, pos, v);
    pos += 4;
}

fn mp4_push_be_u16(dst: u8[:], pos: i64&, v: u16) {
    dst[pos] = ((v >> 8) & 0xFF) as! u8;
    dst[pos + 1] = (v & 0xFF) as! u8;
    pos += 2;
}

fn mp4_begin(dst: u8[:], pos: i64&, tag: const u8[:]) -> i64 {
    let s = pos;
    mp4_push_be_u32(dst, pos, 0);
    for i in 4 {
        dst[pos + i] = tag[i];
    }
    pos += 4;
    return s;
}

fn mp4_end(dst: u8[:], pos: i64, start: i64) {
    patch_be_u32_arr(dst, start, (pos - start) as! u32);
}

fn mp4_fullbox(dst: u8[:], pos: i64&) {
    mp4_push_be_u32(dst, pos, 0);
}

fn test_mp4_after_mdat_and_seek() {
    var pos: i64 = 0;

    // ftyp ("M4A ")
    let ft = mp4_begin(g_file[..], pos, "ftyp");
    for c in "M4A " { g_file[pos] = c; pos += 1; }
    mp4_push_be_u32(g_file[..], pos, 0);
    for c in "M4A isom" { g_file[pos] = c; pos += 1; }
    mp4_end(g_file[..], pos, ft);

    // 70 KiB free box forcing probe to jump past 64 KiB head window
    let fr = mp4_begin(g_file[..], pos, "free");
    for i in 70000 { g_file[pos + i] = 0; }
    pos += 70000;
    mp4_end(g_file[..], pos, fr);

    // mdat BEFORE moov (`AfterMdat`) carrying 50 Opus packets (50 * 960 = 48000 samples = 1000 ms)
    let md = mp4_begin(g_file[..], pos, "mdat");
    let mdat_data_off = pos;
    let pkt: u8[3] = [0xFC, 0xFF, 0xFE];
    for _ in 50 {
        for j in 3 { g_file[pos + j] = pkt[j]; }
        pos += 3;
    }
    mp4_end(g_file[..], pos, md);

    // moov at EOF
    let mv = mp4_begin(g_file[..], pos, "moov");
    let mvhd = mp4_begin(g_file[..], pos, "mvhd");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000);
    mp4_push_be_u32(g_file[..], pos, 48000);
    for i in 80 { g_file[pos + i] = 0; }
    pos += 80;
    mp4_end(g_file[..], pos, mvhd);

    let trk = mp4_begin(g_file[..], pos, "trak");
    let tkhd = mp4_begin(g_file[..], pos, "tkhd");
    g_file[pos] = 0; g_file[pos + 1] = 0; g_file[pos + 2] = 0; g_file[pos + 3] = 7; pos += 4;
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000);
    for i in 60 { g_file[pos + i] = 0; }
    pos += 60;
    mp4_end(g_file[..], pos, tkhd);

    let mdia = mp4_begin(g_file[..], pos, "mdia");
    let mdhd = mp4_begin(g_file[..], pos, "mdhd");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000);
    mp4_push_be_u32(g_file[..], pos, 48000);
    mp4_push_be_u16(g_file[..], pos, 0x55C4);
    mp4_push_be_u16(g_file[..], pos, 0);
    mp4_end(g_file[..], pos, mdhd);

    let hdlr = mp4_begin(g_file[..], pos, "hdlr");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    for c in "soun" { g_file[pos] = c; pos += 1; }
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    for c in "snd" { g_file[pos] = c; pos += 1; }
    g_file[pos] = 0; pos += 1;
    mp4_end(g_file[..], pos, hdlr);

    let minf = mp4_begin(g_file[..], pos, "minf");
    let stbl = mp4_begin(g_file[..], pos, "stbl");

    let stsd = mp4_begin(g_file[..], pos, "stsd");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 1);
    let opbox = mp4_begin(g_file[..], pos, "Opus");
    for i in 6 { g_file[pos + i] = 0; } pos += 6;
    mp4_push_be_u16(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u16(g_file[..], pos, 2);
    mp4_push_be_u16(g_file[..], pos, 16);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000 << 16);
    let dops = mp4_begin(g_file[..], pos, "dOps");
    g_file[pos] = 0; g_file[pos + 1] = 2; pos += 2; // ver=0, ch=2
    mp4_push_be_u16(g_file[..], pos, 0);           // pre_skip=0
    mp4_push_be_u32(g_file[..], pos, 48000);       // input_sr
    mp4_push_be_u16(g_file[..], pos, 0);           // gain
    g_file[pos] = 0; pos += 1;                     // mapping=0
    mp4_end(g_file[..], pos, dops);
    mp4_end(g_file[..], pos, opbox);
    mp4_end(g_file[..], pos, stsd);

    let stts = mp4_begin(g_file[..], pos, "stts");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 50);
    mp4_push_be_u32(g_file[..], pos, 960);
    mp4_end(g_file[..], pos, stts);

    let stsc = mp4_begin(g_file[..], pos, "stsc");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 50);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_end(g_file[..], pos, stsc);

    let stsz = mp4_begin(g_file[..], pos, "stsz");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 3);
    mp4_push_be_u32(g_file[..], pos, 50);
    mp4_end(g_file[..], pos, stsz);

    let stco = mp4_begin(g_file[..], pos, "stco");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, mdat_data_off as! u32);
    mp4_end(g_file[..], pos, stco);

    mp4_end(g_file[..], pos, stbl);
    mp4_end(g_file[..], pos, minf);
    mp4_end(g_file[..], pos, mdia);
    mp4_end(g_file[..], pos, trk);
    mp4_end(g_file[..], pos, mv);

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 2048, kometa::DeckSourceStatus.NeedRead);

    let info = ds.info();
    assert(info.format == kometa_codec::AudioFormat.OggOpus);
    assert(info.sample_rate == 48000 && info.channels == 2);
    assert(info.total_frames == 48000 && info.duration_ms == 1000);
    assert(info.seekable);

    // Seek to 500 ms -> frame 24000 -> remaining 25 packets * 960 = 24000 frames
    let sst = ds.seek_to_ms(dec, 500);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 2048, sst);

    var rem: i64 = 0;
    loop {
        let res, st = step_with_reads(ds, dec, g_file[..], pos, 2048, g_pcm[..]);
        if st == kometa::DeckSourceStatus.Eos { break; }
        assert(st == kometa::DeckSourceStatus.PcmFrame);
        rem += res.frames_written;
    }
    assert(rem == 24000);
}

// ---- Test 6: WebM with SeekHead + Cues at EOF (> 64KB beyond Clusters) ----

fn w_push_id(dst: u8[:], pos: i64&, id: u32) {
    if id <= 0xFF {
        dst[pos] = id as! u8;
        pos += 1;
    } else if id <= 0xFFFF {
        mp4_push_be_u16(dst, pos, id as! u16);
    } else if id <= 0xFFFFFF {
        dst[pos] = ((id >> 16) & 0xFF) as! u8;
        dst[pos + 1] = ((id >> 8) & 0xFF) as! u8;
        dst[pos + 2] = (id & 0xFF) as! u8;
        pos += 3;
    } else {
        mp4_push_be_u32(dst, pos, id);
    }
}

fn w_push_vint(dst: u8[:], pos: i64&, v: u64) {
    if v < 0x7F {
        dst[pos] = (0x80 | v) as! u8;
        pos += 1;
    } else if v < 0x3FFF {
        mp4_push_be_u16(dst, pos, (0x4000 | v) as! u16);
    } else {
        dst[pos] = (0x10 | ((v >> 24) & 0x0F)) as! u8;
        dst[pos + 1] = ((v >> 16) & 0xFF) as! u8;
        dst[pos + 2] = ((v >> 8) & 0xFF) as! u8;
        dst[pos + 3] = (v & 0xFF) as! u8;
        pos += 4;
    }
}

fn w_begin(dst: u8[:], pos: i64&, id: u32) -> i64 {
    w_push_id(dst, pos, id);
    let sz = pos;
    mp4_push_be_u32(dst, pos, 0);
    return sz;
}

fn w_end(dst: u8[:], pos: i64, sz: i64) {
    let payload: u32 = (pos - (sz + 4)) as! u32;
    patch_be_u32_arr(dst, sz, 0x1000_0000 | payload);
}

fn w_uint(dst: u8[:], pos: i64&, id: u32, v: u64) {
    w_push_id(dst, pos, id);
    if v <= 0xFF {
        w_push_vint(dst, pos, 1);
        dst[pos] = v as! u8;
        pos += 1;
    } else if v <= 0xFFFF {
        w_push_vint(dst, pos, 2);
        mp4_push_be_u16(dst, pos, v as! u16);
    } else {
        w_push_vint(dst, pos, 4);
        mp4_push_be_u32(dst, pos, v as! u32);
    }
}

fn test_webm_seekhead_cues_at_eof() {
    var pos: i64 = 0;

    // EBML header ("webm")
    let e = w_begin(g_file[..], pos, kometa::WEBM_ID_EBML);
    w_push_id(g_file[..], pos, kometa::WEBM_ID_DOC_TYPE);
    w_push_vint(g_file[..], pos, 4);
    for c in "webm" { g_file[pos] = c; pos += 1; }
    w_end(g_file[..], pos, e);

    // Segment
    w_push_id(g_file[..], pos, kometa::WEBM_ID_SEGMENT);
    let seg_sz_pos = pos;
    mp4_push_be_u32(g_file[..], pos, 0);
    let seg_data_start = pos;

    // SeekHead (placeholder offset to Cues patched once Cues offset is known)
    let sh = w_begin(g_file[..], pos, kometa::WEBM_ID_SEEK_HEAD);
    let sk = w_begin(g_file[..], pos, 0x4DBB);
    w_uint(g_file[..], pos, 0x53AB, kometa::WEBM_ID_CUES);
    w_push_id(g_file[..], pos, 0x53AC);
    w_push_vint(g_file[..], pos, 4);
    let seek_cues_val_pos = pos;
    mp4_push_be_u32(g_file[..], pos, 0);
    w_end(g_file[..], pos, sk);
    w_end(g_file[..], pos, sh);

    // Info: TimecodeScale = 1_000_000 (1 ms/tick), Duration = 200.0 ms
    let inf = w_begin(g_file[..], pos, kometa::WEBM_ID_INFO);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TIMECODE_SCALE, 1_000_000);
    // Duration f32/f64? Wait: IEEE-754 f64 200.0 = 0x4069_0000_0000_0000
    w_push_id(g_file[..], pos, kometa::WEBM_ID_DURATION);
    w_push_vint(g_file[..], pos, 8);
    mp4_push_be_u32(g_file[..], pos, 0x40690000);
    mp4_push_be_u32(g_file[..], pos, 0x00000000);
    w_end(g_file[..], pos, inf);

    // Tracks: Track 1 A_OPUS with 19-byte OpusHead
    let opus_head: u8[19] = [
        'O', 'p', 'u', 's', 'H', 'e', 'a', 'd',
        1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0,
    ];
    let trks = w_begin(g_file[..], pos, kometa::WEBM_ID_TRACKS);
    let te = w_begin(g_file[..], pos, kometa::WEBM_ID_TRACK_ENTRY);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TRACK_NUMBER, 1);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TRACK_TYPE, 2);
    w_push_id(g_file[..], pos, kometa::WEBM_ID_CODEC_ID);
    w_push_vint(g_file[..], pos, 6);
    for c in "A_OPUS" { g_file[pos] = c; pos += 1; }
    w_push_id(g_file[..], pos, kometa::WEBM_ID_CODEC_PRIVATE);
    w_push_vint(g_file[..], pos, 19);
    for j in 19 { g_file[pos + j] = opus_head[j]; }
    pos += 19;
    let aud = w_begin(g_file[..], pos, kometa::WEBM_ID_AUDIO);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CHANNELS, 2);
    w_end(g_file[..], pos, aud);
    w_end(g_file[..], pos, te);
    w_end(g_file[..], pos, trks);

    // Cluster 0 at t=0..80ms (4 SimpleBlocks * 20ms) + 70KB Void + Cluster 1 at t=100..200ms (5 SimpleBlocks * 20ms)
    let cl0_off = pos;
    let cl0 = w_begin(g_file[..], pos, kometa::WEBM_ID_CLUSTER);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TIMECODE, 0);
    for blk in 5 {
        let sb = w_begin(g_file[..], pos, kometa::WEBM_ID_SIMPLE_BLOCK);
        g_file[pos] = 0x81; pos += 1; // track 1 vint
        mp4_push_be_u16(g_file[..], pos, (blk * 20) as! u16); // rel tc
        g_file[pos] = 0x80; pos += 1;
        g_file[pos] = 0xFC; g_file[pos + 1] = 0xFF; g_file[pos + 2] = 0xFE; pos += 3;
        w_end(g_file[..], pos, sb);
    }
    w_end(g_file[..], pos, cl0);

    // Large Void spacer inside Segment so Cluster 1 & Cues are beyond initial 64 KiB read!
    let vd = w_begin(g_file[..], pos, kometa::WEBM_ID_VOID);
    for i in 70000 { g_file[pos + i] = 0; }
    pos += 70000;
    w_end(g_file[..], pos, vd);

    let cl1_off = pos;
    let cl1 = w_begin(g_file[..], pos, kometa::WEBM_ID_CLUSTER);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TIMECODE, 100);
    for blk in 5 {
        let sb = w_begin(g_file[..], pos, kometa::WEBM_ID_SIMPLE_BLOCK);
        g_file[pos] = 0x81; pos += 1;
        mp4_push_be_u16(g_file[..], pos, (blk * 20) as! u16);
        g_file[pos] = 0x80; pos += 1;
        g_file[pos] = 0xFC; g_file[pos + 1] = 0xFF; g_file[pos + 2] = 0xFE; pos += 3;
        w_end(g_file[..], pos, sb);
    }
    w_end(g_file[..], pos, cl1);

    // Cues at EOF
    let cues_off = pos;
    patch_be_u32_arr(g_file[..], seek_cues_val_pos, (cues_off - seg_data_start) as! u32);
    let cues = w_begin(g_file[..], pos, kometa::WEBM_ID_CUES);
    let cp0 = w_begin(g_file[..], pos, kometa::WEBM_ID_CUE_POINT);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CUE_TIME, 0);
    let ctp0 = w_begin(g_file[..], pos, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CUE_TRACK, 1);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CUE_CLUSTER_POS, (cl0_off - seg_data_start) as! u64);
    w_end(g_file[..], pos, ctp0);
    w_end(g_file[..], pos, cp0);
    let cp1 = w_begin(g_file[..], pos, kometa::WEBM_ID_CUE_POINT);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CUE_TIME, 100);
    let ctp1 = w_begin(g_file[..], pos, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CUE_TRACK, 1);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CUE_CLUSTER_POS, (cl1_off - seg_data_start) as! u64);
    w_end(g_file[..], pos, ctp1);
    w_end(g_file[..], pos, cp1);
    w_end(g_file[..], pos, cues);

    patch_be_u32_arr(g_file[..], seg_sz_pos, 0x1000_0000 | ((pos - seg_data_start) as! u32));

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, kometa::DeckSourceStatus.NeedRead);

    let info = ds.info();
    assert(info.format == kometa_codec::AudioFormat.OggOpus);
    assert(info.sample_rate == 48000 && info.channels == 2);
    assert(info.duration_ms == 200 && info.seekable);

    // Seek to 120ms -> jumps directly to Cluster 1 via EOF Cues, skips 1 block (20ms), yields 4 remaining blocks * 960 = 3840 frames
    let sst = ds.seek_to_ms(dec, 120);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, sst);

    var rem: i64 = 0;
    loop {
        let res, st = step_with_reads(ds, dec, g_file[..], pos, 4096, g_pcm[..]);
        if st == kometa::DeckSourceStatus.Eos { break; }
        assert(st == kometa::DeckSourceStatus.PcmFrame);
        rem += res.frames_written;
    }
    assert(rem == 3840);
}

// ---- Test 7: FLAC real >32KB bisection + multi-seek + SEEKTABLE guard -----

fn test_flac_bisect_over_32k() {
    var pos: i64 = 0;
    g_file[0] = 'f'; g_file[1] = 'L'; g_file[2] = 'a'; g_file[3] = 'C';
    pos = 4;

    // STREAMINFO (last=1): bs=480, sr=48000, ch=1, bps=16, total=3600*480 = 1_728_000 (36s)
    g_file[pos] = 0x80; g_file[pos + 1] = 0; g_file[pos + 2] = 0; g_file[pos + 3] = 34;
    pos += 4;
    for i in 34 { g_file[pos + i] = 0; }
    g_file[pos] = 1; g_file[pos + 1] = 224;
    g_file[pos + 2] = 1; g_file[pos + 3] = 224;
    let packed_hdr: u32 = ((48000 as u32) << 12) | (15 << 4);
    patch_be_u32_arr(g_file[..], pos + 10, packed_hdr);
    patch_be_u32_arr(g_file[..], pos + 14, 1_728_000);
    pos += 34;

    // 3600 CONSTANT frames * ~12 bytes ~= 43 KB (> 32768 DECK_SOURCE_BISECT_STOP!)
    for f in 3600 {
        let f_start = pos;
        g_file[pos] = 0xFF;
        g_file[pos + 1] = 0xF8;
        g_file[pos + 2] = 0x7A;
        g_file[pos + 3] = 0x08;
        pos += 4;
        flac_push_utf8(g_file[..], pos, f as! u64);
        g_file[pos] = 1; g_file[pos + 1] = 223;
        pos += 2;
        g_file[pos] = kometa_codec::flac_crc8(g_file[f_start..pos]);
        pos += 1;
        g_file[pos] = 0x00;
        let sample_val: i16 = ((f % 100) * 100) as! i16;
        g_file[pos + 1] = ((sample_val >> 8) & 0xFF) as! u8;
        g_file[pos + 2] = (sample_val & 0xFF) as! u8;
        pos += 3;
        let crc16 = kometa_codec::flac_crc16(g_file[f_start..pos]);
        g_file[pos] = (crc16 >> 8) as! u8;
        g_file[pos + 1] = (crc16 & 0xFF) as! u8;
        pos += 2;
    }

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, kometa::DeckSourceStatus.NeedRead);

    // Seek forward to 20000 ms (frame 960_000 = frame #2000, val = 0), then backward to 5000 ms (frame 240_000 = #500, val = 0)
    let st1 = ds.seek_to_ms(dec, 20000);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, st1);
    let r1, s1 = step_with_reads(ds, dec, g_file[..], pos, 4096, g_pcm[..]);
    assert(s1 == kometa::DeckSourceStatus.PcmFrame && r1.frames_written == 480);

    let st2 = ds.seek_to_ms(dec, 5020); // frame 240_960 -> frame #502 -> val = 200
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, st2);
    let r2, s2 = step_with_reads(ds, dec, g_file[..], pos, 4096, g_pcm[..]);
    assert(s2 == kometa::DeckSourceStatus.PcmFrame && r2.frames_written == 480);
    assert(approx_f32(g_pcm[0], 200.0 / 32768.0, 1e-5));
}

// ---- Test 8: Ogg tiny short reads + seek to EOF (total_frames) -----------

fn test_ogg_short_reads_and_eof() {
    var pos: i64 = 0;
    let opus_head: u8[19] = ['O', 'p', 'u', 's', 'H', 'e', 'a', 'd', 1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0];
    let opus_tags: u8[16] = ['O', 'p', 'u', 's', 'T', 'a', 'g', 's', 0, 0, 0, 0, 0, 0, 0, 0];
    write_ogg_page(g_file[..], pos, 0x02, 0, 0x11223344, 0, opus_head[..], 19, 1);
    write_ogg_page(g_file[..], pos, 0x00, 0, 0x11223344, 1, opus_tags[..], 16, 1);
    let opus_sil: u8[3] = [0xFC, 0xFF, 0xFE];
    var gran: u64 = 0;
    for pg in 700 {
        gran += 20 * 960;
        write_ogg_page(g_file[..], pos, if pg == 699 { 0x04 } else { 0x00 }, gran, 0x11223344, (pg + 2) as! u32, opus_sil[..], 3, 20);
    }

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    // 7-byte short reads exercise partial header & walker accumulation!
    pump_reads_until_ready(ds, dec, g_file[..], pos, 7, kometa::DeckSourceStatus.NeedRead);
    assert(ds.info().total_frames == gran);

    // Seeking to total_frames resolves cleanly to Ready + Eos, never Error!
    let sst = ds.seek_to_frame(dec, gran);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 2048, sst);
    let _, est = step_with_reads(ds, dec, g_file[..], pos, 2048, g_pcm[..]);
    assert(est == kometa::DeckSourceStatus.Eos);
}

// ---- Test 9: MP4 64-bit box overflow guard & fragmented MP4 --------------

fn test_mp4_overflow_guard_and_fragmented() {
    // 1. Malformed MP4 with size32=1 + huge 64-bit size at non-zero offset must fail cleanly
    var bad: u8[32] = [0; 32];
    patch_be_u32_arr(bad[..], 0, 16);
    bad[4] = 'f'; bad[5] = 't'; bad[6] = 'y'; bad[7] = 'p';
    patch_be_u32_arr(bad[..], 16, 1);
    bad[20] = 'f'; bad[21] = 'r'; bad[22] = 'e'; bad[23] = 'e';
    patch_be_u32_arr(bad[..], 24, 0x7FFF_FFFF);
    patch_be_u32_arr(bad[..], 28, 0xFFFF_FFF0);
    var bad_ds = kometa::DeckSource { .. };
    var bad_dec = kometa_codec::AudioDecoder { .. };
    bad_ds.reset(32, false);
    let bst = bad_ds.feed_read(bad_dec, 0, bad[..]);
    assert(bst == kometa::DeckSourceStatus.Error);

    // 2. Positive Fragmented MP4 (`moov` + `mvex`/`trex` + `moof`(`mfhd`+`traf`(`tfhd`+`trun`)) + `mdat`)
    var pos: i64 = 0;
    let ft = mp4_begin(g_file[..], pos, "ftyp");
    for c in "M4A isom" { g_file[pos] = c; pos += 1; }
    mp4_end(g_file[..], pos, ft);

    let mv = mp4_begin(g_file[..], pos, "moov");
    let mvhd = mp4_begin(g_file[..], pos, "mvhd");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000);
    mp4_push_be_u32(g_file[..], pos, 0);
    for i in 80 { g_file[pos + i] = 0; }
    pos += 80;
    mp4_end(g_file[..], pos, mvhd);

    let trk = mp4_begin(g_file[..], pos, "trak");
    let tkhd = mp4_begin(g_file[..], pos, "tkhd");
    g_file[pos] = 0; g_file[pos + 1] = 0; g_file[pos + 2] = 0; g_file[pos + 3] = 7; pos += 4;
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    for i in 60 { g_file[pos + i] = 0; }
    pos += 60;
    mp4_end(g_file[..], pos, tkhd);

    let mdia = mp4_begin(g_file[..], pos, "mdia");
    let mdhd = mp4_begin(g_file[..], pos, "mdhd");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u16(g_file[..], pos, 0x55C4);
    mp4_push_be_u16(g_file[..], pos, 0);
    mp4_end(g_file[..], pos, mdhd);

    let hdlr = mp4_begin(g_file[..], pos, "hdlr");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    for c in "soun" { g_file[pos] = c; pos += 1; }
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    for c in "snd" { g_file[pos] = c; pos += 1; }
    g_file[pos] = 0; pos += 1;
    mp4_end(g_file[..], pos, hdlr);

    let minf = mp4_begin(g_file[..], pos, "minf");
    let stbl = mp4_begin(g_file[..], pos, "stbl");
    let stsd = mp4_begin(g_file[..], pos, "stsd");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 1);
    let opbox = mp4_begin(g_file[..], pos, "Opus");
    for i in 6 { g_file[pos + i] = 0; } pos += 6;
    mp4_push_be_u16(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u16(g_file[..], pos, 2);
    mp4_push_be_u16(g_file[..], pos, 16);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000 << 16);
    let dops = mp4_begin(g_file[..], pos, "dOps");
    g_file[pos] = 0; g_file[pos + 1] = 2; pos += 2;
    mp4_push_be_u16(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 48000);
    mp4_push_be_u16(g_file[..], pos, 0);
    g_file[pos] = 0; pos += 1;
    mp4_end(g_file[..], pos, dops);
    mp4_end(g_file[..], pos, opbox);
    mp4_end(g_file[..], pos, stsd);
    let stts = mp4_begin(g_file[..], pos, "stts");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_end(g_file[..], pos, stts);
    let stsc = mp4_begin(g_file[..], pos, "stsc");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_end(g_file[..], pos, stsc);
    let stsz = mp4_begin(g_file[..], pos, "stsz");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_end(g_file[..], pos, stsz);
    let stco = mp4_begin(g_file[..], pos, "stco");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_end(g_file[..], pos, stco);
    mp4_end(g_file[..], pos, stbl);
    mp4_end(g_file[..], pos, minf);
    mp4_end(g_file[..], pos, mdia);
    mp4_end(g_file[..], pos, trk);

    let mvex = mp4_begin(g_file[..], pos, "mvex");
    let trex = mp4_begin(g_file[..], pos, "trex");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 1);   // track_id
    mp4_push_be_u32(g_file[..], pos, 1);   // default_sample_desc_idx
    mp4_push_be_u32(g_file[..], pos, 960); // default_sample_duration
    mp4_push_be_u32(g_file[..], pos, 3);   // default_sample_size
    mp4_push_be_u32(g_file[..], pos, 0);   // default_sample_flags
    mp4_end(g_file[..], pos, trex);
    mp4_end(g_file[..], pos, mvex);
    mp4_end(g_file[..], pos, mv);

    let moof_off = pos;
    let mf = mp4_begin(g_file[..], pos, "moof");
    let mfhd = mp4_begin(g_file[..], pos, "mfhd");
    mp4_fullbox(g_file[..], pos);
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_end(g_file[..], pos, mfhd);
    let traf = mp4_begin(g_file[..], pos, "traf");
    let tfhd = mp4_begin(g_file[..], pos, "tfhd");
    mp4_push_be_u32(g_file[..], pos, 0x020018); // default_base_is_moof | default_dur | default_size
    mp4_push_be_u32(g_file[..], pos, 1);
    mp4_push_be_u32(g_file[..], pos, 960);
    mp4_push_be_u32(g_file[..], pos, 3);
    mp4_end(g_file[..], pos, tfhd);
    let trun = mp4_begin(g_file[..], pos, "trun");
    mp4_push_be_u32(g_file[..], pos, 0x000001); // data_offset_present
    mp4_push_be_u32(g_file[..], pos, 4);        // sample_count
    let trun_doff_pos = pos;
    mp4_push_be_u32(g_file[..], pos, 0);
    mp4_end(g_file[..], pos, trun);
    mp4_end(g_file[..], pos, traf);
    mp4_end(g_file[..], pos, mf);

    let mdat = mp4_begin(g_file[..], pos, "mdat");
    let mdat_payload = pos;
    patch_be_u32_arr(g_file[..], trun_doff_pos, (mdat_payload - moof_off) as! u32);
    for _ in 4 {
        g_file[pos] = 0xFC; g_file[pos + 1] = 0xFF; g_file[pos + 2] = 0xFE; pos += 3;
    }
    mp4_end(g_file[..], pos, mdat);

    var fds = kometa::DeckSource { .. };
    var fdec = kometa_codec::AudioDecoder { .. };
    fds.reset(pos, false);
    pump_reads_until_ready(fds, fdec, g_file[..], pos, 256, kometa::DeckSourceStatus.NeedRead);
    assert(fds.info().format == kometa_codec::AudioFormat.OggOpus);
    assert(!fds.info().seekable);
    var ftot: i64 = 0;
    loop {
        let fres, fst = step_with_reads(fds, fdec, g_file[..], pos, 256, g_pcm[..]);
        if fst == kometa::DeckSourceStatus.Eos { break; }
        assert(fst == kometa::DeckSourceStatus.PcmFrame);
        ftot += fres.frames_written;
    }
    assert(ftot == 3840);
}

// ---- Test 10: WebM seek skipping > 128 KiB non-audio blocks in Cluster --

fn test_webm_skip_over_128k_in_cluster() {
    var pos: i64 = 0;
    let e = w_begin(g_file[..], pos, kometa::WEBM_ID_EBML);
    w_push_id(g_file[..], pos, kometa::WEBM_ID_DOC_TYPE);
    w_push_vint(g_file[..], pos, 4);
    for c in "webm" { g_file[pos] = c; pos += 1; }
    w_end(g_file[..], pos, e);

    w_push_id(g_file[..], pos, kometa::WEBM_ID_SEGMENT);
    let seg_sz_pos = pos;
    mp4_push_be_u32(g_file[..], pos, 0);
    let seg_data_start = pos;

    let inf = w_begin(g_file[..], pos, kometa::WEBM_ID_INFO);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TIMECODE_SCALE, 1_000_000);
    w_push_id(g_file[..], pos, kometa::WEBM_ID_DURATION);
    w_push_vint(g_file[..], pos, 8);
    mp4_push_be_u32(g_file[..], pos, 0x40590000); // 100.0 ms
    mp4_push_be_u32(g_file[..], pos, 0);
    w_end(g_file[..], pos, inf);

    let opus_head: u8[19] = ['O', 'p', 'u', 's', 'H', 'e', 'a', 'd', 1, 2, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0];
    let trks = w_begin(g_file[..], pos, kometa::WEBM_ID_TRACKS);
    let te = w_begin(g_file[..], pos, kometa::WEBM_ID_TRACK_ENTRY);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TRACK_NUMBER, 1);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TRACK_TYPE, 2);
    w_push_id(g_file[..], pos, kometa::WEBM_ID_CODEC_ID);
    w_push_vint(g_file[..], pos, 6);
    for c in "A_OPUS" { g_file[pos] = c; pos += 1; }
    w_push_id(g_file[..], pos, kometa::WEBM_ID_CODEC_PRIVATE);
    w_push_vint(g_file[..], pos, 19);
    for j in 19 { g_file[pos + j] = opus_head[j]; }
    pos += 19;
    let aud = w_begin(g_file[..], pos, kometa::WEBM_ID_AUDIO);
    w_uint(g_file[..], pos, kometa::WEBM_ID_CHANNELS, 2);
    w_end(g_file[..], pos, aud);
    w_end(g_file[..], pos, te);
    w_end(g_file[..], pos, trks);

    // One large Cluster containing 150 KB of Track-2 (non-audio) + skipped audio blocks before Track-1 at t=80ms!
    let cl = w_begin(g_file[..], pos, kometa::WEBM_ID_CLUSTER);
    w_uint(g_file[..], pos, kometa::WEBM_ID_TIMECODE, 0);
    for blk in 155 {
        let sb = w_begin(g_file[..], pos, kometa::WEBM_ID_SIMPLE_BLOCK);
        g_file[pos] = 0x82; pos += 1; // Track 2 (ignored video/non-audio!)
        mp4_push_be_u16(g_file[..], pos, 0);
        g_file[pos] = 0x80; pos += 1;
        for z in 1000 { g_file[pos + z] = 0; }
        pos += 1000;
        w_end(g_file[..], pos, sb);
    }
    let sb_ok = w_begin(g_file[..], pos, kometa::WEBM_ID_SIMPLE_BLOCK);
    g_file[pos] = 0x81; pos += 1;
    mp4_push_be_u16(g_file[..], pos, 80);
    g_file[pos] = 0x80; pos += 1;
    g_file[pos] = 0xFC; g_file[pos + 1] = 0xFF; g_file[pos + 2] = 0xFE; pos += 3;
    w_end(g_file[..], pos, sb_ok);
    w_end(g_file[..], pos, cl);
    patch_be_u32_arr(g_file[..], seg_sz_pos, 0x1000_0000 | ((pos - seg_data_start) as! u32));

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, kometa::DeckSourceStatus.NeedRead);
    let sst = ds.seek_to_ms(dec, 70);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, sst);
    let res, st = step_with_reads(ds, dec, g_file[..], pos, 4096, g_pcm[..]);
    assert(st == kometa::DeckSourceStatus.PcmFrame && res.frames_written == 960);
}

// ---- Test 11: ADTS AAC seek resync + EOF seek ----------------------------

const VEC_ADTS_AAC_FRAME: u8[598] = [
    0xff, 0xf1, 0x50, 0x80, 0x4a, 0xdf, 0xfc, 0xdc, 0x00, 0x4c, 0x61, 0x76, 0x63, 0x36, 0x33, 0x2e,
    0x31, 0x2e, 0x31, 0x30, 0x32, 0x00, 0x42, 0x57, 0x14, 0x08, 0x7b, 0x7c, 0xf8, 0x8e, 0x23, 0xad,
    0xf4, 0x36, 0x32, 0x59, 0xed, 0xef, 0xe3, 0xbe, 0x7c, 0xf0, 0xbe, 0x38, 0xcb, 0xb9, 0x7c, 0xf1,
    0x59, 0xd6, 0x59, 0xcb, 0x84, 0x93, 0x99, 0x3a, 0xe6, 0x4f, 0x29, 0xcc, 0x80, 0x99, 0xce, 0x4c,
    0xc5, 0xc0, 0xcb, 0xd5, 0xf9, 0x50, 0xa4, 0x0a, 0xd2, 0x06, 0x61, 0x05, 0xc1, 0x20, 0xd9, 0x04,
    0x58, 0xd2, 0x72, 0xea, 0x93, 0x9f, 0x00, 0x9c, 0xe8, 0xc4, 0xe2, 0xc0, 0x27, 0x2a, 0x21, 0x38,
    0x6e, 0xc0, 0xc2, 0x4c, 0x20, 0xfc, 0x5e, 0xab, 0xa3, 0x37, 0x07, 0xeb, 0x3f, 0x20, 0x40, 0xa3,
    0xfe, 0xa7, 0xc4, 0x38, 0x5c, 0xfa, 0x4f, 0x63, 0xf6, 0x59, 0x02, 0x03, 0xf3, 0xe2, 0xf6, 0xbd,
    0xb7, 0xf5, 0x3c, 0x5f, 0xb2, 0xf2, 0xbf, 0x47, 0x8f, 0xca, 0xd5, 0xcf, 0x88, 0x5e, 0x57, 0x8b,
    0x8f, 0x2c, 0x46, 0x9f, 0xf2, 0x5c, 0xc8, 0x32, 0x8c, 0xa3, 0x23, 0x0c, 0xa2, 0xcc, 0xfc, 0x7c,
    0x7a, 0x0a, 0xdd, 0x19, 0x4f, 0x92, 0x41, 0xad, 0x8b, 0x9a, 0xe6, 0x23, 0x11, 0x94, 0x65, 0x10,
    0xe0, 0x1a, 0x80, 0xc4, 0x61, 0xe1, 0xe1, 0xee, 0x00, 0x00, 0x62, 0x3d, 0x7f, 0xfd, 0x3c, 0x3d,
    0x62, 0x00, 0x00, 0x18, 0x8c, 0x3c, 0x3d, 0xc4, 0x00, 0x18, 0x7b, 0x43, 0xd6, 0xe2, 0x00, 0x18,
    0x77, 0x8d, 0x6e, 0xe0, 0x0c, 0x3d, 0xa1, 0xe7, 0xdd, 0xc0, 0x18, 0x7b, 0x43, 0xc3, 0xdd, 0xc0,
    0x18, 0x7b, 0x43, 0xc3, 0xd7, 0x60, 0x00, 0x02, 0xad, 0x0f, 0x0f, 0x71, 0x00, 0x00, 0x0f, 0x68,
    0x78, 0x7b, 0x88, 0x00, 0x00, 0x7b, 0x43, 0xd6, 0xee, 0x00, 0xc3, 0xbc, 0x61, 0xee, 0xe0, 0x06,
    0x1e, 0x30, 0xf0, 0xf5, 0xd8, 0x00, 0x00, 0xf6, 0x87, 0x87, 0xae, 0xc0, 0x00, 0x05, 0x5a, 0x1e,
    0xdb, 0xd8, 0x00, 0x61, 0xde, 0x35, 0xbb, 0x80, 0x30, 0xef, 0x6a, 0xdd, 0xc0, 0x18, 0x7b, 0x43,
    0xc3, 0xd6, 0xe0, 0x00, 0x0e, 0xe1, 0xe1, 0xeb, 0x70, 0x00, 0x07, 0x70, 0xf0, 0xf5, 0xb8, 0x00,
    0x03, 0xb8, 0x7c, 0x4d, 0xca, 0x8c, 0xc2, 0xf0, 0xa1, 0xfc, 0x48, 0x1f, 0x0a, 0x21, 0x79, 0x7d,
    0xdf, 0x2f, 0x1f, 0x6b, 0xfc, 0x78, 0xfd, 0xee, 0x5c, 0xaa, 0x6b, 0x2c, 0xe4, 0x49, 0x25, 0x2d,
    0xa4, 0x49, 0x70, 0x53, 0x94, 0xe1, 0x35, 0x12, 0xc7, 0x1f, 0x64, 0x5b, 0x1c, 0x59, 0x47, 0xc4,
    0xfe, 0xbf, 0x9d, 0xc4, 0x4d, 0x2d, 0x26, 0x00, 0x93, 0x32, 0x09, 0x94, 0xa4, 0xd8, 0xee, 0xf3,
    0x5a, 0x65, 0x83, 0xb0, 0x9d, 0x7b, 0x64, 0xe7, 0xb3, 0xfb, 0x7f, 0xdb, 0x27, 0x32, 0x49, 0x39,
    0xb2, 0xc9, 0xc5, 0x88, 0x4e, 0x54, 0xc2, 0x62, 0x19, 0x37, 0x50, 0x27, 0x6e, 0xc5, 0xdf, 0x18,
    0x9a, 0xcd, 0x36, 0x61, 0x7c, 0x69, 0xc6, 0x9f, 0xf0, 0xfd, 0x67, 0xff, 0x9f, 0xc4, 0xfe, 0x27,
    0x16, 0x62, 0x8c, 0x31, 0x3e, 0xe3, 0xee, 0x3f, 0xf2, 0x7d, 0x43, 0xf3, 0x99, 0xa3, 0x14, 0x7b,
    0xc4, 0x75, 0x4e, 0x31, 0xc6, 0x2c, 0x11, 0x80, 0xb3, 0x9f, 0x9f, 0xc5, 0xcf, 0xe2, 0x1a, 0x28,
    0x05, 0x16, 0x78, 0x8c, 0x44, 0x62, 0x80, 0x59, 0xc9, 0xcf, 0xcf, 0xb7, 0x56, 0x59, 0xe2, 0x18,
    0x69, 0x39, 0x18, 0xa0, 0x84, 0x47, 0x66, 0xdd, 0xbb, 0x7e, 0xa9, 0xc2, 0xcc, 0xfc, 0x7c, 0x7c,
    0x73, 0x94, 0x23, 0x2c, 0xb2, 0xcb, 0x28, 0x05, 0xcf, 0x3a, 0x21, 0xe1, 0xe1, 0xee, 0x00, 0x00,
    0x7e, 0x00, 0x00, 0x03, 0x11, 0x87, 0x87, 0x9f, 0x80, 0x00, 0x00, 0xc4, 0x61, 0xe1, 0xe7, 0xe0,
    0x00, 0x00, 0x31, 0x68, 0x78, 0x79, 0xf8, 0x00, 0x00, 0x0c, 0x5a, 0x1e, 0x1e, 0x7e, 0x00, 0x00,
    0x03, 0x16, 0x87, 0x80, 0x30, 0xe3, 0xc3, 0xd6, 0xe2, 0x03, 0xdb, 0x80, 0x00, 0x01, 0x8b, 0x43,
    0xc0, 0x18, 0xb4, 0x3c, 0x3c, 0xfb, 0x88, 0x00, 0x61, 0xc7, 0x87, 0xad, 0xc4, 0x07, 0x9f, 0x80,
    0x00, 0x01, 0x88, 0xc3, 0xc3, 0xcf, 0xd8, 0x00, 0x00, 0xc5, 0xa1, 0xe1, 0xe7, 0xe0, 0x00, 0x00,
    0x62, 0xd0, 0xf0, 0x06, 0x1c, 0x3c, 0x3c, 0xfb, 0xb8, 0x03, 0x0e, 0x1e, 0x1e, 0x1e, 0xe2, 0x00,
    0x0c, 0x3c, 0x61, 0xed, 0xb8, 0x8e,
];

fn test_adts_aac_seek_and_eof() {
    var pos: i64 = 0;
    for _ in 60 {
        for j in 598 { g_file[pos + j] = VEC_ADTS_AAC_FRAME[j]; }
        pos += 598;
    }

    var ds = kometa::DeckSource { .. };
    var dec = kometa_codec::AudioDecoder { .. };
    ds.reset(pos, false);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, kometa::DeckSourceStatus.NeedRead);
    let info = ds.info();
    assert(info.format == kometa_codec::AudioFormat.AacAdts);
    assert(info.sample_rate == 44100 && info.channels == 2 && info.seekable);

    let sst = ds.seek_to_ms(dec, 500);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, sst);
    let res, st = step_with_reads(ds, dec, g_file[..], pos, 4096, g_pcm[..]);
    assert(st == kometa::DeckSourceStatus.PcmFrame && res.frames_written == 1024);

    let est = ds.seek_to_frame(dec, info.total_frames + 1024);
    pump_reads_until_ready(ds, dec, g_file[..], pos, 4096, est);
    let _, eof_st = step_with_reads(ds, dec, g_file[..], pos, 4096, g_pcm[..]);
    assert(eof_st == kometa::DeckSourceStatus.Eos);
}

// ---- Test 12: FLAC SEEKTABLE seek + corrupt-offset fallback ---------------

fn flac_write_test_file_with_seektable(bad_seektable: bool) -> i64 {
    var pos: i64 = 0;
    g_file[0] = 'f'; g_file[1] = 'L'; g_file[2] = 'a'; g_file[3] = 'C';
    pos = 4;
    // STREAMINFO (type 0, last=0)
    g_file[pos] = 0x00; g_file[pos + 1] = 0; g_file[pos + 2] = 0; g_file[pos + 3] = 34;
    pos += 4;
    for i in 34 { g_file[pos + i] = 0; }
    g_file[pos] = 1; g_file[pos + 1] = 224;
    g_file[pos + 2] = 1; g_file[pos + 3] = 224;
    let packed_hdr: u32 = ((48000 as u32) << 12) | (15 << 4);
    patch_be_u32_arr(g_file[..], pos + 10, packed_hdr);
    patch_be_u32_arr(g_file[..], pos + 14, 100 * 480);
    pos += 34;

    // SEEKTABLE (type 3, last=1): 1 entry (18 bytes)
    g_file[pos] = 0x83; g_file[pos + 1] = 0; g_file[pos + 2] = 0; g_file[pos + 3] = 18;
    pos += 4;
    let sk_pos = pos;
    for i in 18 { g_file[pos + i] = 0; }
    pos += 18;
    let audio_start = pos;

    var frame50_off: i64 = 0;
    for f in 100 {
        if f == 50 { frame50_off = pos - audio_start; }
        let f_start = pos;
        g_file[pos] = 0xFF; g_file[pos + 1] = 0xF8; g_file[pos + 2] = 0x7A; g_file[pos + 3] = 0x08;
        pos += 4;
        flac_push_utf8(g_file[..], pos, f as! u64);
        g_file[pos] = 1; g_file[pos + 1] = 223;
        pos += 2;
        g_file[pos] = kometa_codec::flac_crc8(g_file[f_start..pos]);
        pos += 1;
        g_file[pos] = 0x00;
        let sample_val: i16 = ((f + 1) * 100) as! i16;
        g_file[pos + 1] = ((sample_val >> 8) & 0xFF) as! u8;
        g_file[pos + 2] = (sample_val & 0xFF) as! u8;
        pos += 3;
        let crc16 = kometa_codec::flac_crc16(g_file[f_start..pos]);
        g_file[pos] = (crc16 >> 8) as! u8;
        g_file[pos + 1] = (crc16 & 0xFF) as! u8;
        pos += 2;
    }

    // Patch SEEKTABLE entry: sample_number=24000, stream_offset = valid frame50_off or corrupt huge value
    patch_be_u32_arr(g_file[..], sk_pos + 4, 24000);
    if bad_seektable {
        patch_be_u32_arr(g_file[..], sk_pos + 8, 0x7FFF_FFFF);
        patch_be_u32_arr(g_file[..], sk_pos + 12, 0xFFFF_FFF0);
    } else {
        patch_be_u32_arr(g_file[..], sk_pos + 12, frame50_off as! u32);
    }
    g_file[sk_pos + 16] = 1;
    g_file[sk_pos + 17] = 224;
    return pos;
}

fn test_flac_seektable_and_corrupt_guard() {
    for bad in 2 {
        let len = flac_write_test_file_with_seektable(bad == 1);
        var ds = kometa::DeckSource { .. };
        var dec = kometa_codec::AudioDecoder { .. };
        ds.reset(len, false);
        pump_reads_until_ready(ds, dec, g_file[..], len, 4096, kometa::DeckSourceStatus.NeedRead);
        let sst = ds.seek_to_ms(dec, 500);
        pump_reads_until_ready(ds, dec, g_file[..], len, 4096, sst);
        let res, st = step_with_reads(ds, dec, g_file[..], len, 4096, g_pcm[..]);
        assert(st == kometa::DeckSourceStatus.PcmFrame && res.frames_written == 480);
        assert(approx_f32(g_pcm[0], 5100.0 / 32768.0, 1e-5));
    }
}

fn main() {
    test_wav_chunked_and_seek();
    test_flac_padding_and_bisect();
    test_mp3_large_id3_and_seek();
    test_ogg_opus_tail_and_bisect();
    test_mp4_after_mdat_and_seek();
    test_webm_seekhead_cues_at_eof();
    test_flac_bisect_over_32k();
    test_ogg_short_reads_and_eof();
    test_mp4_overflow_guard_and_fragmented();
    test_webm_skip_over_128k_in_cluster();
    test_adts_aac_seek_and_eof();
    test_flac_seektable_and_corrupt_guard();
    print("player deck_source tests ok\n");
}

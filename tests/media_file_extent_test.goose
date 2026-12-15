// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: media extent tests ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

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

fn patch_be_u32<B>(out: B&, pos: i64, v: u32) {
    out[pos] = ((v >> 24) & 0xFF) as! u8;
    out[pos + 1] = ((v >> 16) & 0xFF) as! u8;
    out[pos + 2] = ((v >> 8) & 0xFF) as! u8;
    out[pos + 3] = (v & 0xFF) as! u8;
}

fn begin_box<B>(out: B&, tag: const u8[:]) -> i64 {
    let start = out.len;
    push_be_u32(out, 0);
    out.append(tag);
    return start;
}

fn end_box<B>(out: B&, start: i64) {
    patch_be_u32(out, start, (out.len - start) as! u32);
}

fn fullbox<B>(out: B&) {
    out.push(0);
    out.push(0);
    out.push(0);
    out.push(0);
}

fn build_isolated_moov_out_of_core<B>(out: B&) {
    let moov = begin_box(out, "moov");

    let mvhd = begin_box(out, "mvhd");
    fullbox(out);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 48000);
    push_be_u32(out, 3072);
    for _ in 0..80 {
        out.push(0);
    }
    end_box(out, mvhd);

    let trak = begin_box(out, "trak");
    let tkhd = begin_box(out, "tkhd");
    out.push(0);
    out.push(0);
    out.push(0);
    out.push(7);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 1);
    push_be_u32(out, 0);
    push_be_u32(out, 3072);
    for _ in 0..60 {
        out.push(0);
    }
    end_box(out, tkhd);

    let mdia = begin_box(out, "mdia");
    let mdhd = begin_box(out, "mdhd");
    fullbox(out);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 48000);
    push_be_u32(out, 3072);
    push_be_u16(out, 0x55C4);
    push_be_u16(out, 0);
    end_box(out, mdhd);

    let hdlr = begin_box(out, "hdlr");
    fullbox(out);
    push_be_u32(out, 0);
    out.append("soun");
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    out.append("snd\x00");
    end_box(out, hdlr);

    let minf = begin_box(out, "minf");
    let stbl = begin_box(out, "stbl");

    let stsd = begin_box(out, "stsd");
    fullbox(out);
    push_be_u32(out, 1);
    let mp4a = begin_box(out, "mp4a");
    for _ in 0..6 {
        out.push(0);
    }
    push_be_u16(out, 1);
    push_be_u32(out, 0);
    push_be_u32(out, 0);
    push_be_u16(out, 2);
    push_be_u16(out, 16);
    push_be_u32(out, 0);
    push_be_u32(out, 48000 << 16);

    let esds = begin_box(out, "esds");
    fullbox(out);
    out.push(0x03);
    out.push(25);
    push_be_u16(out, 1);
    out.push(0);
    out.push(0x04);
    out.push(17);
    out.push(0x40);
    out.push(0x15);
    out.push(0);
    out.push(0x18);
    out.push(0);
    push_be_u32(out, 128000);
    push_be_u32(out, 128000);
    out.push(0x05);
    out.push(2);
    out.push(0x11);
    out.push(0x90); // AAC-LC 48kHz stereo
    out.push(0x06);
    out.push(1);
    out.push(2);
    end_box(out, esds);
    end_box(out, mp4a);
    end_box(out, stsd);

    let stts = begin_box(out, "stts");
    fullbox(out);
    push_be_u32(out, 1);
    push_be_u32(out, 3);
    push_be_u32(out, 1024);
    end_box(out, stts);

    let stsc = begin_box(out, "stsc");
    fullbox(out);
    push_be_u32(out, 1);
    push_be_u32(out, 1);
    push_be_u32(out, 3);
    push_be_u32(out, 1);
    end_box(out, stsc);

    let stsz = begin_box(out, "stsz");
    fullbox(out);
    push_be_u32(out, 0);
    push_be_u32(out, 3);
    push_be_u32(out, 200);
    push_be_u32(out, 300);
    push_be_u32(out, 400);
    end_box(out, stsz);

    // Point into simulated large `mdat` beyond moov_buf length (offset 1_000_000).
    let stco = begin_box(out, "stco");
    fullbox(out);
    push_be_u32(out, 1);
    push_be_u32(out, 1_000_000);
    end_box(out, stco);

    end_box(out, stbl);
    end_box(out, minf);
    end_box(out, mdia);
    end_box(out, trak);
    end_box(out, moov);
}

fn push_id<B>(out: B&, id: u32) {
    if id <= 0xFF {
        out.push(id as! u8);
    } else if id <= 0xFFFF {
        push_be_u16(out, id as! u16);
    } else if id <= 0xFFFFFF {
        out.push(((id >> 16) & 0xFF) as! u8);
        out.push(((id >> 8) & 0xFF) as! u8);
        out.push((id & 0xFF) as! u8);
    } else {
        push_be_u32(out, id);
    }
}

fn push_vint<B>(out: B&, v: u64) {
    if v < 0x7F {
        out.push((0x80 | v) as! u8);
    } else if v < 0x3FFF {
        push_be_u16(out, (0x4000 | v) as! u16);
    } else {
        out.push((0x10 | ((v >> 24) & 0x0F)) as! u8);
        out.push(((v >> 16) & 0xFF) as! u8);
        out.push(((v >> 8) & 0xFF) as! u8);
        out.push((v & 0xFF) as! u8);
    }
}

fn begin_ebml<B>(out: B&, id: u32) -> i64 {
    push_id(out, id);
    let sz_pos = out.len;
    push_be_u32(out, 0);
    return sz_pos;
}

fn end_ebml<B>(out: B&, sz_pos: i64) {
    let payload: u32 = (out.len - (sz_pos + 4)) as! u32;
    patch_be_u32(out, sz_pos, 0x1000_0000 | payload);
}

fn push_ebml_uint<B>(out: B&, id: u32, v: u64) {
    push_id(out, id);
    if v <= 0xFF {
        push_vint(out, 1);
        out.push(v as! u8);
    } else if v <= 0xFFFF {
        push_vint(out, 2);
        push_be_u16(out, v as! u16);
    } else {
        push_vint(out, 4);
        push_be_u32(out, v as! u32);
    }
}

fn test_mp4_out_of_core_table() {
    var moov: u8[..2048] = [];
    build_isolated_moov_out_of_core(moov);

    let info, st = kometa::mp4_parse(moov[..]);
    assert(st.ok());
    assert(info.audio.found && info.audio.codec == kometa::Mp4AudioCodec.Aac);

    var cur, ok = kometa::mp4_open_samples(moov[..], info);
    assert(ok);

    // Regular in-buffer call fails because 1_000_000 > moov.len
    let _, st_in = cur.next(moov[..]);
    assert(st_in == kometa::Mp4Status.Invalid);

    let file_size: i64 = 2_000_000;
    let s0, st0 = kometa::mp4_next_sample_in_file(cur, moov[..], file_size);
    assert(st0.ok() && s0.data.start == 1_000_000 && s0.data.end == 1_000_200);

    let s1, st1 = kometa::mp4_next_sample_in_file(cur, moov[..], file_size);
    assert(st1.ok() && s1.data.start == 1_000_200 && s1.data.end == 1_000_500);

    // Seek to sample 2 (~42.7 ms -> > 42667 us lands sample 2 at 1_000_500..1_000_900)
    assert(kometa::mp4_seek_time_us_in_file(cur, moov[..], info, 43_000, file_size));
    let s2, st2 = kometa::mp4_next_sample_in_file(cur, moov[..], file_size);
    assert(st2.ok() && s2.sample_idx == 2);
    assert(s2.data.start == 1_000_500 && s2.data.end == 1_000_900);

    // Beyond file_size fails cleanly
    assert(!kometa::mp4_seek_time_us_in_file(cur, moov[..], info, 43_000, 1_000_800));
}

fn test_webm_seekhead_and_out_of_core_cues() {
    var prefix: u8[..1024] = [];

    // EBML header
    let e = begin_ebml(prefix, kometa::WEBM_ID_EBML);
    push_id(prefix, kometa::WEBM_ID_DOC_TYPE);
    push_vint(prefix, 4);
    prefix.append("webm");
    end_ebml(prefix, e);

    // Segment with huge declared size extending to simulated EOF
    push_id(prefix, kometa::WEBM_ID_SEGMENT);
    let seg_sz_pos = prefix.len;
    push_be_u32(prefix, 0);
    let seg_data_start = prefix.len;

    // SeekHead pointing to Cues at relative segment offset 500_000
    let sh = begin_ebml(prefix, kometa::WEBM_ID_SEEK_HEAD);
    let sk = begin_ebml(prefix, 0x4DBB);
    push_ebml_uint(prefix, 0x53AB, kometa::WEBM_ID_CUES);
    push_ebml_uint(prefix, 0x53AC, 500_000);
    end_ebml(prefix, sk);
    end_ebml(prefix, sh);

    // Info (TimecodeScale = 1_000_000)
    let inf = begin_ebml(prefix, kometa::WEBM_ID_INFO);
    push_ebml_uint(prefix, kometa::WEBM_ID_TIMECODE_SCALE, 1_000_000);
    end_ebml(prefix, inf);

    // Tracks: Track 1 A_OPUS 48kHz 2ch
    let trks = begin_ebml(prefix, kometa::WEBM_ID_TRACKS);
    let te = begin_ebml(prefix, kometa::WEBM_ID_TRACK_ENTRY);
    push_ebml_uint(prefix, kometa::WEBM_ID_TRACK_NUMBER, 1);
    push_ebml_uint(prefix, kometa::WEBM_ID_TRACK_TYPE, 2);
    push_id(prefix, kometa::WEBM_ID_CODEC_ID);
    push_vint(prefix, 6);
    prefix.append("A_OPUS");
    let aud = begin_ebml(prefix, kometa::WEBM_ID_AUDIO);
    push_ebml_uint(prefix, kometa::WEBM_ID_CHANNELS, 2);
    end_ebml(prefix, aud);
    end_ebml(prefix, te);
    end_ebml(prefix, trks);

    // First cluster header starting (truncated in prefix!)
    push_id(prefix, kometa::WEBM_ID_CLUSTER);
    push_be_u32(prefix, 0x1000_1000);
    patch_be_u32(prefix, seg_sz_pos, 0x1000_0000 | 600_000);

    let info, st = kometa::webm_parse(prefix[..]);
    assert(st.ok());
    assert(info.audio.found);
    assert(info.cues_seek_offset == seg_data_start + 500_000);

    // Build isolated Cues element as fetched from EOF
    var cues_buf: u8[..256] = [];
    let cues = begin_ebml(cues_buf, kometa::WEBM_ID_CUES);
    // CuePoint 0: time=0 -> rel=1000
    let cp0 = begin_ebml(cues_buf, kometa::WEBM_ID_CUE_POINT);
    push_ebml_uint(cues_buf, kometa::WEBM_ID_CUE_TIME, 0);
    let ctp0 = begin_ebml(cues_buf, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    push_ebml_uint(cues_buf, kometa::WEBM_ID_CUE_TRACK, 1);
    push_ebml_uint(cues_buf, kometa::WEBM_ID_CUE_CLUSTER_POS, 1000);
    end_ebml(cues_buf, ctp0);
    end_ebml(cues_buf, cp0);
    // CuePoint 1: time=5000ms -> rel=300_000
    let cp1 = begin_ebml(cues_buf, kometa::WEBM_ID_CUE_POINT);
    push_ebml_uint(cues_buf, kometa::WEBM_ID_CUE_TIME, 5000);
    let ctp1 = begin_ebml(cues_buf, kometa::WEBM_ID_CUE_TRACK_POSITIONS);
    push_ebml_uint(cues_buf, kometa::WEBM_ID_CUE_TRACK, 1);
    push_ebml_uint(cues_buf, kometa::WEBM_ID_CUE_CLUSTER_POS, 300_000);
    end_ebml(cues_buf, ctp1);
    end_ebml(cues_buf, cp1);
    end_ebml(cues_buf, cues);

    let file_size: i64 = seg_data_start + 600_000;
    let off0, ok0 = kometa::webm_find_cue_cluster_offset_in_file(
        cues_buf[..], info.audio.track_number, info.segment_data_start, 2000, file_size,
    );
    assert(ok0 && off0 == seg_data_start + 1000);

    let off1, ok1 = kometa::webm_find_cue_cluster_offset_in_file(
        cues_buf[..], info.audio.track_number, info.segment_data_start, 5000, file_size,
    );
    assert(ok1 && off1 == seg_data_start + 300_000);
}

fn build_co64_moov<B>(out: B&, chunk_off: u64) {
    let moov = begin_box(out, "moov");
    let mvhd = begin_box(out, "mvhd");
    fullbox(out);
    push_be_u32(out, 0); push_be_u32(out, 0);
    push_be_u32(out, 48000); push_be_u32(out, 2048);
    for _ in 0..80 { out.push(0); }
    end_box(out, mvhd);

    let trak = begin_box(out, "trak");
    let tkhd = begin_box(out, "tkhd");
    out.push(0); out.push(0); out.push(0); out.push(7);
    push_be_u32(out, 0); push_be_u32(out, 0); push_be_u32(out, 1);
    push_be_u32(out, 0); push_be_u32(out, 2048);
    for _ in 0..60 { out.push(0); }
    end_box(out, tkhd);

    let mdia = begin_box(out, "mdia");
    let mdhd = begin_box(out, "mdhd");
    fullbox(out);
    push_be_u32(out, 0); push_be_u32(out, 0);
    push_be_u32(out, 48000); push_be_u32(out, 2048);
    push_be_u16(out, 0x55C4); push_be_u16(out, 0);
    end_box(out, mdhd);

    let hdlr = begin_box(out, "hdlr");
    fullbox(out);
    push_be_u32(out, 0); out.append("soun");
    push_be_u32(out, 0); push_be_u32(out, 0); push_be_u32(out, 0);
    out.append("snd\x00");
    end_box(out, hdlr);

    let minf = begin_box(out, "minf");
    let stbl = begin_box(out, "stbl");

    let stsd = begin_box(out, "stsd");
    fullbox(out);
    push_be_u32(out, 1);
    let mp4a = begin_box(out, "mp4a");
    for _ in 0..6 { out.push(0); }
    push_be_u16(out, 1);
    push_be_u32(out, 0); push_be_u32(out, 0);
    push_be_u16(out, 2); push_be_u16(out, 16);
    push_be_u32(out, 0); push_be_u32(out, 48000 << 16);
    let esds = begin_box(out, "esds");
    fullbox(out);
    out.push(0x03); out.push(25); push_be_u16(out, 1); out.push(0);
    out.push(0x04); out.push(17); out.push(0x40); out.push(0x15);
    out.push(0); out.push(0x18); out.push(0);
    push_be_u32(out, 128000); push_be_u32(out, 128000);
    out.push(0x05); out.push(2); out.push(0x11); out.push(0x90);
    out.push(0x06); out.push(1); out.push(2);
    end_box(out, esds);
    end_box(out, mp4a);
    end_box(out, stsd);

    let stts = begin_box(out, "stts");
    fullbox(out);
    push_be_u32(out, 1); push_be_u32(out, 2); push_be_u32(out, 1024);
    end_box(out, stts);

    let stsc = begin_box(out, "stsc");
    fullbox(out);
    push_be_u32(out, 1); push_be_u32(out, 1); push_be_u32(out, 2); push_be_u32(out, 1);
    end_box(out, stsc);

    let stsz = begin_box(out, "stsz");
    fullbox(out);
    push_be_u32(out, 0); push_be_u32(out, 2); push_be_u32(out, 300); push_be_u32(out, 400);
    end_box(out, stsz);

    let co64 = begin_box(out, "co64");
    fullbox(out);
    push_be_u32(out, 1);
    push_be_u32(out, (chunk_off >> 32) as! u32);
    push_be_u32(out, (chunk_off & 0xFFFF_FFFF) as! u32);
    end_box(out, co64);

    end_box(out, stbl); end_box(out, minf); end_box(out, mdia); end_box(out, trak); end_box(out, moov);
}

fn test_mp4_co64_out_of_core() {
    let base: u64 = 0x1_0000_0200; // > 4 GiB
    var moov: u8[..2048] = [];
    build_co64_moov(moov, base);
    let info, st = kometa::mp4_parse(moov[..]);
    assert(st.ok());
    var cur, ok = kometa::mp4_open_samples(moov[..], info);
    assert(ok);
    let file_size: i64 = (base as! i64) + 1000;
    assert(kometa::mp4_seek_time_us_in_file(cur, moov[..], info, 22_000, file_size));
    let s1, st1 = kometa::mp4_next_sample_in_file(cur, moov[..], file_size);
    assert(st1.ok() && s1.sample_idx == 1);
    assert(s1.data.start == (base as! i64) + 300 && s1.data.end == (base as! i64) + 700);
}

fn main() {
    test_mp4_out_of_core_table();
    test_mp4_co64_out_of_core();
    test_webm_seekhead_and_out_of_core_cues();
    print("media extent tests ok\n");
}

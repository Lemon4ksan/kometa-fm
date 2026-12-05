// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Public single-threaded decode throughput benchmark for all `kometa_codec` decoders:
// WAV (i16, f32), FLAC, MP3, Ogg FLAC, Ogg Vorbis I, Ogg Opus (CELT FB stereo & SILK WB mono).
//
// Usage:
//   goose build -O2 -o benches/codec_bench benches/codec_bench.goose
//   ./benches/codec_bench benches/data 10
import std;
import os;
import kometa_codec from "..";

fn join_path(dir: const u8[:], file: const u8[:], out: u8[>..]&) {
    out.clear();
    for i in dir.len {
        out.push(dir[i]);
    }
    if dir.len > 0 && dir[dir.len - 1] != '/' && dir[dir.len - 1] != '\\' {
        out.push('/');
    }
    for i in file.len {
        out.push(file[i]);
    }
}

fn parse_i64_arg(s: const u8[:], fallback: i64) -> i64 {
    if s.len == 0 {
        return fallback;
    }
    var acc: i64 = 0;
    for i in s.len {
        let b = s[i];
        if b < '0' || b > '9' {
            return fallback;
        }
        acc = acc * 10 + (b - '0');
    }
    return if acc > 0 { acc } else { fallback };
}

fn report_bench(name: const u8[:], total_frames: i64, sr: i64, ch: i64, elapsed_ns: i64, sink: f64) {
    let audio_sec:     f64 = (total_frames as f64) / sr;
    let elapsed_ms:    f64 = elapsed_ns / 1000000.0;
    let total_samples: f64 = total_frames * ch;
    let msamp_s: f64 = if elapsed_ns > 0 {
        (total_samples / 1000000.0) / (elapsed_ns / 1000000000.0)
    } else {
        0.0
    };
    print("BENCH ", name, " ", audio_sec, " ", elapsed_ms, " ", msamp_s, " ", sink, "\n");
}

fn run_wav_pass(data: const u8[:], out: f32[:]) -> i64, i64, i64, f64 {
    var dec, err = kometa_codec::wav_init(data);
    if !err.ok() {
        return 0, 44100, 2, 0.0;
    }
    var pos:    i64 = dec.header.data_offset;
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    let ch: i64 = dec.header.info.channels;
    loop {
        if pos >= data.len {
            break;
        }
        let res = dec.decode_chunk(data[pos..], out);
        if !res.err.ok() || res.frames_written == 0 {
            break;
        }
        pos += res.bytes_consumed;
        frames += res.frames_written;
        sink += out[0];
    }
    return frames, dec.header.info.sample_rate, ch, sink;
}

fn bench_wav(name: const u8[:], data: const u8[:], loops: i64) {
    var out: f32[8192] = [0.0; 8192];
    let _, _, _, _ = run_wav_pass(data, out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_wav_pass(data, out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn run_flac_pass(dec: kometa_codec::FlacDecoder&, data: const u8[:], out: f32[:]) -> i64, i64, i64, f64 {
    dec = kometa_codec::FlacDecoder { .. };
    let off, err = dec.parse_stream_header(data);
    if !err.ok() {
        return 0, 44100, 2, 0.0;
    }
    var pos:    i64 = off;
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        if pos >= data.len {
            break;
        }
        let res = dec.decode_frame_f32(data[pos..], out);
        if !res.err.ok() || res.bytes_consumed == 0 {
            break;
        }
        pos += res.bytes_consumed;
        frames += res.frames_written;
        sink += out[0];
    }
    return frames, dec.stream_info.sample_rate, dec.stream_info.channels, sink;
}

fn bench_flac(data: const u8[:], loops: i64) {
    var dec = kometa_codec::FlacDecoder { .. };
    var out: f32[9216] = [0.0; 9216];
    let _, _, _, _ = run_flac_pass(dec, data, out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_flac_pass(dec, data, out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench("flac", total_frames, sr, ch, elapsed, sink);
}

fn run_mp3_pass(dec: kometa_codec::Mp3Decoder&, data: const u8[:], out: f32[:]) -> i64, i64, i64, f64 {
    dec.reset();
    var pos:    i64 = 0;
    var frames: i64 = 0;
    var sr:     i64 = 44100;
    var ch:     i64 = 2;
    var sink:   f64 = 0.0;
    while pos + 4 <= data.len {
        let res = dec.decode_frame(data[pos..], out);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() || res.bytes_consumed == 0 {
            pos += 1;
            continue;
        }
        pos += res.bytes_consumed;
        frames += res.frames_written;
        sr = dec.last_header.sample_rate;
        ch = dec.last_header.channels;
        sink += out[0];
    }
    return frames, sr, ch, sink;
}

fn bench_mp3(data: const u8[:], loops: i64) {
    var dec = kometa_codec::Mp3Decoder { .. };
    var out: f32[2304] = [0.0; 2304];
    let _, _, _, _ = run_mp3_pass(dec, data, out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_mp3_pass(dec, data, out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench("mp3_128k", total_frames, sr, ch, elapsed, sink);
}

fn run_ogg_flac_pass(dec: kometa_codec::OggFlacDecoder&, data: const u8[:], out: f32[:]) -> i64, i64, i64, f64 {
    let herr = dec.parse_headers(data);
    if !herr.ok() {
        return 0, 44100, 2, 0.0;
    }
    let info = dec.to_audio_info();
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        let res = dec.decode_packet_f32(data, out);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() {
            break;
        }
        frames += res.frames_written;
        if res.frames_written > 0 {
            sink += out[0];
        }
    }
    return frames, info.sample_rate, info.channels, sink;
}

fn bench_ogg_flac(data: const u8[:], loops: i64) {
    var dec = kometa_codec::OggFlacDecoder { .. };
    var out: f32[9216] = [0.0; 9216];
    let _, _, _, _ = run_ogg_flac_pass(dec, data, out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_ogg_flac_pass(dec, data, out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench("ogg_flac", total_frames, sr, ch, elapsed, sink);
}

fn run_ogg_vorbis_pass(dec: kometa_codec::OggVorbisDecoder&, data: const u8[:], out: f32[:]) -> i64, i64, i64, f64 {
    let herr = dec.parse_headers(data);
    if !herr.ok() {
        return 0, 44100, 2, 0.0;
    }
    let info = dec.to_audio_info();
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        let res = dec.decode_packet(data, out);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() {
            break;
        }
        frames += res.frames_written;
        if res.frames_written > 0 {
            sink += out[0];
        }
    }
    return frames, info.sample_rate, info.channels, sink;
}

fn bench_ogg_vorbis(data: const u8[:], loops: i64) {
    var dec = kometa_codec::OggVorbisDecoder { .. };
    var out: f32[16384] = [0.0; 16384];
    let _, _, _, _ = run_ogg_vorbis_pass(dec, data, out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_ogg_vorbis_pass(dec, data, out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench("ogg_vorbis", total_frames, sr, ch, elapsed, sink);
}

fn run_ogg_opus_pass(dec: kometa_codec::OggOpusDecoder&, data: const u8[:], out: f32[:]) -> i64, i64, i64, f64 {
    let herr = dec.parse_headers(data);
    if !herr.ok() {
        return 0, 48000, 2, 0.0;
    }
    let info = dec.to_audio_info();
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        let res = dec.decode_packet(data, out);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() {
            break;
        }
        frames += res.frames_written;
        if res.frames_written > 0 {
            sink += out[0];
        }
    }
    return frames, info.sample_rate, info.channels, sink;
}

fn bench_ogg_opus(name: const u8[:], data: const u8[:], loops: i64) {
    var dec = kometa_codec::OggOpusDecoder { .. };
    var out: f32[11520] = [0.0; 11520];
    let _, _, _, _ = run_ogg_opus_pass(dec, data, out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 48000;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_ogg_opus_pass(dec, data, out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn main() {
    var data_dir:  u8[>..] = [];
    var loops_buf: u8[>..] = [];
    if arg_count() >= 2 {
        arg(1, data_dir);
    } else {
        let def = "benches/data";
        for i in def.len {
            data_dir.push(def[i]);
        }
    }
    var loops: i64 = 10;
    if arg_count() >= 3 {
        arg(2, loops_buf);
        loops = parse_i64_arg(loops_buf[..], 10);
    }

    var p:   u8[>..] = [];
    var buf: u8[>..] = [];

    join_path(data_dir[..], "bench_wav_i16.wav", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_wav("wav_i16", buf[..], loops);
    }

    join_path(data_dir[..], "bench_wav_f32.wav", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_wav("wav_f32", buf[..], loops);
    }

    join_path(data_dir[..], "bench_flac.flac", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_flac(buf[..], loops);
    }

    join_path(data_dir[..], "bench_mp3_128k.mp3", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_mp3(buf[..], loops);
    }

    join_path(data_dir[..], "bench_ogg_flac.oga", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_ogg_flac(buf[..], loops);
    }

    join_path(data_dir[..], "bench_ogg_vorbis.ogg", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_ogg_vorbis(buf[..], loops);
    }

    join_path(data_dir[..], "bench_ogg_opus_celt.opus", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_ogg_opus("ogg_opus_celt", buf[..], loops);
    }

    join_path(data_dir[..], "bench_ogg_opus_silk.opus", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_ogg_opus("ogg_opus_silk", buf[..], loops);
    }
}

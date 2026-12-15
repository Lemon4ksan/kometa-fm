// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Public single-threaded decode and DSP throughput benchmark for `kometa`:
// WAV (i16, f32), FLAC, MP3, Ogg FLAC, Ogg Vorbis I, Ogg Opus (CELT/SILK),
// AAC-LC (ADTS stereo & 5.1), MP4/WebM demux+decode, `AudioStreamPipeline`,
// and `kometa_dsp` processing nodes (`FftWidePlan`, Biquad, Compressor, Delay,
// StereoPanner, WaveShaper 4x, IirFilter).
//
// Usage:
//   clutch build -O2 -o benches/codec_bench.exe benches/codec_bench.goose
//   ./benches/codec_bench benches/data 10
import std;
import os;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

var g_dec:      kometa_codec::AudioDecoder   = kometa_codec::AudioDecoder { .. };
var g_pipe:     kometa::AudioStreamPipeline  = kometa::AudioStreamPipeline { .. };
var g_fft_plan: kometa_dsp::FftWidePlan      = kometa_dsp::FftWidePlan { .. };
var g_fft_ws:   kometa_dsp::FftWideWorkspace = kometa_dsp::FftWideWorkspace { .. };
var g_delay:    kometa_dsp::StereoDelayLine  = kometa_dsp::StereoDelayLine { .. };
var g_pcm_out:  f32[49152]                   = [0.0; 49152];
var g_dsp_src:  f32[8192]                    = [0.0; 8192];
var g_dsp_work: f32[8192]                    = [0.0; 8192];
var g_dsp_mono: f32[16384]                   = [0.0; 16384];
var g_ws_curve: f32[1025]                    = [0.0; 1025];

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

fn bench_flac(name: const u8[:], data: const u8[:], loops: i64) {
    var dec = kometa_codec::FlacDecoder { .. };
    let _, _, _, _ = run_flac_pass(dec, data, g_pcm_out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_flac_pass(dec, data, g_pcm_out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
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

fn bench_ogg_vorbis(name: const u8[:], data: const u8[:], loops: i64) {
    var dec = kometa_codec::OggVorbisDecoder { .. };
    let _, _, _, _ = run_ogg_vorbis_pass(dec, data, g_pcm_out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_ogg_vorbis_pass(dec, data, g_pcm_out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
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
    let _, _, _, _ = run_ogg_opus_pass(dec, data, g_pcm_out[..]);

    var total_frames: i64 = 0;
    var sr:           i64 = 48000;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_ogg_opus_pass(dec, data, g_pcm_out[..]);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn report_dsp_bench(name: const u8[:], total_frames: i64, sr: i64, ch: i64, elapsed_ns: i64, sink: f64) {
    let audio_sec:     f64 = (total_frames as f64) / sr;
    let elapsed_ms:    f64 = elapsed_ns / 1000000.0;
    let total_samples: f64 = total_frames * ch;
    let msamp_s: f64 = if elapsed_ns > 0 {
        (total_samples / 1000000.0) / (elapsed_ns / 1000000000.0)
    } else {
        0.0
    };
    print("DSP_BENCH ", name, " ", audio_sec, " ", elapsed_ms, " ", msamp_s, " ", sink, "\n");
}

fn run_audio_decoder_pass(data: const u8[:]) -> i64, i64, i64, f64 {
    g_dec.reset();
    let herr = g_dec.init(data);
    if !herr.ok() {
        return 0, 44100, 2, 0.0;
    }
    let info = g_dec.info();
    let ch: i64 = info.channels;
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        let res = g_dec.decode_chunk(data, g_pcm_out[..]);
        if !res.err.ok() || res.frames_written == 0 {
            break;
        }
        frames += res.frames_written;
        sink += g_pcm_out[0];
    }
    return frames, info.sample_rate, ch, sink;
}

fn bench_audio_decoder(name: const u8[:], data: const u8[:], loops: i64) {
    let _, _, _, _ = run_audio_decoder_pass(data);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_audio_decoder_pass(data);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn run_mp4_pass(data: const u8[:]) -> i64, i64, i64, f64 {
    let info, st = kometa::mp4_parse(data);
    if !st.ok() || !info.audio.found {
        return 0, 44100, 2, 0.0;
    }
    g_dec.reset();
    var err = kometa_codec::CodecError.UnsupportedFormat;
    match info.audio.codec {
        Aac => { err = g_dec.init_raw_aac(info.audio.asc_bytes()); },
        Opus => { err = g_dec.init_raw_opus(info.audio.opus_head_bytes()); },
        Flac => { err = g_dec.init_raw_flac(info.audio.flac_streaminfo(data)); },
        Mp3 => { err = g_dec.init_raw_mp3(info.audio.sample_rate, info.audio.channels); },
        Alac => { err = g_dec.init_raw_alac(info.audio.alac_magic_cookie()); },
        Ac3 => { err = g_dec.init_raw_ac3(false, info.audio.sample_rate, info.audio.channels); },
        Eac3 => { err = g_dec.init_raw_ac3(true, info.audio.sample_rate, info.audio.channels); },
        Pcm => { return 0, 44100, 2, 0.0; },
        Adpcm => { return 0, 44100, 2, 0.0; },
        Unknown => { return 0, 44100, 2, 0.0; },
    }
    if !err.ok() {
        return 0, 44100, 2, 0.0;
    }
    var cur, ok = kometa::mp4_open_samples(data, info);
    if !ok {
        return 0, 44100, 2, 0.0;
    }
    let ainfo = g_dec.info();
    let ch: i64 = ainfo.channels;
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        let smp, sst = cur.next(data);
        if !sst.ok() || sst == kometa::Mp4Status.End {
            break;
        }
        let pkt = smp.slice(data);
        if pkt.len == 0 {
            break;
        }
        let res = g_dec.decode_raw_packet(pkt, g_pcm_out[..]);
        if !res.err.ok() {
            break;
        }
        frames += res.frames_written;
        if res.frames_written > 0 {
            sink += g_pcm_out[0];
        }
    }
    return frames, ainfo.sample_rate, ch, sink;
}

fn bench_mp4(name: const u8[:], data: const u8[:], loops: i64) {
    let _, _, _, _ = run_mp4_pass(data);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_mp4_pass(data);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn run_webm_pass(data: const u8[:]) -> i64, i64, i64, f64 {
    let info, st = kometa::webm_parse(data);
    if !st.ok() || !info.audio.found {
        return 0, 48000, 2, 0.0;
    }
    g_dec.reset();
    var err = kometa_codec::CodecError.UnsupportedFormat;
    match info.audio.codec {
        Opus => { err = g_dec.init_raw_opus(info.audio.codec_private_bytes(data)); },
        Vorbis => {
            let cp = info.audio.codec_private_bytes(data);
            let p0, ok0 = kometa::vorbis_header_packet(cp, 0);
            let p1, ok1 = kometa::vorbis_header_packet(cp, 1);
            let p2, ok2 = kometa::vorbis_header_packet(cp, 2);
            if !ok0 || !ok1 || !ok2 {
                return 0, 44100, 2, 0.0;
            }
            err = g_dec.init_raw_vorbis(p0, p1, p2);
        },
        Flac => { err = g_dec.init_raw_flac(info.audio.flac_streaminfo_bytes(data)); },
        Ac3 => { return 0, 48000, 2, 0.0; },
        Eac3 => { return 0, 48000, 2, 0.0; },
        Aac => { return 0, 48000, 2, 0.0; },
        Mp3 => { return 0, 48000, 2, 0.0; },
        Mp2 => { return 0, 48000, 2, 0.0; },
        Alac => { return 0, 48000, 2, 0.0; },
        Pcm => { return 0, 48000, 2, 0.0; },
        MsAcm => { return 0, 48000, 2, 0.0; },
        Unknown => { return 0, 48000, 2, 0.0; },
    }
    if !err.ok() {
        return 0, 48000, 2, 0.0;
    }
    var cur, ok = kometa::webm_open_clusters(data, info);
    if !ok {
        return 0, 48000, 2, 0.0;
    }
    let ainfo = g_dec.info();
    let ch: i64 = ainfo.channels;
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        let smp, sst = cur.next(data);
        if !sst.ok() || sst == kometa::WebmStatus.End {
            break;
        }
        let pkt = smp.slice(data);
        if pkt.len == 0 {
            break;
        }
        let res = g_dec.decode_raw_packet(pkt, g_pcm_out[..]);
        if !res.err.ok() {
            break;
        }
        frames += res.frames_written;
        if res.frames_written > 0 {
            sink += g_pcm_out[0];
        }
    }
    return frames, ainfo.sample_rate, ch, sink;
}

fn bench_webm(name: const u8[:], data: const u8[:], loops: i64) {
    let _, _, _, _ = run_webm_pass(data);

    var total_frames: i64 = 0;
    var sr:           i64 = 48000;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_webm_pass(data);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn run_asf_pass(data: const u8[:]) -> i64, i64, i64, f64 {
    let info, st = kometa::asf_parse(data);
    if !st.ok() || !info.audio.found {
        return 0, 44100, 2, 0.0;
    }
    var cur = kometa::AsfPacketCursor { .. };
    if !kometa::asf_open_packets_into(cur, data, info) {
        return 0, 44100, 2, 0.0;
    }
    g_dec.reset();
    let err = g_dec.init_raw_wma(
        info.audio.format_tag,
        info.audio.channels,
        info.audio.sample_rate,
        info.audio.avg_bytes_per_sec,
        info.audio.block_align,
        info.audio.bits_per_sample,
        info.audio.codec_data_bytes(),
    );
    if !err.ok() {
        return 0, 44100, 2, 0.0;
    }
    let ainfo = g_dec.info();
    let ch: i64 = ainfo.channels;
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        let pkt_n, pst = cur.next(data);
        if !pst.ok() || pst == kometa::AsfStatus.End {
            break;
        }
        let pkt = pkt_n.slice(cur, data);
        if pkt.len == 0 {
            continue;
        }
        var off: i64 = 0;
        loop {
            if off >= pkt.len {
                break;
            }
            let res = g_dec.decode_raw_packet(pkt[off..], g_pcm_out[..]);
            if !res.err.ok() {
                break;
            }
            if res.frames_written > 0 {
                frames += res.frames_written;
                sink += g_pcm_out[0];
            }
            if res.bytes_consumed > 0 {
                off += res.bytes_consumed;
            } else if res.frames_written == 0 {
                break;
            }
        }
    }
    loop {
        let fres = g_dec.decode_raw_packet(data[0..0], g_pcm_out[..]);
        if !fres.err.ok() || fres.frames_written == 0 {
            break;
        }
        frames += fres.frames_written;
        sink += g_pcm_out[0];
    }
    return frames, ainfo.sample_rate, ch, sink;
}

fn bench_asf(name: const u8[:], data: const u8[:], loops: i64) {
    let _, _, _, _ = run_asf_pass(data);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_asf_pass(data);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn run_pipeline_pass(data: const u8[:]) -> i64, i64, i64, f64 {
    kometa::pipeline_init(g_pipe, kometa::StreamPipelineConfig { .. });
    g_dec.reset();
    var pos:    i64 = 0;
    var frames: i64 = 0;
    var sink:   f64 = 0.0;
    loop {
        if pos < data.len {
            let end = min(pos + 16384, data.len);
            let accepted = g_pipe.feed_bytes(data[pos..end]);
            pos += accepted;
            if pos >= data.len {
                g_pipe.mark_eos();
            }
        } else if !g_pipe.is_eos() {
            g_pipe.mark_eos();
        }

        let res = g_pipe.decode_step(g_dec, g_pcm_out[..]);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            if pos >= data.len && g_pipe.is_eos() {
                break;
            }
            continue;
        }
        if !res.err.ok() || res.frames_written == 0 {
            if res.err.ok() && pos >= data.len {
                break;
            }
            if !res.err.ok() {
                break;
            }
        }
        frames += res.frames_written;
        if res.frames_written > 0 {
            sink += g_pcm_out[0];
        }
    }
    let info = g_dec.info();
    let sr: i64 = if info.sample_rate > 0 { info.sample_rate } else { 44100 };
    let ch: i64 = if info.channels > 0 { info.channels } else { 2 };
    return frames, sr, ch, sink;
}

fn bench_pipeline(name: const u8[:], data: const u8[:], loops: i64) {
    let _, _, _, _ = run_pipeline_pass(data);

    var total_frames: i64 = 0;
    var sr:           i64 = 44100;
    var ch:           i64 = 2;
    var sink:         f64 = 0.0;
    let t0 = clock_ns();
    for _ in loops {
        let f, s, c, sk = run_pipeline_pass(data);
        total_frames += f;
        sr = s;
        ch = c;
        sink += sk;
    }
    let elapsed = clock_ns() - t0;
    report_bench(name, total_frames, sr, ch, elapsed, sink);
}

fn dsp_init_inputs() {
    for f in 4096 {
        let t: f64 = f / 48000.0;
        let l: f32 = (0.35 * kometa_dsp::dsp_sin(6.283185307179586 * 220.0 * t)
            + 0.18 * kometa_dsp::dsp_sin(6.283185307179586 * 880.0 * t)) as f32;
        let r: f32 = (0.35 * kometa_dsp::dsp_cos(6.283185307179586 * 330.0 * t)
            + 0.15 * kometa_dsp::dsp_sin(6.283185307179586 * 1320.0 * t)) as f32;
        g_dsp_src[f * 2] = l;
        g_dsp_src[f * 2 + 1] = r;
    }
    for i in 16384 {
        let t: f64 = i / 48000.0;
        g_dsp_mono[i] = (0.4 * kometa_dsp::dsp_sin(6.283185307179586 * 440.0 * t)
            + 0.2 * kometa_dsp::dsp_cos(6.283185307179586 * 1760.0 * t)) as f32;
    }
    for i in 1025 {
        let x: f64 = (i / 512.0) - 1.0;
        let x3 = x * x * x;
        g_ws_curve[i] = clamp(x - 0.33333333 * x3, -1.0, 1.0) as f32;
    }
}

fn dsp_reset_work() {
    for i in 8192 {
        g_dsp_work[i] = g_dsp_src[i];
    }
}

fn bench_dsp_all(loops: i64) {
    dsp_init_inputs();

    // 1 & 2. FftWidePlan 2048 & 16384 (48 kHz mono frames).
    let ok2k = g_fft_plan.init(2048, kometa_dsp::FftWindowKind.Blackman);
    if ok2k {
        let iters2k = loops * 400;
        let _, _ = g_fft_plan.analyze_pcm(g_fft_ws, g_dsp_mono[..2048], 0.0);
        var sink: f64 = 0.0;
        let t0 = clock_ns();
        for _ in iters2k {
            let bins, _ = g_fft_plan.analyze_pcm(g_fft_ws, g_dsp_mono[..2048], 0.0);
            sink += g_fft_ws.mag_db[bins >> 2];
        }
        report_dsp_bench("fft_wide_2048", iters2k * 2048, 48000, 1, clock_ns() - t0, sink);
    }

    let ok16k = g_fft_plan.init(16384, kometa_dsp::FftWindowKind.Blackman);
    if ok16k {
        let iters16k = loops * 50;
        let _, _ = g_fft_plan.analyze_pcm(g_fft_ws, g_dsp_mono[..], 0.0);
        var sink: f64 = 0.0;
        let t0 = clock_ns();
        for _ in iters16k {
            let bins, _ = g_fft_plan.analyze_pcm(g_fft_ws, g_dsp_mono[..], 0.0);
            sink += g_fft_ws.mag_db[bins >> 2];
        }
        report_dsp_bench("fft_wide_16384", iters16k * 16384, 48000, 1, clock_ns() - t0, sink);
    }

    let st_iters = loops * 200;

    // 3. BiquadStereo Peaking EQ.
    dsp_reset_work();
    let bq_c, _ = kometa_dsp::biquad_design(kometa_dsp::BiquadKind.Peaking, 48000.0, 1000.0, 1.0, 0.0);
    var bq = kometa_dsp::BiquadStereo { coeffs: bq_c, .. };
    bq.process_stereo(g_dsp_work[..]);
    var sink_bq: f64 = 0.0;
    let t_bq = clock_ns();
    for _ in st_iters {
        bq.process_stereo(g_dsp_work[..]);
        sink_bq += g_dsp_work[0];
    }
    report_dsp_bench("biquad_stereo", st_iters * 4096, 48000, 2, clock_ns() - t_bq, sink_bq);

    // 4. CompressorStereo.
    dsp_reset_work();
    var comp, _ = kometa_dsp::compressor_init(kometa_dsp::CompressorConfig { sample_rate: 48000.0, .. });
    comp.process_stereo(g_dsp_work[..]);
    var sink_cp: f64 = 0.0;
    let t_cp = clock_ns();
    for i in st_iters {
        if (i & 31) == 0 {
            dsp_reset_work();
        }
        comp.process_stereo(g_dsp_work[..]);
        sink_cp += g_dsp_work[0];
    }
    report_dsp_bench("compressor_stereo", st_iters * 4096, 48000, 2, clock_ns() - t_cp, sink_cp);

    // 5. StereoDelayLine (50 ms linear fractional).
    dsp_reset_work();
    let _ = g_delay.init(48000.0, 0.5, kometa_dsp::DelayInterp.Linear);
    g_delay.process_stereo(g_dsp_work[..], 0.05);
    var sink_dl: f64 = 0.0;
    let t_dl = clock_ns();
    for _ in st_iters {
        g_delay.process_stereo(g_dsp_work[..], 0.05);
        sink_dl += g_dsp_work[0];
    }
    report_dsp_bench("delay_stereo", st_iters * 4096, 48000, 2, clock_ns() - t_dl, sink_dl);

    // 6. StereoPanner (`pan = 0.25`, periodic source refresh avoids amplitude collapse).
    dsp_reset_work();
    let pan = kometa_dsp::stereopanner_init(0.25);
    pan.process_stereo(g_dsp_work[..]);
    var sink_pn: f64 = 0.0;
    let t_pn = clock_ns();
    for i in st_iters {
        if (i & 15) == 0 {
            dsp_reset_work();
        }
        pan.process_stereo(g_dsp_work[..]);
        sink_pn += g_dsp_work[0];
    }
    report_dsp_bench("stereopanner", st_iters * 4096, 48000, 2, clock_ns() - t_pn, sink_pn);

    // 7. WaveShaper 4x oversampling.
    dsp_reset_work();
    var ws = kometa_dsp::waveshaper_init(kometa_dsp::WaveShaperOversample.X4);
    let _ = ws.set_curve(g_ws_curve[..]);
    ws.process_stereo(g_dsp_work[..]);
    var sink_ws: f64 = 0.0;
    let t_ws = clock_ns();
    for i in st_iters {
        if (i & 7) == 0 {
            dsp_reset_work();
        }
        ws.process_stereo(g_dsp_work[..]);
        sink_ws += g_dsp_work[0];
    }
    report_dsp_bench("waveshaper_4x", st_iters * 4096, 48000, 2, clock_ns() - t_ws, sink_ws);

    // 8. IirFilter (4-tap unity-DC normalized IIR).
    dsp_reset_work();
    let ff: f64[4] = [0.125, 0.25, 0.25, 0.125];
    let fb: f64[4] = [1.0, -0.4, 0.2, -0.05];
    var iir, _ = kometa_dsp::iir_init(ff[..], fb[..]);
    iir.process_stereo(g_dsp_work[..]);
    var sink_iir: f64 = 0.0;
    let t_iir = clock_ns();
    for _ in st_iters {
        iir.process_stereo(g_dsp_work[..]);
        sink_iir += g_dsp_work[0];
    }
    report_dsp_bench("iir_filter", st_iters * 4096, 48000, 2, clock_ns() - t_iir, sink_iir);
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
        bench_flac("flac", buf[..], loops);
    }

    join_path(data_dir[..], "bench_flac_51.flac", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_flac("flac_51", buf[..], loops);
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
        bench_ogg_vorbis("ogg_vorbis", buf[..], loops);
    }

    join_path(data_dir[..], "bench_ogg_vorbis_51.ogg", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_ogg_vorbis("ogg_vorbis_51", buf[..], loops);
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

    join_path(data_dir[..], "bench_ogg_opus_51.opus", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_ogg_opus("ogg_opus_51", buf[..], loops);
    }

    join_path(data_dir[..], "bench_aac_adts_128k.aac", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("aac_adts_128k", buf[..], loops);
    }

    join_path(data_dir[..], "bench_aac_adts_51.aac", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("aac_adts_51", buf[..], loops);
    }

    join_path(data_dir[..], "bench_mp4_aac_lc.m4a", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_mp4("mp4_aac_lc", buf[..], loops);
        bench_pipeline("pipeline_mp4_aac", buf[..], loops);
    }

    join_path(data_dir[..], "bench_mp4_opus.mp4", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_mp4("mp4_opus", buf[..], loops);
    }

    join_path(data_dir[..], "bench_mp4_flac.mp4", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_mp4("mp4_flac", buf[..], loops);
    }

    join_path(data_dir[..], "bench_webm_opus.webm", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_webm("webm_opus", buf[..], loops);
    }

    join_path(data_dir[..], "bench_webm_vorbis.webm", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_webm("webm_vorbis", buf[..], loops);
    }

    join_path(data_dir[..], "bench_wav_ms_adpcm.wav", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("wav_ms_adpcm", buf[..], loops);
    }

    join_path(data_dir[..], "bench_wav_ima_adpcm.wav", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("wav_ima_adpcm", buf[..], loops);
    }

    join_path(data_dir[..], "bench_aiff_i16.aiff", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("aiff_i16", buf[..], loops);
    }

    join_path(data_dir[..], "bench_dsd_dsf.dsf", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("dsd_dsf", buf[..], loops);
    }

    join_path(data_dir[..], "bench_dsd128_dsf.dsf", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("dsd128_dsf", buf[..], loops);
    }

    join_path(data_dir[..], "bench_dsd_dff.dff", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("dsd_dff", buf[..], loops);
    }

    join_path(data_dir[..], "bench_mp4_alac.mp4", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_mp4("mp4_alac", buf[..], loops);
    }

    join_path(data_dir[..], "bench_ac3.ac3", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("ac3", buf[..], loops);
    }

    join_path(data_dir[..], "bench_ac3_51.ac3", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("ac3_51", buf[..], loops);
    }

    join_path(data_dir[..], "bench_eac3.eac3", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("eac3", buf[..], loops);
    }

    join_path(data_dir[..], "bench_eac3_51.eac3", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("eac3_51", buf[..], loops);
    }

    join_path(data_dir[..], "bench_wavpack.wv", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("wavpack", buf[..], loops);
    }

    join_path(data_dir[..], "bench_wma_v2.wma", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_asf("wma_v2", buf[..], loops);
    }

    join_path(data_dir[..], "bench_wma_v1.wma", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_asf("wma_v1", buf[..], loops);
    }

    let short_loops = loops * 200;

    join_path(data_dir[..], "bench_ape.ape", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("ape", buf[..], short_loops);
    }

    join_path(data_dir[..], "bench_mpc_sv8.mpc", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("mpc_sv8", buf[..], short_loops);
    }

    join_path(data_dir[..], "bench_he_aac_sbr.aac", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_audio_decoder("he_aac_sbr", buf[..], short_loops);
    }

    join_path(data_dir[..], "bench_wma_pro.asf", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_asf("wma_pro", buf[..], short_loops);
    }

    join_path(data_dir[..], "bench_wma_lossless.asf", p);
    buf.clear();
    if read_file(p[..], buf) {
        bench_asf("wma_lossless", buf[..], short_loops);
    }

    bench_dsp_all(loops);
}

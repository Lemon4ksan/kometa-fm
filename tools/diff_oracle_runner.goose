// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Differential conformance oracle runner for `kometa` and `kometa_codec`.
// Decodes an input file via `AudioDecoder` or `AudioStreamPipeline` (optionally with
// mid-stream `seek_to_ms` or stereo downmix), writes interleaved IEEE 754 `f32le` PCM,
// and prints a single machine-parseable `ORACLE` summary line.
//
// Usage:
//   diff_oracle_runner <mode> <in_path> <out_pcm_f32le_path> [chunk_bytes] [seek_ms]
//   mode: decoder | pipeline | pipeline_downmix
import std;
import os;
import binary;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

const DEFAULT_CHUNK_BYTES: i64 = 257;
const PCM_FLUSH_THRESHOLD: i64 = 65536;

// Global decoder/pipeline/PCM buffers keep stack frames minimal under both `-O2` and `-O0 --debug`.
var g_pipe = kometa::AudioStreamPipeline { .. };
var g_dec = kometa_codec::AudioDecoder { .. };
var g_pcm:       f32[kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32];
var g_in_data:   u8[>..]                                       = [];
var g_out_chunk: u8[>..]                                       = [];

fn eq_bytes(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len {
        return false;
    }
    for i in a.len {
        if a[i] != b[i] {
            return false;
        }
    }
    return true;
}

fn parse_nonneg_i64(s: const u8[:], fallback: i64) -> i64 {
    if s.len == 0 {
        return fallback;
    }
    var acc: i64 = 0;
    for i in s.len {
        let b = s[i];
        if b < '0' || b > '9' {
            return fallback;
        }
        let d: i64 = b - '0';
        if acc > (9_223_372_036_854_775_807 - d) / 10 {
            return fallback;
        }
        acc = acc * 10 + d;
    }
    return acc;
}

fn container_name(kind: kometa::StreamContainerKind) -> const u8[:] {
    match kind {
        Unprobed => { return "unprobed"; },
        Elementary => { return "elementary"; },
        Mp4 => { return "mp4"; },
        Webm => { return "webm"; },
        Asf => { return "asf"; },
    }
}

fn codec_name(fmt: kometa_codec::AudioFormat) -> const u8[:] {
    match fmt {
        Unknown => { return "unknown"; },
        Wav => { return "wav"; },
        Pcm => { return "pcm"; },
        Aiff => { return "aiff"; },
        Flac => { return "flac"; },
        Alac => { return "alac"; },
        Mp3 => { return "mp3"; },
        AacAdts => { return "aac"; },
        OggOpus => { return "opus"; },
        OggVorbis => { return "vorbis"; },
        OggFlac => { return "ogg_flac"; },
        Dsd => { return "dsd"; },
        Ac3 => { return "ac3"; },
        Eac3 => { return "eac3"; },
        WavPack => { return "wavpack"; },
        Ape => { return "ape"; },
        Mpc => { return "mpc"; },
        Wma => { return "wma"; },
    }
}

fn error_name(err: kometa_codec::CodecError) -> const u8[:] {
    match err {
        None => { return "None"; },
        NeedMoreInput => { return "NeedMoreInput"; },
        OutputBufferTooSmall => { return "OutputBufferTooSmall"; },
        InvalidMagic => { return "InvalidMagic"; },
        InvalidHeader => { return "InvalidHeader"; },
        UnsupportedFormat => { return "UnsupportedFormat"; },
        UnsupportedChannelLayout => { return "UnsupportedChannelLayout"; },
        UnsupportedSampleRate => { return "UnsupportedSampleRate"; },
        UnsupportedBitDepth => { return "UnsupportedBitDepth"; },
        UnsupportedBlockSize => { return "UnsupportedBlockSize"; },
        CorruptedBitstream => { return "CorruptedBitstream"; },
        ChecksumMismatch => { return "ChecksumMismatch"; },
        InvalidHuffmanCode => { return "InvalidHuffmanCode"; },
        ReservedField => { return "ReservedField"; },
        BackendUnavailable => { return "BackendUnavailable"; },
    }
}

fn flush_pcm_chunk(out_path: const u8[:]) -> bool {
    if g_out_chunk.len == 0 {
        return true;
    }
    let ok = append_file(out_path, g_out_chunk[..]);
    g_out_chunk.clear();
    return ok;
}

fn write_pcm_samples(out_path: const u8[:], pcm: const f32[:], sample_count: i64, nan_count: i64&) -> bool {
    for i in sample_count {
        let bits = binary::bits_of_f32(pcm[i]);
        if (bits & 0x7F80_0000) == 0x7F80_0000 {
            nan_count += 1;
        }
        binary::write_u32le(g_out_chunk, bits);
        if g_out_chunk.len >= PCM_FLUSH_THRESHOLD {
            if !flush_pcm_chunk(out_path) {
                return false;
            }
        }
    }
    return true;
}

fn run_decoder_mode(out_path: const u8[:], seek_ms: i64) {
    g_dec.reset();
    let init_err = g_dec.init(g_in_data[..]);
    if !init_err.ok() {
        write_stderr("diff_oracle_runner: decoder init failed: ");
        write_stderr(error_name(init_err));
        write_stderr("\n");
        abort("decoder init failed");
    }

    var seek_ok: i64 = 1;
    if seek_ms > 0 {
        let serr = g_dec.seek_to_ms(g_in_data[..], seek_ms as! u64);
        seek_ok = if serr.ok() { 1 } else { 0 };
    }

    var total_frames: i64 = 0;
    var nan_count:    i64 = 0;
    if seek_ok == 1 {
        loop {
            let res = g_dec.decode_chunk(g_in_data[..], g_pcm[..]);
            if res.err == kometa_codec::CodecError.NeedMoreInput {
                break;
            }
            if !res.err.ok() {
                write_stderr("diff_oracle_runner: decoder decode_chunk failed: ");
                write_stderr(error_name(res.err));
                write_stderr("\n");
                abort("decoder decode_chunk failed");
            }
            if res.frames_written == 0 && res.bytes_consumed == 0 {
                break;
            }
            let info = g_dec.info();
            let ch: i64 = info.channels;
            if res.frames_written > 0 && ch > 0 {
                if !write_pcm_samples(out_path, g_pcm[..], res.frames_written * ch, nan_count) {
                    write_stderr("diff_oracle_runner: failed writing PCM output\n");
                    abort("write PCM failed");
                }
                total_frames += res.frames_written;
            }
        }
    }

    if !flush_pcm_chunk(out_path) {
        write_stderr("diff_oracle_runner: failed flushing PCM output\n");
        abort("flush PCM failed");
    }

    let info = g_dec.info();
    print(
        "ORACLE sr=",
        info.sample_rate,
        " ch=",
        info.channels,
        " frames=",
        total_frames,
        " nan=",
        nan_count,
        " seek_ok=",
        seek_ok,
        " container=elementary codec=",
        codec_name(info.format),
        "\n",
    );
}

fn drain_pipeline_pcm(out_path: const u8[:], total_frames: i64&, nan_count: i64&) -> bool {
    var progressed = false;
    loop {
        let res = g_pipe.decode_step(g_dec, g_pcm[..]);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() {
            write_stderr("diff_oracle_runner: pipeline decode_step failed: ");
            write_stderr(error_name(res.err));
            write_stderr("\n");
            abort("pipeline decode_step failed");
        }
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            break;
        }
        progressed = true;
        let info = g_dec.info();
        let ch: i64 = info.channels;
        if res.frames_written > 0 && ch > 0 {
            if !write_pcm_samples(out_path, g_pcm[..], res.frames_written * ch, nan_count) {
                write_stderr("diff_oracle_runner: failed writing PCM output\n");
                abort("write PCM failed");
            }
            total_frames += res.frames_written;
        }
    }
    return progressed;
}

fn run_pipeline_mode(out_path: const u8[:], chunk_bytes: i64, seek_ms: i64, downmix_stereo: bool) {
    kometa::pipeline_init(
        g_pipe,
        kometa::StreamPipelineConfig {
            downmix_stereo: downmix_stereo,
            ..
        },
    );
    g_dec.reset();

    var total_frames: i64 = 0;
    var nan_count:    i64 = 0;
    var seek_ok:      i64 = 1;
    let in_len = g_in_data.len;

    if seek_ms > 0 {
        var pos: i64 = 0;
        while pos < in_len {
            var take = in_len - pos;
            if take > chunk_bytes {
                take = chunk_bytes;
            }
            let fed = g_pipe.feed_bytes(g_in_data[pos..pos + take]);
            if fed <= 0 {
                write_stderr("diff_oracle_runner: seek input exceeds pipeline buffer capacity\n");
                abort("seek input exceeds pipeline buffer capacity");
            }
            pos += fed;
        }
        g_pipe.mark_eos();

        // Probe-decode a minimal step to initialize container & decoder without compacting prefix bytes.
        var probe = g_pipe.decode_step(g_dec, g_pcm[..256]);
        if probe.err == kometa_codec::CodecError.OutputBufferTooSmall {
            probe = g_pipe.decode_step(g_dec, g_pcm[..]);
        }
        if !probe.err.ok() {
            write_stderr("diff_oracle_runner: pipeline seek probe failed: ");
            write_stderr(error_name(probe.err));
            write_stderr("\n");
            abort("pipeline seek probe failed");
        }

        let serr = g_pipe.seek_to_ms(g_dec, seek_ms as! u64);
        seek_ok = if serr.ok() { 1 } else { 0 };
        if seek_ok == 1 {
            let _ = drain_pipeline_pcm(out_path, total_frames, nan_count);
        }
    } else {
        var pos: i64 = 0;
        while pos < in_len || !g_pipe.is_eos() {
            var fed_now: i64 = 0;
            if pos < in_len {
                var take = in_len - pos;
                if take > chunk_bytes {
                    take = chunk_bytes;
                }
                fed_now = g_pipe.feed_bytes(g_in_data[pos..pos + take]);
                pos += fed_now;
                if pos >= in_len {
                    g_pipe.mark_eos();
                }
            }
            let drained = drain_pipeline_pcm(out_path, total_frames, nan_count);
            if fed_now == 0 && !drained && pos < in_len {
                write_stderr("diff_oracle_runner: pipeline backpressure stall\n");
                abort("pipeline backpressure stall");
            }
        }
    }

    if !flush_pcm_chunk(out_path) {
        write_stderr("diff_oracle_runner: failed flushing PCM output\n");
        abort("flush PCM failed");
    }

    let info = g_dec.info();
    print(
        "ORACLE sr=",
        info.sample_rate,
        " ch=",
        info.channels,
        " frames=",
        total_frames,
        " nan=",
        nan_count,
        " seek_ok=",
        seek_ok,
        " container=",
        container_name(g_pipe.container),
        " codec=",
        codec_name(info.format),
        "\n",
    );
}

fn main() {
    if arg_count() < 4 {
        write_stderr("usage: diff_oracle_runner <mode> <in_path> <out_pcm_f32le_path> [chunk_bytes] [seek_ms]\n");
        abort("missing arguments");
    }

    var mode_buf:  u8[>..] = [];
    var in_path:   u8[>..] = [];
    var out_path:  u8[>..] = [];
    var chunk_arg: u8[>..] = [];
    var seek_arg:  u8[>..] = [];

    arg(1, mode_buf);
    arg(2, in_path);
    arg(3, out_path);

    var chunk_bytes: i64 = DEFAULT_CHUNK_BYTES;
    if arg_count() >= 5 {
        arg(4, chunk_arg);
        let parsed_chunk = parse_nonneg_i64(chunk_arg[..], DEFAULT_CHUNK_BYTES);
        if parsed_chunk > 0 {
            chunk_bytes = parsed_chunk;
        }
    }

    var seek_ms: i64 = 0;
    if arg_count() >= 6 {
        arg(5, seek_arg);
        seek_ms = parse_nonneg_i64(seek_arg[..], 0);
    }

    g_in_data.clear();
    if !read_file(in_path[..], g_in_data) {
        write_stderr("diff_oracle_runner: failed reading input file\n");
        abort("read input failed");
    }

    g_out_chunk.clear();
    if !write_file(out_path[..], g_out_chunk[..]) {
        write_stderr("diff_oracle_runner: failed creating output PCM file\n");
        abort("create output failed");
    }

    if eq_bytes(mode_buf[..], "decoder") {
        run_decoder_mode(out_path[..], seek_ms);
    } else if eq_bytes(mode_buf[..], "pipeline") {
        run_pipeline_mode(out_path[..], chunk_bytes, seek_ms, false);
    } else if eq_bytes(mode_buf[..], "pipeline_downmix") {
        run_pipeline_mode(out_path[..], chunk_bytes, seek_ms, true);
    } else {
        write_stderr("diff_oracle_runner: unknown mode (expected decoder | pipeline | pipeline_downmix)\n");
        abort("unknown mode");
    }
}

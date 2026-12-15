// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Standalone CLI entry point for kometa-fm (`version`, `help`, `probe`, `verify-flac`).
import std;
import os;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

var g_in:   u8[>..]                                       = [];
var g_dec:  kometa_codec::AudioDecoder                    = kometa_codec::AudioDecoder { .. };
var g_pipe: kometa::AudioStreamPipeline                   = kometa::AudioStreamPipeline { .. };
var g_flac: kometa_codec::FlacDecoder                     = kometa_codec::FlacDecoder { .. };
var g_pcm:  f32[kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32];

fn print_usage(to_stderr: bool) {
    let msg = "usage: kometa-fm <command> [args]\ncommands:\n  version              print kometa-fm version\n  probe <file>         inspect container, codec, audio format, and metadata tags\n  verify-flac <file>   decode FLAC stream and verify STREAMINFO MD5 checksum\n  help                 show this help\n";
    if to_stderr {
        write_stderr(msg);
    } else {
        print(msg);
    }
}

fn format_name(fmt: kometa_codec::AudioFormat) -> const u8[:] {
    return match fmt {
        Unknown => "unknown",
        Wav => "wav",
        Pcm => "pcm",
        Aiff => "aiff",
        Flac => "flac",
        Alac => "alac",
        Mp3 => "mp3",
        AacAdts => "aac",
        OggOpus => "opus",
        OggVorbis => "vorbis",
        OggFlac => "ogg_flac",
        Dsd => "dsd",
        Ac3 => "ac3",
        Eac3 => "eac3",
        WavPack => "wavpack",
        Ape => "ape",
        Mpc => "mpc",
        Wma => "wma",
    };
}

fn container_label(kind: kometa::StreamContainerKind) -> const u8[:] {
    return match kind {
        Unprobed => "unprobed",
        Elementary => "elementary",
        Mp4 => "mp4",
        Webm => "webm",
        Asf => "asf",
    };
}

fn push_hex_digest(bytes: const u8[16]&, out: u8[..64]&) {
    let hex = "0123456789abcdef";
    out.clear();
    for i in 16 {
        let b: i64 = bytes[i];
        out.push(hex[(b >> 4) & 0x0F]);
        out.push(hex[b & 0x0F]);
    }
}

fn cmd_probe(path: const u8[:]) -> i32 {
    g_in.clear();
    if !read_file(path, g_in) {
        write_stderr("kometa-fm probe: failed to read file\n");
        return 1;
    }

    var tags = kometa::TrackTagInfo { .. };
    var cov: u8[..4096] = [];
    let _ = kometa::media_extract_track_tags(g_in[..], tags, cov);

    kometa::pipeline_init(g_pipe, kometa::StreamPipelineConfig { .. });
    g_dec.reset();
    let in_len = g_in.len;
    var pos: i64 = 0;
    while !g_dec.ready && (pos < in_len || !g_pipe.is_eos()) {
        if pos < in_len {
            let take = min(16384, in_len - pos);
            let fed = g_pipe.feed_bytes(g_in[pos..pos + take]);
            pos += fed;
            if pos >= in_len {
                g_pipe.mark_eos();
            }
            if fed == 0 && !g_pipe.is_eos() {
                break;
            }
        }
        let res = g_pipe.decode_step(g_dec, g_pcm[..]);
        if !res.err.ok() && res.err != kometa_codec::CodecError.NeedMoreInput {
            break;
        }
        if pos >= in_len && g_pipe.is_eos() && res.err == kometa_codec::CodecError.NeedMoreInput && res.frames_written == 0 {
            break;
        }
    }

    let info = g_dec.info();
    let sr:  u32 = if info.sample_rate > 0 { info.sample_rate } else { tags.sample_rate_hz };
    let ch:  u8  = if info.channels > 0 { info.channels } else { tags.channels };
    let bps: u8  = if info.bits_per_sample > 0 { info.bits_per_sample } else { tags.bit_depth };
    let fmt_s = format_name(info.format);

    if info.format == kometa_codec::AudioFormat.Unknown && !tags.found {
        write_stderr("kometa-fm probe: unrecognized or corrupted audio input\n");
        return 1;
    }

    print(
        "file: ", path,
        "\nbytes: ", g_in.len,
        "\ncontainer: ", container_label(g_pipe.container),
        "\nformat: ", fmt_s,
        "\nsample_rate_hz: ", sr,
        "\nchannels: ", ch,
        "\nbits_per_sample: ", bps,
        "\nbitrate_kbps: ", tags.bitrate_kbps,
        "\nhas_cover: ", tags.has_cover, "\n",
    );
    let ts = kometa::title_slice(tags);
    let ars = kometa::artist_slice(tags);
    let als = kometa::album_slice(tags);
    let ys = kometa::year_slice(tags);
    if ts.len > 0 { print("title: ", ts, "\n"); }
    if ars.len > 0 { print("artist: ", ars, "\n"); }
    if als.len > 0 { print("album: ", als, "\n"); }
    if ys.len > 0 { print("year: ", ys, "\n"); }
    return 0;
}

fn cmd_verify_flac(path: const u8[:]) -> i32 {
    g_in.clear();
    if !read_file(path, g_in) {
        write_stderr("kometa-fm verify-flac: failed to read file\n");
        return 1;
    }

    g_flac.reset();
    let off, herr = g_flac.parse_stream_header(g_in[..]);
    if !herr.ok() {
        write_stderr("kometa-fm verify-flac: invalid FLAC stream header\n");
        return 1;
    }

    g_flac.enable_md5();
    let in_len = g_in.len;
    var pos:    i64 = off;
    var frames: i64 = 0;
    while pos < in_len {
        let res = g_flac.decode_frame_f32(g_in[pos..], g_pcm[..]);
        if !res.err.ok() || res.bytes_consumed <= 0 {
            if res.err != kometa_codec::CodecError.None {
                write_stderr("kometa-fm verify-flac: frame decode error\n");
                return 1;
            }
            break;
        }
        pos += res.bytes_consumed;
        frames += res.frames_written;
    }

    let computed = g_flac.md5_digest();
    let ok = g_flac.verify_md5();
    var hex_got: u8[..64] = [];
    var hex_exp: u8[..64] = [];
    push_hex_digest(computed, hex_got);
    push_hex_digest(g_flac.stream_info.md5, hex_exp);

    print(
        "file: ", path,
        "\nsample_rate_hz: ", g_flac.stream_info.sample_rate,
        "\nchannels: ", g_flac.stream_info.channels,
        "\nbits_per_sample: ", g_flac.stream_info.bits_per_sample,
        "\nframes: ", frames,
        "\nmd5_computed: ", hex_got[..],
        "\nmd5_header: ", hex_exp[..],
        "\nstatus: ", if ok { "PASS" } else { "FAIL" }, "\n",
    );
    return if ok { 0 } else { 1 };
}

fn main() {
    let argc = arg_count();
    if argc <= 1 {
        print_usage(false);
        exit(0);
    }

    var cmd_buf:  u8[>..] = [];
    var path_buf: u8[>..] = [];
    arg(1, cmd_buf);
    let cmd = cmd_buf[..];

    if cmd == "version" || cmd == "--version" || cmd == "-v" {
        print("kometa-fm ", kometa::version(), "\n");
        exit(0);
    }
    if cmd == "help" || cmd == "--help" || cmd == "-h" {
        print_usage(false);
        exit(0);
    }
    if cmd == "probe" {
        if argc < 3 {
            write_stderr("kometa-fm probe: missing <file>\n");
            print_usage(true);
            exit(2);
        }
        arg(2, path_buf);
        exit(cmd_probe(path_buf[..]));
    }
    if cmd == "verify-flac" {
        if argc < 3 {
            write_stderr("kometa-fm verify-flac: missing <file>\n");
            print_usage(true);
            exit(2);
        }
        arg(2, path_buf);
        exit(cmd_verify_flac(path_buf[..]));
    }

    write_stderr("kometa-fm: unknown command\n");
    print_usage(true);
    exit(2);
}

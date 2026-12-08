// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Hostile fuzz target for pure-Goose `kometa` / `kometa_codec` demuxers,
// bitstream decoders, streaming pipeline, HLS/M3U8, ICY/CP1251, and MIME probers.
// Invoked by `tools/fuzz_kometa.py` with `<batch_file.bin>`.
import std;
import os;
import binary;
import kometa from "..";

const KIND_MP4:          u8 = 0;
const KIND_WEBM:         u8 = 1;
const KIND_AAC:          u8 = 2;
const KIND_CODEC_STREAM: u8 = 3;
const KIND_PIPELINE:     u8 = 4;
const KIND_ICY_M3U8:     u8 = 5;
const KIND_MIME:         u8 = 6;

const MAX_DEMUX_STEPS:  i64 = 16;
const MAX_DECODE_STEPS: i64 = 16;
const MAX_SEEK_STEPS:   i64 = 4;
const MAX_ICY_STEPS:    i64 = 32;
const MAX_M3U8_ITEMS:   i64 = 64;
const MAX_BATCH_COUNT:  u32 = 4096;

// Module globals keep stack frames minimal under both `-O0 --debug` and `-O2`.
var g_pipe = kometa::AudioStreamPipeline { .. };
var g_dec = kometa_codec::AudioDecoder { .. };
var g_aac = kometa_codec::AacDecoder { .. };
var g_wav = kometa_codec::WavDecoder { .. };
var g_ogg = kometa_codec::OggPacketReader { .. };
var g_icy = kometa::IcyDemuxer { .. };
var g_hls = kometa::HlsPlaylistCursor { .. };
var g_m3u8 = kometa::M3u8Cursor { .. };
var g_mp4_info = kometa::Mp4ContainerInfo { .. };
var g_mp4_cur = kometa::Mp4SampleCursor { .. };
var g_mp4_frag_cur = kometa::Mp4SampleCursor { .. };
var g_webm_info = kometa::WebmContainerInfo { .. };
var g_webm_cur = kometa::WebmClusterCursor { .. };
var g_pcm:      f32[kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; kometa_codec::AUDIO_DECODE_CHUNK_MIN_F32];
var g_text_out: u8[..4096]                                    = [];
var g_batch:    u8[>..]                                       = [];

fn fuzz_read_u32(buf: const u8[:], pos: i64&) -> u32, bool {
    guard pos >= 0 && buf.len >= 4 && pos <= buf.len - 4 else {
        return 0, false;
    }
    let v = kometa_codec::codec_read_le_u32(buf, pos);
    pos += 4;
    return v, true;
}

fn init_dec_from_mp4_track(track: const kometa::Mp4AudioTrack&, src: const u8[:], downmix: bool) -> bool {
    g_dec.reset();
    g_dec.set_downmix_stereo(downmix);
    guard track.found else { return false; }

    var err = kometa_codec::CodecError.UnsupportedFormat;
    match track.codec {
        Aac => {
            err = g_dec.init_raw_aac(track.asc_bytes());
        },
        Opus => {
            err = g_dec.init_raw_opus(track.opus_head_bytes());
        },
        Flac => {
            err = g_dec.init_raw_flac(track.flac_streaminfo(src));
        },
        Mp3 => {
            err = g_dec.init_raw_mp3(track.sample_rate, track.channels);
        },
        Alac => {
            err = g_dec.init_raw_alac(track.alac_magic_cookie());
        },
        Ac3 => {
            err = g_dec.init_raw_ac3(false, track.sample_rate, track.channels);
        },
        Eac3 => {
            err = g_dec.init_raw_ac3(true, track.sample_rate, track.channels);
        },
        Pcm, Unknown => {
            return false;
        },
    }
    return err.ok();
}

fn step_mp4_samples(src: const u8[:], decode_raw: bool, limit: i64) {
    for i in limit {
        let sample, st = g_mp4_cur.next(src);
        if !st.ok() {
            break;
        }
        let raw = sample.slice(src);
        if decode_raw && i < 8 {
            let _ = g_dec.decode_raw_packet(raw, g_pcm[..]);
        }
    }
}

fn fuzz_mp4_pipeline(payload: const u8[:]) {
    let _ = kometa::mp4_probe(payload);
    let _ = kometa::mp4_probe_moov_location(payload);

    let info, st = kometa::mp4_parse(payload);
    g_mp4_info = info;
    if st.ok() {
        let cur, ok_open = kometa::mp4_open_samples(payload, g_mp4_info);
        if ok_open {
            g_mp4_cur = cur;
            let downmix = (payload.len & 1) != 0;
            let dec_ok = init_dec_from_mp4_track(g_mp4_info.audio, payload, downmix);
            step_mp4_samples(payload, dec_ok, MAX_DEMUX_STEPS);

            if kometa::mp4_seek_time_us(g_mp4_cur, payload, g_mp4_info, 25_000) {
                step_mp4_samples(payload, dec_ok, MAX_SEEK_STEPS);
            }
            if kometa::mp4_seek_time_us(g_mp4_cur, payload, g_mp4_info, 0) {
                step_mp4_samples(payload, dec_ok, MAX_SEEK_STEPS);
            }
        }
    }

    let fcur, ok_frag = kometa::mp4_open_fragment_cursor(payload, g_mp4_info.audio);
    if ok_frag {
        g_mp4_frag_cur = fcur;
        for _ in MAX_DEMUX_STEPS {
            let sample, fst = kometa::mp4_step_fragment(g_mp4_frag_cur, payload);
            if !fst.ok() {
                break;
            }
            let _ = sample.slice(payload);
        }
    }
}

fn init_dec_from_webm_track(track: const kometa::WebmAudioTrack&, src: const u8[:], downmix: bool) -> bool {
    g_dec.reset();
    g_dec.set_downmix_stereo(downmix);
    guard track.found else { return false; }

    var err = kometa_codec::CodecError.UnsupportedFormat;
    match track.codec {
        Opus => {
            err = g_dec.init_raw_opus(track.codec_private_bytes(src));
        },
        Vorbis => {
            let cp = track.codec_private_bytes(src);
            let p0, ok0 = kometa::vorbis_header_packet(cp, 0);
            let p1, ok1 = kometa::vorbis_header_packet(cp, 1);
            let p2, ok2 = kometa::vorbis_header_packet(cp, 2);
            guard ok0 && ok1 && ok2 else { return false; }
            err = g_dec.init_raw_vorbis(p0, p1, p2);
        },
        Flac => {
            err = g_dec.init_raw_flac(track.flac_streaminfo_bytes(src));
        },
        Unknown => {
            return false;
        },
    }
    return err.ok();
}

fn step_webm_samples(src: const u8[:], decode_raw: bool, limit: i64) {
    for i in limit {
        let sample, st = kometa::webm_step_clusters(g_webm_cur, src);
        if !st.ok() {
            break;
        }
        let raw = sample.slice(src);
        if decode_raw && i < 8 {
            let _ = g_dec.decode_raw_packet(raw, g_pcm[..]);
        }
    }
}

fn fuzz_webm_pipeline(payload: const u8[:]) {
    let _ = kometa::webm_probe(payload);
    let info, st = kometa::webm_parse(payload);
    g_webm_info = info;
    guard st.ok() else { return; }

    let cur, ok_open = kometa::webm_open_clusters(payload, g_webm_info);
    guard ok_open else { return; }
    g_webm_cur = cur;

    let downmix = (payload.len & 1) != 0;
    let dec_ok = init_dec_from_webm_track(g_webm_info.audio, payload, downmix);
    step_webm_samples(payload, dec_ok, MAX_DEMUX_STEPS);

    if kometa::webm_seek_time_ns(g_webm_cur, payload, g_webm_info, 25_000_000) {
        step_webm_samples(payload, dec_ok, MAX_SEEK_STEPS);
    }
    if kometa::webm_seek_time_ns(g_webm_cur, payload, g_webm_info, 0) {
        step_webm_samples(payload, dec_ok, MAX_SEEK_STEPS);
    }
}

fn fuzz_aac_adts(payload: const u8[:], downmix: bool) {
    let _, _ = kometa_codec::aac_parse_adts_header(payload);
    let sync_off, _, found_sync = kometa_codec::aac_find_adts_sync(payload, 0);

    g_aac.reset();
    g_aac.set_downmix_stereo(downmix);
    var pos: i64 = if found_sync { sync_off } else { 0 };
    for _ in MAX_DECODE_STEPS {
        guard pos >= 0 && pos < payload.len else { break; }
        let res = g_aac.decode_adts_frame(payload[pos..], g_pcm[..]);
        if !res.err.ok() || res.bytes_consumed <= 0 {
            break;
        }
        pos += res.bytes_consumed;
    }
}

fn fuzz_aac_raw_asc(payload: const u8[:], downmix: bool) {
    let _, _ = kometa_codec::aac_parse_audio_specific_config(payload);

    g_aac.reset();
    g_aac.set_downmix_stereo(downmix);
    if g_aac.init_raw_asc(payload).ok() && payload.len > 2 {
        let _ = g_aac.decode_raw_block(payload[2..], g_pcm[..]);
    }

    guard payload.len >= 3 else { return; }
    let raw_len: i64 = (payload[0] as i64) & 0x1F;
    let asc_len: i64 = clamp(raw_len, 2, payload.len - 1);
    let asc_end = 1 + asc_len;
    guard asc_end >= 3 && asc_end <= payload.len else { return; }
    let asc = payload[1..asc_end];
    let rdb = payload[asc_end..];

    g_aac.reset();
    g_aac.set_downmix_stereo(downmix);
    if g_aac.init_raw_asc(asc).ok() {
        let _ = g_aac.decode_raw_block(rdb, g_pcm[..]);
        let _ = g_aac.decode_raw_block(rdb, g_pcm[..]);
    }

    g_dec.reset();
    g_dec.set_downmix_stereo(downmix);
    if g_dec.init_raw_aac(asc).ok() {
        let _ = g_dec.decode_raw_packet(rdb, g_pcm[..]);
    }
}

fn fuzz_aac_pipeline(payload: const u8[:]) {
    let downmix = (payload.len & 1) != 0;
    fuzz_aac_adts(payload, downmix);
    fuzz_aac_raw_asc(payload, !downmix);
}

fn fuzz_raw_codec_entrypoints(payload: const u8[:]) {
    let wav_dec, wav_err = kometa_codec::wav_init(payload);
    if wav_err.ok() {
        g_wav = wav_dec;
        let doff = g_wav.header.data_offset;
        if doff >= 0 && doff <= payload.len {
            let _ = g_wav.decode_chunk(payload[doff..], g_pcm[..]);
        }
    }

    let _, _ = kometa_codec::flac_parse_streaminfo_bytes(payload);
    let _, _ = kometa_codec::mp3_parse_header(payload);

    g_ogg.reset();
    let _, _ = kometa_codec::ogg_seek_granule(g_ogg, payload, 48000);
    for _ in 8 {
        let _, oerr = g_ogg.next_packet(payload);
        if !oerr.ok() {
            break;
        }
    }
}

fn fuzz_raw_decoder_modes(payload: const u8[:]) {
    let downmix = (payload.len & 1) != 0;

    g_dec.reset();
    g_dec.set_downmix_stereo(downmix);
    if g_dec.init_raw_opus(payload).ok() {
        let _ = g_dec.decode_raw_packet(payload, g_pcm[..]);
    }

    g_dec.reset();
    g_dec.set_downmix_stereo(downmix);
    if g_dec.init_raw_flac(payload).ok() {
        let _ = g_dec.decode_raw_packet(payload, g_pcm[..]);
    }

    g_dec.reset();
    g_dec.set_downmix_stereo(downmix);
    if g_dec.init_raw_mp3(44100, 2).ok() {
        let _ = g_dec.decode_raw_packet(payload, g_pcm[..]);
    }

    if payload.len >= 6 {
        let p0, ok0 = kometa::vorbis_header_packet(payload, 0);
        let p1, ok1 = kometa::vorbis_header_packet(payload, 1);
        let p2, ok2 = kometa::vorbis_header_packet(payload, 2);
        if ok0 && ok1 && ok2 {
            g_dec.reset();
            if g_dec.init_raw_vorbis(p0, p1, p2).ok() {
                let _ = g_dec.decode_raw_packet(payload, g_pcm[..]);
            }
        }
        let third = payload.len / 3;
        let two_thirds = third * 2;
        if third > 0 && two_thirds > third && two_thirds < payload.len {
            g_dec.reset();
            if g_dec.init_raw_vorbis(payload[0..third], payload[third..two_thirds], payload[two_thirds..]).ok() {
                let _ = g_dec.decode_raw_packet(payload, g_pcm[..]);
            }
        }
    }
}

fn step_audio_decoder_chunks(src: const u8[:], limit: i64) {
    for _ in limit {
        let res = g_dec.decode_chunk(src, g_pcm[..]);
        if !res.err.ok() || (res.frames_written == 0 && res.bytes_consumed == 0) {
            break;
        }
    }
}

fn fuzz_codec_stream_pipeline(payload: const u8[:]) {
    fuzz_raw_codec_entrypoints(payload);

    let downmix = (payload.len & 1) != 0;
    g_dec.reset();
    g_dec.set_downmix_stereo(downmix);
    if g_dec.init(payload).ok() {
        step_audio_decoder_chunks(payload, MAX_DECODE_STEPS);

        if g_dec.seek_to_frame(payload, 1024).ok() {
            step_audio_decoder_chunks(payload, MAX_SEEK_STEPS);
        }
        if g_dec.seek_to_ms(payload, 25).ok() {
            step_audio_decoder_chunks(payload, MAX_SEEK_STEPS);
        }

        let pos = g_dec.src_pos;
        if pos > 0 && pos <= payload.len && g_dec.rebase_input(pos) {
            let _ = g_dec.decode_chunk(payload[pos..], g_pcm[..]);
        }
    }

    fuzz_raw_decoder_modes(payload);
}

fn step_pipeline_loop(limit: i64) {
    for _ in limit {
        let _, _ = g_pipe.take_meta_update();
        let res = g_pipe.decode_step(g_dec, g_pcm[..]);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() || (res.frames_written == 0 && res.bytes_consumed == 0) {
            break;
        }
    }
}

fn fuzz_stream_pipeline_run(payload: const u8[:], metaint: i64, downmix: bool) {
    let cfg = kometa::StreamPipelineConfig {
        input_mode:     kometa::StreamInputMode.Auto,
        icy_metaint:    metaint,
        downmix_stereo: downmix,
    };
    kometa::pipeline_init(g_pipe, cfg);
    g_dec.reset();

    let n = payload.len;
    let c1 = min(17, n);
    let c2 = c1 + (n - c1) / 2;
    guard c1 >= 0 && c1 <= c2 && c2 <= n else { return; }

    if c1 > 0 {
        let _ = g_pipe.feed_bytes(payload[0..c1]);
        step_pipeline_loop(4);
    }
    if c2 > c1 {
        let _ = g_pipe.feed_bytes(payload[c1..c2]);
        step_pipeline_loop(6);
    }
    if n > c2 {
        let _ = g_pipe.feed_bytes(payload[c2..n]);
    }
    g_pipe.mark_eos();
    step_pipeline_loop(MAX_DECODE_STEPS);

    if g_pipe.seek_to_ms(g_dec, 25).ok() {
        step_pipeline_loop(MAX_SEEK_STEPS);
    }
    let _, _ = g_pipe.take_meta_update();
}

fn fuzz_stream_pipeline(payload: const u8[:]) {
    let downmix = (payload.len & 1) != 0;
    fuzz_stream_pipeline_run(payload, 0, downmix);

    if payload.len > 0 {
        let metaint: i64 = ((payload[0] as i64) & 0x3F) + 8;
        fuzz_stream_pipeline_run(payload, metaint, !downmix);
    }

    g_hls.reset();
    if g_hls.begin_playlist(payload) {
        for _ in MAX_M3U8_ITEMS {
            let _, hst = g_hls.next_segment(payload);
            if hst != kometa::HlsStepStatus.Segment {
                break;
            }
        }
    }
    let _, _ = kometa::hls_pick_variant(payload, 128000);
}

fn fuzz_icy_run(payload: const u8[:], metaint: i64) {
    let d, ok = kometa::icy_init(metaint);
    guard ok else { return; }
    g_icy = d;

    var pos: i64 = 0;
    for _ in MAX_ICY_STEPS {
        guard pos >= 0 && pos < payload.len else { break; }
        let n, ev = g_icy.step(payload[pos..]);
        match ev {
            Audio a => {
                let lo = clamp(pos + a.start, 0, payload.len);
                let hi = clamp(pos + a.end, lo, payload.len);
                if lo >= 0 && lo <= hi && hi <= payload.len {
                    let _ = payload[lo..hi];
                }
            },
            Metadata => {
                let raw = g_icy.meta_bytes();
                let spans = kometa::icy_parse_metadata(raw);
                g_text_out.clear();
                let _ = kometa::cp1251_normalize_icy_text(spans.title(raw), g_text_out);
                let _ = kometa::cp1251_normalize_icy_text(spans.url(raw), g_text_out);
            },
            EmptyMetadata => {},
            NeedMore => {
                break;
            },
            Error => {
                break;
            },
        }
        if n <= 0 {
            break;
        }
        pos += n;
    }
}

fn fuzz_m3u8_and_sync(payload: const u8[:]) {
    let cur, ok_m3u8 = kometa::m3u8_open(payload);
    if ok_m3u8 {
        g_m3u8 = cur;
        for _ in MAX_M3U8_ITEMS {
            let item = g_m3u8.next(payload);
            match item {
                Segment s => {
                    let _ = s.seg.uri.slice(payload);
                },
                Variant v => {
                    let _ = v.var_info.uri.slice(payload);
                },
                InitMap m => {
                    let _ = m.map.uri.slice(payload);
                },
                End => {
                    break;
                },
                Error => {
                    break;
                },
            }
        }
    }

    let _, _ = kometa::id3v2_parse_header(payload);
    var sync_pos: i64 = 0;
    for _ in MAX_DECODE_STEPS {
        guard sync_pos >= 0 && sync_pos < payload.len else { break; }
        let finfo, fst = kometa::frame_sync_next(payload, sync_pos, kometa::FrameSyncMode.Streaming);
        if fst != kometa::FrameSyncStatus.Found || finfo.length <= 0 {
            break;
        }
        let next_pos = finfo.offset + finfo.length;
        if next_pos <= sync_pos || next_pos > payload.len {
            break;
        }
        sync_pos = next_pos;
    }
}

fn fuzz_icy_m3u8_cp1251(payload: const u8[:]) {
    fuzz_icy_run(payload, 0);
    if payload.len > 0 {
        let metaint: i64 = ((payload[0] as i64) & 0x3F) + 1;
        fuzz_icy_run(payload, metaint);
    }

    let spans = kometa::icy_parse_metadata(payload);
    let _ = spans.title(payload);
    let _ = spans.url(payload);

    g_text_out.clear();
    let _ = kometa::cp1251_normalize_icy_text(payload, g_text_out);

    fuzz_m3u8_and_sync(payload);
}

fn fuzz_mime_probers(payload: const u8[:]) {
    let _ = kometa_codec::codec_probe_container_mime(payload);
    let _ = kometa_codec::codec_probe_codec_str(payload);
    let _, _ = kometa_codec::codec_from_mime(payload);
    let _ = kometa_codec::codec_detect_format(payload);
}

fn dispatch_record(kind: u8, payload: const u8[:]) {
    if kind == KIND_MP4 {
        fuzz_mp4_pipeline(payload);
    } else if kind == KIND_WEBM {
        fuzz_webm_pipeline(payload);
    } else if kind == KIND_AAC {
        fuzz_aac_pipeline(payload);
    } else if kind == KIND_CODEC_STREAM {
        fuzz_codec_stream_pipeline(payload);
    } else if kind == KIND_PIPELINE {
        fuzz_stream_pipeline(payload);
    } else if kind == KIND_ICY_M3U8 {
        fuzz_icy_m3u8_cp1251(payload);
    } else if kind == KIND_MIME {
        fuzz_mime_probers(payload);
    }
}

fn run_batch(batch: const u8[:]) {
    var pos: i64 = 0;
    let count, ok_c = fuzz_read_u32(batch, pos);
    guard ok_c && count <= MAX_BATCH_COUNT else {
        exit(3);
    }

    for _ in count {
        guard pos >= 0 && pos < batch.len else {
            exit(3);
        }
        let kind = batch[pos];
        pos += 1;
        let plen_u32, ok_l = fuzz_read_u32(batch, pos);
        let plen: i64 = plen_u32;
        guard ok_l && plen >= 0 && pos >= 0 && plen <= batch.len - pos else {
            exit(3);
        }
        let end_pos = pos + plen;
        guard pos >= 0 && end_pos >= pos && end_pos <= batch.len else {
            exit(3);
        }
        let payload = batch[pos..end_pos];
        pos = end_pos;
        dispatch_record(kind, payload);
    }
}

fn main() {
    guard arg_count() >= 2 else {
        write_stderr("usage: fuzz_kometa_target <batch.bin>\n");
        exit(2);
    }

    var batch_path: u8[>..] = [];
    arg(1, batch_path);

    g_batch.clear();
    guard read_file(batch_path[..], g_batch) else {
        write_stderr("failed to read batch\n");
        exit(2);
    }

    run_batch(g_batch[..]);
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Sans-IO incremental streaming pipeline bridging HTTP/ICY byte streams, CP1251 metadata
// normalization, container/raw auto-detection (MP3, ADTS AAC, Ogg, FLAC, AIFF, DSD, AC-3,
// WavPack, APE, MPC, WAV, MP4/fMP4, WebM, ASF/WMA), O(1) sliding-window compaction,
// `AudioDecoder`, and HLS M3U8 playlist tracking.
namespace kometa;

import std;
import media.asf;
import media.cp1251;
import media.icy;
import media.id3v2;
import media.m3u8;
import media.mp4;
import media.webm;
import codec.adpcm;
import codec.aiff;
import codec.types;
import codec.decoder;

const STREAM_PIPELINE_BUF_CAP:     i64 = 524288; // 512 KiB sliding window (`0 data stacks`)
const STREAM_PIPELINE_COMPACT_MIN: i64 = 16384;  // Batch prefix shift threshold to minimize memmove
const STREAM_WEBM_RECON_CAP:       i64 = 16384;  // Stack scratch capacity for WebM ContentCompAlgo=3 header reconstruction
const STREAM_META_TEXT_CAP:        i64 = 512;
const STREAM_HLS_URI_CAP:          i64 = 512;

// Caller input hint for `AudioStreamPipeline`.
enum StreamInputMode {
    Auto,
    Mp4,
    Webm,
    Asf,
    Elementary,
}

// Probed container layer active inside `AudioStreamPipeline`.
enum StreamContainerKind {
    Unprobed,
    Elementary,
    Mp4,
    Webm,
    Asf,
}

// Configuration passed to `pipeline_init` / `AudioStreamPipeline.reset`.
struct StreamPipelineConfig {
    input_mode:     StreamInputMode = StreamInputMode.Auto,
    icy_metaint:    i64             = 0,
    downmix_stereo: bool            = false,
}

// Normalized UTF-8 ICY metadata event drained via `AudioStreamPipeline.take_meta_update()`.
struct StreamMetaUpdate {
    has_title: bool      = false,
    has_url:   bool      = false,
    title:     u8[..512] = [],
    url:       u8[..512] = [],
}

// Outcome status emitted by `HlsPlaylistCursor.next_segment`.
enum HlsStepStatus {
    Segment,
    End,
    Error,
}

// Next unconsumed HLS media segment returned by `HlsPlaylistCursor.next_segment`, paired
// with its active `#EXT-X-MAP` initialization URI/byte-range and change flag.
struct HlsNextSegment {
    seg:          M3u8Segment = M3u8Segment { .. },
    init_uri:     u8[..512]   = [],
    init_br_len:  i64         = -1,
    init_br_off:  i64         = -1,
    has_init_map: bool        = false,
    init_changed: bool        = false,
}

// Stateful <1 KiB cursor over arbitrary-length VOD or sliding live HLS `.m3u8` playlists.
// Automatically tracks active `#EXT-X-MAP` state and skips `sequence <= last_dispatched_seq` on reload.
struct HlsPlaylistCursor {
    m3u8:                M3u8Cursor = M3u8Cursor { .. },
    init_uri:            u8[..512]  = [],
    init_br_len:         i64        = -1,
    init_br_off:         i64        = -1,
    has_init_map:        bool       = false,
    init_dirty:          bool       = false,
    has_last_dispatched: bool       = false,
    last_dispatched_seq: u64        = 0,
    end_list:            bool       = false,
    target_duration_sec: u32        = 0,
    media_sequence:      u64        = 0,
}

// Sans-IO bounded-memory audio streaming pipeline (`0 data stacks`).
// Declare locally (`var pipe = kometa::AudioStreamPipeline { .. };`) or globally and drive with `dec: AudioDecoder&`.
root struct AudioStreamPipeline {
    cfg:                StreamPipelineConfig = StreamPipelineConfig { .. },
    container:          StreamContainerKind  = StreamContainerKind.Unprobed,
    eos:                bool                 = false,
    decoder_ready:      bool                 = false,
    raw_buf:            u8[>..]              = [],
    icy:                IcyDemuxer           = IcyDemuxer { .. },
    icy_active:         bool                 = false,
    meta_pending:       StreamMetaUpdate     = StreamMetaUpdate { .. },
    has_meta_pending:   bool                 = false,
    mp4_info:           Mp4ContainerInfo     = Mp4ContainerInfo { .. },
    mp4_cur:            Mp4SampleCursor      = Mp4SampleCursor { .. },
    mp4_frag_base_ok:   bool                 = false,
    mp4_cur_sample:     Mp4Sample            = Mp4Sample { .. },
    mp4_has_sample:     bool                 = false,
    mp4_pkt_off:        i64                  = 0,
    webm_info:          WebmContainerInfo    = WebmContainerInfo { .. },
    webm_cur:           WebmClusterCursor    = WebmClusterCursor { .. },
    webm_cur_sample:    WebmSample           = WebmSample { .. },
    webm_has_sample:    bool                 = false,
    webm_pkt_off:       i64                  = 0,
    webm_pending_seek:  bool                 = false,
    webm_target_ns:     u64                  = 0,
    webm_wma_flush:     bool                 = false,
    asf_info:           AsfContainerInfo     = AsfContainerInfo { .. },
    asf_cur:            AsfPacketCursor      = AsfPacketCursor { .. },
    asf_pkt:            AsfPayload           = AsfPayload { .. },
    asf_has_pkt:        bool                 = false,
    asf_pkt_off:        i64                  = 0,
    asf_need_eof_flush: bool                 = false,
    discarded_bytes:    u64                  = 0,
    fed_bytes:          u64                  = 0,
}

fn pipeline_reset_asf_cursor(cur: AsfPacketCursor&) {
    let empty_ckpt = AsfCursorCheckpoint {};
    asf_restore_cursor(cur, empty_ckpt);
    cur.target_stream = 0;
    cur.data_packets_offset = 0;
    cur.data_end = -1;
    cur.min_packet_size = 0;
    cur.max_packet_size = 0;
    cur.total_packets = 0;
    cur.preroll_ms = 0;
    cur.spread_span = 1;
    cur.spread_vpkt = 0;
    cur.spread_vchunk = 0;
    cur.reasm_buf.clear();
}

// Resets `p` cleanly for a fresh stream with configuration `cfg`.
fn reset(p: AudioStreamPipeline&, cfg: StreamPipelineConfig = StreamPipelineConfig { .. }) {
    p.cfg = cfg;
    p.container = StreamContainerKind.Unprobed;
    p.eos = false;
    p.decoder_ready = false;
    p.raw_buf.clear();
    if cfg.icy_metaint > 0 {
        p.icy = icy_init(cfg.icy_metaint);
        p.icy_active = true;
    } else {
        p.icy = IcyDemuxer { .. };
        p.icy_active = false;
    }
    p.meta_pending = StreamMetaUpdate { .. };
    p.has_meta_pending = false;
    p.mp4_info = Mp4ContainerInfo { .. };
    p.mp4_cur = Mp4SampleCursor { .. };
    p.mp4_frag_base_ok = false;
    p.mp4_cur_sample = Mp4Sample { .. };
    p.mp4_has_sample = false;
    p.mp4_pkt_off = 0;
    p.webm_info = WebmContainerInfo { .. };
    p.webm_cur = WebmClusterCursor { .. };
    p.webm_cur_sample = WebmSample { .. };
    p.webm_has_sample = false;
    p.webm_pkt_off = 0;
    p.webm_pending_seek = false;
    p.webm_target_ns = 0;
    p.webm_wma_flush = false;
    p.asf_info = AsfContainerInfo { .. };
    pipeline_reset_asf_cursor(p.asf_cur);
    p.asf_pkt = AsfPayload { .. };
    p.asf_has_pkt = false;
    p.asf_pkt_off = 0;
    p.asf_need_eof_flush = false;
    p.discarded_bytes = 0;
    p.fed_bytes = 0;
}

// Initializes `p` cleanly for a fresh stream (alias for `p.reset(cfg)`).
//
// Example:
//   var pipe = kometa::AudioStreamPipeline { .. };
//   kometa::pipeline_init(pipe, kometa::StreamPipelineConfig { icy_metaint: 8192, .. });
fn pipeline_init(p: AudioStreamPipeline&, cfg: StreamPipelineConfig = StreamPipelineConfig { .. }) {
    p.reset(cfg);
}

// Dynamically enables or disables HTTP ICY demuxing (`metaint > 0` enables).
fn set_icy_metaint(p: AudioStreamPipeline&, metaint: i64) -> bool {
    guard metaint >= 0 else { return false; }
    p.cfg.icy_metaint = metaint;
    if metaint > 0 {
        let ok = p.icy.reset(metaint);
        p.icy_active = ok;
        return ok;
    }
    p.icy = IcyDemuxer { .. };
    p.icy_active = false;
    return true;
}

// Marks end-of-stream so `decode_step` flushes trailing data and converts EOF into clean `frames_written = 0`.
inline fn mark_eos(p: AudioStreamPipeline&) {
    p.eos = true;
}

// Returns true once caller marked EOS (`mark_eos`).
inline fn is_eos(p: const AudioStreamPipeline&) -> bool {
    return p.eos;
}

// Returns free audio/container capacity remaining in the bounded sliding buffer.
inline fn available_input(p: const AudioStreamPipeline&) -> i64 {
    return STREAM_PIPELINE_BUF_CAP - p.raw_buf.len;
}

// Returns bytes currently retained inside the sliding buffer.
inline fn buffered_bytes(p: const AudioStreamPipeline&) -> i64 {
    return p.raw_buf.len;
}

// Copies normalized ICY `val` into `dst[..512]` (falling back to clamped copy if longer than 512 bytes).
fn pipeline_normalize_meta_field(raw: const u8[:], dst: u8[..512]&) {
    dst.clear();
    if raw.len == 0 {
        return;
    }
    if cp1251_normalize_icy_text(raw, dst) {
        return;
    }
    let lim = if raw.len < dst.cap { raw.len } else { dst.cap };
    dst.append(raw[..lim]);
}

// Feeds incoming HTTP byte chunks into `p`, optionally demuxing ICY metadata intervals.
// Returns the number of bytes accepted from `chunk` (caller retains unconsumed suffix on backpressure).
//
// Example:
//   let used = pipe.feed_bytes(http_chunk);
fn feed_bytes(p: AudioStreamPipeline&, chunk: const u8[:]) -> i64 {
    guard chunk.len > 0 else { return 0; }
    if !p.icy_active {
        let space = STREAM_PIPELINE_BUF_CAP - p.raw_buf.len;
        let take = if chunk.len < space { chunk.len } else { space };
        if take > 0 {
            p.raw_buf.append(chunk[..take]);
            p.fed_bytes += take as! u64;
        }
        return take;
    }

    let chunk_len = chunk.len;
    var pos: i64 = 0;
    while pos < chunk_len {
        if p.icy.state == IcyState.Error {
            break;
        }
        let space = STREAM_PIPELINE_BUF_CAP - p.raw_buf.len;
        var feed_end = chunk_len;
        if p.icy.state == IcyState.Audio {
            if space == 0 {
                break;
            }
            if feed_end - pos > space {
                feed_end = pos + space;
            }
        }
        let n, ev = p.icy.step(chunk[pos..feed_end]);
        match ev {
            Audio a => {
                let audio_slice = chunk[pos + a.start..pos + a.end];
                if audio_slice.len > 0 {
                    p.raw_buf.append(audio_slice);
                    p.fed_bytes += audio_slice.len as! u64;
                }
            },
            Metadata => {
                let raw_meta = p.icy.meta_bytes();
                let spans = icy_parse_metadata(raw_meta);
                if spans.has_title {
                    pipeline_normalize_meta_field(spans.title(raw_meta), p.meta_pending.title);
                    p.meta_pending.has_title = true;
                    p.has_meta_pending = true;
                }
                if spans.has_url {
                    pipeline_normalize_meta_field(spans.url(raw_meta), p.meta_pending.url);
                    p.meta_pending.has_url = true;
                    p.has_meta_pending = true;
                }
            },
            EmptyMetadata => {},
            NeedMore => {},
            Error => {
                break;
            },
        }
        if n == 0 {
            break;
        }
        pos += n;
    }
    return pos;
}

// Drains pending normalized UTF-8 metadata update (`StreamTitle` / `StreamUrl`), if any.
//
// Example:
//   let meta, ok = pipe.take_meta_update();
//   if ok && meta.has_title { ... }
fn take_meta_update(p: AudioStreamPipeline&) -> StreamMetaUpdate, bool {
    if !p.has_meta_pending {
        return StreamMetaUpdate { .. }, false;
    }
    let out = p.meta_pending;
    p.meta_pending = StreamMetaUpdate { .. };
    p.has_meta_pending = false;
    return out, true;
}

fn pipeline_shift_prefix(p: AudioStreamPipeline&, drop: i64) {
    guard drop > 0 else { return; }
    let actual = if drop < p.raw_buf.len { drop } else { p.raw_buf.len };
    let keep = p.raw_buf.len - actual;
    for i in keep {
        p.raw_buf[i] = p.raw_buf[actual + i];
    }
    p.raw_buf.resize(keep, 0);
    p.discarded_bytes += actual as! u64;
}

inline fn pipeline_has_webm_magic(src: const u8[:]) -> bool {
    guard src.len >= 4 else { return false; }
    return src[0] == 0x1A && src[1] == 0x45 && src[2] == 0xDF && src[3] == 0xA3;
}

inline fn pipeline_is_asf_guid_prefix(src: const u8[:]) -> bool {
    guard src.len > 0 && src.len < ASF_HEADER_MIN_SIZE else { return false; }
    let n = if src.len < 16 { src.len } else { 16 };
    for i in n {
        if src[i] != ASF_GUID_HEADER[i] {
            return false;
        }
    }
    return true;
}

fn pipeline_mp4_pcm_encoding(pcm: const Mp4PcmConfig&) -> kometa_codec::PcmSampleEncoding {
    let bps = pcm.bits_per_sample;
    match pcm.encoding {
        Lpcm, Ipcm => {
            if pcm.is_float {
                if bps == 32 {
                    return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.Float32Be } else { kometa_codec::PcmSampleEncoding.Float32Le };
                }
                if bps == 64 {
                    return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.Float64Be } else { kometa_codec::PcmSampleEncoding.Float64Le };
                }
                return kometa_codec::PcmSampleEncoding.Unknown;
            }
            if bps == 8 {
                return if pcm.is_signed { kometa_codec::PcmSampleEncoding.PcmI8 } else { kometa_codec::PcmSampleEncoding.PcmU8 };
            }
            if bps == 16 {
                return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.PcmI16Be } else { kometa_codec::PcmSampleEncoding.PcmI16Le };
            }
            if bps == 24 {
                return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.PcmI24Be } else { kometa_codec::PcmSampleEncoding.PcmI24Le };
            }
            if bps == 32 {
                return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.PcmI32Be } else { kometa_codec::PcmSampleEncoding.PcmI32Le };
            }
            return kometa_codec::PcmSampleEncoding.Unknown;
        },
        Sowt => {
            if bps == 24 { return kometa_codec::PcmSampleEncoding.PcmI24Le; }
            if bps == 32 { return kometa_codec::PcmSampleEncoding.PcmI32Le; }
            return kometa_codec::PcmSampleEncoding.PcmI16Le;
        },
        Twos => {
            if bps == 8 { return kometa_codec::PcmSampleEncoding.PcmI8; }
            if bps == 24 { return kometa_codec::PcmSampleEncoding.PcmI24Be; }
            if bps == 32 { return kometa_codec::PcmSampleEncoding.PcmI32Be; }
            return kometa_codec::PcmSampleEncoding.PcmI16Be;
        },
        Fl32 => {
            return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.Float32Be } else { kometa_codec::PcmSampleEncoding.Float32Le };
        },
        Fl64 => {
            return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.Float64Be } else { kometa_codec::PcmSampleEncoding.Float64Le };
        },
        RawU8 => {
            return kometa_codec::PcmSampleEncoding.PcmU8;
        },
        In24 => {
            return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.PcmI24Be } else { kometa_codec::PcmSampleEncoding.PcmI24Le };
        },
        In32 => {
            return if pcm.is_big_endian { kometa_codec::PcmSampleEncoding.PcmI32Be } else { kometa_codec::PcmSampleEncoding.PcmI32Le };
        },
        Ulaw => {
            return kometa_codec::PcmSampleEncoding.G711Ulaw;
        },
        Alaw => {
            return kometa_codec::PcmSampleEncoding.G711Alaw;
        },
        Unknown => {
            return kometa_codec::PcmSampleEncoding.Unknown;
        },
    }
}

fn pipeline_mp4_adpcm_encoding(enc: Mp4AdpcmEncoding) -> kometa_codec::AdpcmEncoding {
    match enc {
        ImaQt => { return kometa_codec::AdpcmEncoding.ImaQt; },
        MsAdpcm => { return kometa_codec::AdpcmEncoding.MsAdpcm; },
        ImaWav => { return kometa_codec::AdpcmEncoding.ImaWav; },
        Unknown => { return kometa_codec::AdpcmEncoding.None; },
    }
}

fn pipeline_webm_pcm_encoding(track: const WebmAudioTrack&) -> kometa_codec::PcmSampleEncoding {
    if track.is_float {
        if track.bit_depth == 32 {
            return if track.is_big_endian {
                kometa_codec::PcmSampleEncoding.Float32Be
            } else {
                kometa_codec::PcmSampleEncoding.Float32Le
            };
        }
        if track.bit_depth == 64 {
            return if track.is_big_endian {
                kometa_codec::PcmSampleEncoding.Float64Be
            } else {
                kometa_codec::PcmSampleEncoding.Float64Le
            };
        }
        return kometa_codec::PcmSampleEncoding.Unknown;
    }
    if track.bit_depth == 8 {
        return kometa_codec::PcmSampleEncoding.PcmU8;
    }
    if track.bit_depth == 16 {
        return if track.is_big_endian {
            kometa_codec::PcmSampleEncoding.PcmI16Be
        } else {
            kometa_codec::PcmSampleEncoding.PcmI16Le
        };
    }
    if track.bit_depth == 24 {
        return if track.is_big_endian {
            kometa_codec::PcmSampleEncoding.PcmI24Be
        } else {
            kometa_codec::PcmSampleEncoding.PcmI24Le
        };
    }
    if track.bit_depth == 32 {
        return if track.is_big_endian {
            kometa_codec::PcmSampleEncoding.PcmI32Be
        } else {
            kometa_codec::PcmSampleEncoding.PcmI32Le
        };
    }
    return kometa_codec::PcmSampleEncoding.Unknown;
}

inline fn pipeline_webm_opus_delay_samples(track: const WebmAudioTrack&) -> i64 {
    if track.codec_delay_ns == 0 {
        return 0;
    }
    let samples_u64 = (track.codec_delay_ns * 48000 + 500_000_000) / 1_000_000_000;
    return if samples_u64 > 65535 { 65535 } else { samples_u64 as! i64 };
}

fn pipeline_init_webm_opus<D>(dec: D&, track: const WebmAudioTrack&, priv_bytes: const u8[:]) -> kometa_codec::CodecError {
    let delay_samples = pipeline_webm_opus_delay_samples(track);
    var err = kometa_codec::CodecError.InvalidHeader;
    if priv_bytes.len >= 19 {
        err = dec.init_raw_opus(priv_bytes);
    } else if priv_bytes.len == 0 {
        var synth: u8[19] = [0; 19];
        let hdr_str: const u8[:] = "OpusHead";
        for i in hdr_str.len {
            synth[i] = hdr_str[i];
        }
        let ch: u8 = if track.channels >= 1 && track.channels <= 2 { track.channels } else if track.channels == 0 { 2 } else { 0 };
        guard ch > 0 else { return kometa_codec::CodecError.UnsupportedChannelLayout; }
        let pre: u16 = delay_samples as! u16;
        let sr:  u32 = if track.sample_rate > 0 { track.sample_rate } else { 48000 };
        synth[8] = 1;
        synth[9] = ch;
        synth[10] = (pre & 0xFF) as! u8;
        synth[11] = ((pre >> 8) & 0xFF) as! u8;
        synth[12] = (sr & 0xFF) as! u8;
        synth[13] = ((sr >> 8) & 0xFF) as! u8;
        synth[14] = ((sr >> 16) & 0xFF) as! u8;
        synth[15] = ((sr >> 24) & 0xFF) as! u8;
        synth[16] = 0;
        synth[17] = 0;
        synth[18] = 0;
        err = dec.init_raw_opus(synth[..]);
    }
    if err.ok() && track.codec_delay_ns > 0 {
        dec.opus_ref().skip_remaining = delay_samples;
    }
    return err;
}

fn pipeline_init_webm_decoder<D>(
    dec:  D&,
    info: const WebmContainerInfo&,
    src:  const u8[:],
) -> kometa_codec::CodecError {
    match info.audio.codec {
        Opus => {
            return pipeline_init_webm_opus(dec, info.audio, info.audio.codec_private_bytes(src));
        },
        Vorbis => {
            let cp = info.audio.codec_private_bytes(src);
            let p0, ok0 = vorbis_header_packet(cp, 0);
            let p1, ok1 = vorbis_header_packet(cp, 1);
            let p2, ok2 = vorbis_header_packet(cp, 2);
            guard ok0 && ok1 && ok2 else {
                return kometa_codec::CodecError.InvalidHeader;
            }
            return dec.init_raw_vorbis(p0, p1, p2);
        },
        Flac => {
            return dec.init_raw_flac(info.audio.flac_streaminfo_bytes(src));
        },
        Ac3 => {
            return dec.init_raw_ac3(false, info.audio.sample_rate, info.audio.channels);
        },
        Eac3 => {
            return dec.init_raw_ac3(true, info.audio.sample_rate, info.audio.channels);
        },
        Aac => {
            return dec.init_raw_aac(info.audio.aac_asc_bytes());
        },
        Mp3 => {
            return dec.init_raw_mp3(info.audio.sample_rate, info.audio.channels);
        },
        Mp2 => {
            return kometa_codec::CodecError.UnsupportedFormat;
        },
        Alac => {
            return dec.init_raw_alac(info.audio.alac_cookie_bytes(src));
        },
        Pcm => {
            let enc = pipeline_webm_pcm_encoding(info.audio);
            return dec.init_raw_pcm(enc, info.audio.sample_rate, info.audio.channels, info.audio.bit_depth);
        },
        MsAcm => {
            let wf = info.audio.ms_acm;
            guard wf.valid && wf.channels > 0 && wf.channels <= 8 else {
                return kometa_codec::CodecError.InvalidHeader;
            }
            let ch_u8 = wf.channels as! u8;
            let extra = info.audio.ms_acm_extra_bytes(src);
            if wf.format_tag == 0x0001 || wf.format_tag == 0x0003 || wf.format_tag == 0x0006 || wf.format_tag == 0x0007 {
                let enc = pipeline_asf_pcm_encoding(wf.format_tag, wf.bits_per_sample);
                return dec.init_raw_pcm(enc, wf.sample_rate, ch_u8, wf.bits_per_sample as! u8);
            }
            if wf.format_tag == 0x0002 {
                return dec.init_raw_adpcm(
                    kometa_codec::AdpcmEncoding.MsAdpcm,
                    wf.sample_rate,
                    ch_u8,
                    wf.block_align,
                    0,
                    extra,
                );
            }
            if wf.format_tag == 0x0011 {
                return dec.init_raw_adpcm(
                    kometa_codec::AdpcmEncoding.ImaWav,
                    wf.sample_rate,
                    ch_u8,
                    wf.block_align,
                    0,
                    extra,
                );
            }
            if wf.format_tag == 0x0055 {
                return dec.init_raw_mp3(wf.sample_rate, ch_u8);
            }
            if wf.format_tag >= 0x0160 && wf.format_tag <= 0x0163 {
                return dec.init_raw_wma(
                    wf.format_tag,
                    wf.channels,
                    wf.sample_rate,
                    wf.avg_bytes_per_sec,
                    wf.block_align,
                    wf.bits_per_sample,
                    extra,
                );
            }
            return kometa_codec::CodecError.UnsupportedFormat;
        },
        Unknown => {
            return kometa_codec::CodecError.UnsupportedFormat;
        },
    }
}

inline fn pipeline_is_raw_block_stream(fmt: kometa_codec::AudioFormat) -> bool {
    return fmt == kometa_codec::AudioFormat.Pcm
        || fmt == kometa_codec::AudioFormat.Wav
        || fmt == kometa_codec::AudioFormat.Aiff;
}

fn pipeline_webm_decode_sample<D>(
    track:       const WebmAudioTrack&,
    dec:         D&,
    pkt:         const u8[:],
    out_pcm:     f32[:],
    apply_strip: bool,
) -> kometa_codec::DecodeResult {
    if apply_strip {
        var recon_buf: u8[STREAM_WEBM_RECON_CAP] = [0; STREAM_WEBM_RECON_CAP];
        let recon, ok = webm_track_reconstruct_frame(track, pkt, recon_buf[..]);
        guard ok else {
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
        }
        return dec.decode_raw_packet(recon, out_pcm);
    }
    return dec.decode_raw_packet(pkt, out_pcm);
}

fn pipeline_trim_front_frames<D>(dec: const D&, out_pcm: f32[:], res: kometa_codec::DecodeResult&, drop_frames: i64) {
    let ch: i64 = max(1, dec.stream_info.channels as i64);
    let orig = res.frames_written;
    guard drop_frames > 0 && orig > 0 else { return; }
    let drop = if drop_frames < orig { drop_frames } else { orig };
    let keep = orig - drop;
    if keep > 0 {
        let drop_s = drop * ch;
        let keep_s = keep * ch;
        for i in keep_s {
            out_pcm[i] = out_pcm[drop_s + i];
        }
    }
    res.frames_written = keep;
}

fn pipeline_asf_pcm_encoding(format_tag: u16, bits_per_sample: u16) -> kometa_codec::PcmSampleEncoding {
    if format_tag == 0x0001 {
        if bits_per_sample == 8 { return kometa_codec::PcmSampleEncoding.PcmU8; }
        if bits_per_sample == 16 { return kometa_codec::PcmSampleEncoding.PcmI16Le; }
        if bits_per_sample == 24 { return kometa_codec::PcmSampleEncoding.PcmI24Le; }
        if bits_per_sample == 32 { return kometa_codec::PcmSampleEncoding.PcmI32Le; }
    } else if format_tag == 0x0003 {
        if bits_per_sample == 32 { return kometa_codec::PcmSampleEncoding.Float32Le; }
        if bits_per_sample == 64 { return kometa_codec::PcmSampleEncoding.Float64Le; }
    } else if format_tag == 0x0006 {
        return kometa_codec::PcmSampleEncoding.G711Alaw;
    } else if format_tag == 0x0007 {
        return kometa_codec::PcmSampleEncoding.G711Ulaw;
    }
    return kometa_codec::PcmSampleEncoding.Unknown;
}

inline fn pipeline_has_mp4_magic(src: const u8[:]) -> bool {
    guard src.len >= 8 else { return false; }
    let t0 = src[4];
    let t1 = src[5];
    let t2 = src[6];
    let t3 = src[7];
    let is_ftyp = t0 == 'f' && t1 == 't' && t2 == 'y' && t3 == 'p';
    let is_styp = t0 == 's' && t1 == 't' && t2 == 'y' && t3 == 'p';
    let is_moov = t0 == 'm' && t1 == 'o' && t2 == 'o' && t3 == 'v';
    let is_moof = t0 == 'm' && t1 == 'o' && t2 == 'o' && t3 == 'f';
    let is_sidx = t0 == 's' && t1 == 'i' && t2 == 'd' && t3 == 'x';
    let is_free = t0 == 'f' && t1 == 'r' && t2 == 'e' && t3 == 'e';
    let is_skip = t0 == 's' && t1 == 'k' && t2 == 'i' && t3 == 'p';
    let is_wide = t0 == 'w' && t1 == 'i' && t2 == 'd' && t3 == 'e';
    let is_mdat = t0 == 'm' && t1 == 'd' && t2 == 'a' && t3 == 't';
    return is_ftyp || is_styp || is_moov || is_moof || is_sidx || is_free || is_skip || is_wide || is_mdat;
}

fn pipeline_init_mp4<D>(p: AudioStreamPipeline&, dec: D&) -> kometa_codec::CodecError {
    let src = p.raw_buf[..];
    let info, st = mp4_parse(src);
    if st == Mp4Status.NeedMore {
        if !p.eos && p.raw_buf.len < STREAM_PIPELINE_BUF_CAP {
            return kometa_codec::CodecError.NeedMoreInput;
        }
        return kometa_codec::CodecError.InvalidHeader;
    }
    guard st.ok() && info.audio.found else {
        return kometa_codec::CodecError.InvalidHeader;
    }

    if p.cfg.downmix_stereo {
        dec.set_downmix_stereo(true);
    }

    var init_err = kometa_codec::CodecError.UnsupportedFormat;
    match info.audio.codec {
        Aac => {
            init_err = dec.init_raw_aac(info.audio.asc_bytes());
        },
        Opus => {
            init_err = dec.init_raw_opus(info.audio.opus_head_bytes());
        },
        Flac => {
            init_err = dec.init_raw_flac(info.audio.flac_streaminfo(src));
        },
        Alac => {
            init_err = dec.init_raw_alac(info.audio.alac_magic_cookie());
        },
        Ac3 => {
            init_err = dec.init_raw_ac3(false, info.audio.sample_rate, info.audio.channels);
        },
        Eac3 => {
            init_err = dec.init_raw_ac3(true, info.audio.sample_rate, info.audio.channels);
        },
        Pcm => {
            let enc = pipeline_mp4_pcm_encoding(info.audio.pcm);
            init_err = dec.init_raw_pcm(enc, info.audio.sample_rate, info.audio.channels, info.audio.pcm.bits_per_sample);
        },
        Mp3 => {
            init_err = dec.init_raw_mp3(info.audio.sample_rate, info.audio.channels);
        },
        Adpcm => {
            let enc = pipeline_mp4_adpcm_encoding(info.audio.adpcm.encoding);
            init_err = dec.init_raw_adpcm(
                enc,
                info.audio.sample_rate,
                info.audio.channels,
                info.audio.adpcm.block_align,
                info.audio.adpcm.samples_per_block,
                info.audio.adpcm.extra_bytes(),
            );
        },
        Unknown => {
            return kometa_codec::CodecError.UnsupportedFormat;
        },
    }
    if !init_err.ok() {
        return init_err;
    }

    p.mp4_info = info;
    if info.audio.is_fragmented || info.has_moof {
        let drop = if info.moov_end > 0 && !info.has_moof && info.moov_end <= p.raw_buf.len { info.moov_end } else { 0 };
        if drop > 0 {
            pipeline_shift_prefix(p, drop);
        }
        p.mp4_cur = Mp4SampleCursor {
            kind:           Mp4CursorKind.Fragment,
            track_id:       info.audio.track_id,
            timescale:      info.audio.timescale,
            trex_def_desc:  info.audio.trex_default_desc_idx,
            trex_def_dur:   info.audio.trex_default_duration,
            trex_def_size:  info.audio.trex_default_size,
            trex_def_flags: info.audio.trex_default_flags,
            ..
        };
        p.mp4_frag_base_ok = true;
    } else {
        let cur, ok = mp4_open_samples(src, info);
        guard ok else { return kometa_codec::CodecError.InvalidHeader; }
        p.mp4_cur = cur;
        p.mp4_frag_base_ok = false;
    }

    p.container = StreamContainerKind.Mp4;
    p.decoder_ready = true;
    return kometa_codec::CodecError.None;
}

fn pipeline_init_webm<D>(p: AudioStreamPipeline&, dec: D&) -> kometa_codec::CodecError {
    let src = p.raw_buf[..];
    let info, st = webm_parse(src);
    if st == WebmStatus.NeedMore {
        if !p.eos && p.raw_buf.len < STREAM_PIPELINE_BUF_CAP {
            return kometa_codec::CodecError.NeedMoreInput;
        }
        return kometa_codec::CodecError.InvalidHeader;
    }
    guard st.ok() && info.audio.found else {
        return kometa_codec::CodecError.InvalidHeader;
    }

    if p.cfg.downmix_stereo {
        dec.set_downmix_stereo(true);
    }

    var init_err = pipeline_init_webm_decoder(dec, info, src);
    if !init_err.ok() {
        return init_err;
    }

    let cur, ok = webm_open_clusters(src, info);
    guard ok else { return kometa_codec::CodecError.InvalidHeader; }

    p.webm_info = info;
    p.webm_cur = cur;
    p.webm_cur_sample = WebmSample { .. };
    p.webm_has_sample = false;
    p.webm_pkt_off = 0;
    p.webm_pending_seek = false;
    p.webm_target_ns = 0;
    p.webm_wma_flush = false;
    p.container = StreamContainerKind.Webm;
    p.decoder_ready = true;
    return kometa_codec::CodecError.None;
}

fn pipeline_open_asf_cursor_inplace(p: AudioStreamPipeline&, info: const AsfContainerInfo&) {
    let _ = asf_open_packets_into(p.asf_cur, p.raw_buf[..], info);
}

fn pipeline_init_asf<D>(p: AudioStreamPipeline&, dec: D&) -> kometa_codec::CodecError {
    let src = p.raw_buf[..];
    let info, st = asf_parse(src);
    if st == AsfStatus.NeedMore {
        if !p.eos && p.raw_buf.len < STREAM_PIPELINE_BUF_CAP {
            return kometa_codec::CodecError.NeedMoreInput;
        }
        return kometa_codec::CodecError.InvalidHeader;
    }
    guard st.ok() && info.has_data && info.audio.found else {
        return kometa_codec::CodecError.InvalidHeader;
    }
    guard !info.audio.encrypted else {
        return kometa_codec::CodecError.UnsupportedFormat;
    }

    if p.cfg.downmix_stereo {
        dec.set_downmix_stereo(true);
    }

    var init_err = kometa_codec::CodecError.UnsupportedFormat;
    match info.audio.codec {
        WmaV1, WmaV2, WmaPro, WmaLossless => {
            init_err = dec.init_raw_wma(
                info.audio.format_tag,
                info.audio.channels,
                info.audio.sample_rate,
                info.audio.avg_bytes_per_sec,
                info.audio.block_align,
                info.audio.bits_per_sample,
                info.audio.codec_data_bytes(),
            );
        },
        Mp3 => {
            init_err = dec.init_raw_mp3(info.audio.sample_rate, info.audio.channels as! u8);
        },
        Pcm => {
            let enc = pipeline_asf_pcm_encoding(info.audio.format_tag, info.audio.bits_per_sample);
            init_err = dec.init_raw_pcm(
                enc,
                info.audio.sample_rate,
                info.audio.channels as! u8,
                info.audio.bits_per_sample as! u8,
            );
        },
        Unknown, Other => {
            return kometa_codec::CodecError.UnsupportedFormat;
        },
    }
    if !init_err.ok() {
        return init_err;
    }

    p.asf_info = info;
    p.asf_has_pkt = false;
    p.asf_pkt_off = 0;
    p.asf_need_eof_flush = false;
    pipeline_open_asf_cursor_inplace(p, info);
    p.container = StreamContainerKind.Asf;
    p.decoder_ready = true;
    return kometa_codec::CodecError.None;
}

fn pipeline_mp4_advance_completed_frag(p: AudioStreamPipeline&) {
    guard p.mp4_cur.kind == Mp4CursorKind.Fragment && !p.mp4_cur.in_trun else { return; }
    if p.mp4_cur.in_moof {
        if p.mp4_cur.in_traf {
            loop {
                let child, st = mp4_next_box(p.raw_buf[..], p.mp4_cur.trun_scan_pos, p.mp4_cur.cur_traf_end, false);
                if st == Mp4Status.End {
                    p.mp4_cur.in_traf = false;
                    break;
                }
                if !st.ok() || child.box_type == MP4_BOX_TRUN {
                    return;
                }
                p.mp4_cur.trun_scan_pos = child.end;
            }
        }
        loop {
            let child, st = mp4_next_box(p.raw_buf[..], p.mp4_cur.traf_scan_pos, p.mp4_cur.cur_moof_end, false);
            if st == Mp4Status.End {
                p.mp4_cur.in_moof = false;
                break;
            }
            if !st.ok() || child.box_type == MP4_BOX_TRAF {
                return;
            }
            p.mp4_cur.traf_scan_pos = child.end;
        }
    }

    let raw_len = p.raw_buf.len;
    while !p.mp4_cur.in_moof && p.mp4_cur.moof_scan_pos < raw_len {
        let top, st = mp4_next_box(p.raw_buf[..], p.mp4_cur.moof_scan_pos, raw_len, true);
        if !st.ok() || top.box_type == MP4_BOX_MOOF {
            break;
        }
        p.mp4_cur.moof_scan_pos = top.end;
    }
}

fn pipeline_compact_mp4_fragment(p: AudioStreamPipeline&, force: bool) {
    guard p.mp4_cur.kind == Mp4CursorKind.Fragment else { return; }
    if !p.mp4_cur.in_trun && (force || p.raw_buf.len >= (STREAM_PIPELINE_BUF_CAP >> 1)) {
        pipeline_mp4_advance_completed_frag(p);
    }

    if !p.mp4_cur.in_moof {
        var drop = p.mp4_cur.moof_scan_pos;
        if drop > p.raw_buf.len {
            drop = p.raw_buf.len;
        }
        guard drop > 0 else { return; }
        if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (STREAM_PIPELINE_BUF_CAP >> 1) {
            return;
        }
        pipeline_shift_prefix(p, drop);
        p.mp4_cur.moof_scan_pos -= drop;
        return;
    }

    var drop = p.mp4_cur.cur_moof_start;
    if p.mp4_cur.base_data_offset < drop {
        drop = p.mp4_cur.base_data_offset;
    }
    if p.mp4_cur.data_cursor_off < drop {
        drop = p.mp4_cur.data_cursor_off;
    }
    if p.mp4_cur.in_trun && p.mp4_cur.trun_entries.start < drop {
        drop = p.mp4_cur.trun_entries.start;
    }
    guard drop > 0 else { return; }
    if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (STREAM_PIPELINE_BUF_CAP >> 1) {
        return;
    }

    pipeline_shift_prefix(p, drop);
    p.mp4_cur.moof_scan_pos -= drop;
    p.mp4_cur.cur_moof_start -= drop;
    p.mp4_cur.cur_moof_end -= drop;
    p.mp4_cur.traf_scan_pos -= drop;
    p.mp4_cur.cur_traf_end -= drop;
    p.mp4_cur.trun_scan_pos -= drop;
    p.mp4_cur.base_data_offset -= drop;
    p.mp4_cur.data_cursor_off -= drop;
    if p.mp4_cur.in_trun {
        p.mp4_cur.trun_entries.start -= drop;
        p.mp4_cur.trun_entries.end -= drop;
    }
}

fn pipeline_compact_webm(p: AudioStreamPipeline&, force: bool) {
    guard !p.webm_cur.in_block && p.webm_cur.scan_pos > 0 else { return; }
    let drop = p.webm_cur.scan_pos;
    if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (STREAM_PIPELINE_BUF_CAP >> 1) {
        return;
    }
    pipeline_shift_prefix(p, drop);
    p.webm_cur.scan_pos = 0;
    p.webm_cur.segment_data_start -= drop;
    if p.webm_cur.segment_end >= 0 {
        p.webm_cur.segment_end -= drop;
    }
    if p.webm_cur.cluster_end >= 0 {
        p.webm_cur.cluster_end -= drop;
    }
}

fn pipeline_compact_asf(p: AudioStreamPipeline&, force: bool) {
    guard !p.asf_has_pkt && !p.asf_cur.in_packet && !p.asf_cur.in_compressed else { return; }
    var drop = p.asf_cur.pkt_pos;
    if drop > p.raw_buf.len {
        drop = p.raw_buf.len;
    }
    guard drop > 0 else { return; }
    if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (STREAM_PIPELINE_BUF_CAP >> 1) {
        return;
    }
    pipeline_shift_prefix(p, drop);
    p.asf_cur.pkt_pos -= drop;
    p.asf_cur.data_packets_offset = max(0, p.asf_cur.data_packets_offset - drop);
    if p.asf_cur.data_end >= 0 {
        p.asf_cur.data_end = max(0, p.asf_cur.data_end - drop);
    }
}

fn pipeline_compact_elementary<D>(p: AudioStreamPipeline&, dec: D&, force: bool) -> i64 {
    let drop = dec.cursor_offset();
    guard drop > 0 else { return 0; }
    if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (STREAM_PIPELINE_BUF_CAP >> 1) {
        return 0;
    }
    if dec.rebase_input(drop) {
        pipeline_shift_prefix(p, drop);
        return drop;
    }
    return 0;
}

// Forces immediate compaction of all safely consumed bytes inside `p.raw_buf` and rebases cursors.
fn compact<D>(p: AudioStreamPipeline&, dec: D&) -> i64 {
    match p.container {
        Elementary => { return pipeline_compact_elementary(p, dec, true); },
        Mp4 => {
            if p.mp4_has_sample { return 0; }
            let before = p.raw_buf.len;
            pipeline_compact_mp4_fragment(p, true);
            return before - p.raw_buf.len;
        },
        Webm => {
            if p.webm_has_sample { return 0; }
            let before = p.raw_buf.len;
            pipeline_compact_webm(p, true);
            return before - p.raw_buf.len;
        },
        Asf => {
            if p.asf_has_pkt { return 0; }
            let before = p.raw_buf.len;
            pipeline_compact_asf(p, true);
            return before - p.raw_buf.len;
        },
        Unprobed => { return 0; },
    }
}

fn pipeline_mp4_frag_needs_more(src: const u8[:], start_pos: i64) -> bool {
    let n = src.len;
    var pos = if start_pos >= 0 { start_pos } else { 0 };
    while pos < n {
        if pos + 8 > n {
            return true;
        }
        let s0: i64 = src[pos];
        let s1: i64 = src[pos + 1];
        let s2: i64 = src[pos + 2];
        let s3: i64 = src[pos + 3];
        var sz: i64 = (s0 << 24) | (s1 << 16) | (s2 << 8) | s3;
        if sz == 1 {
            if pos + 16 > n {
                return true;
            }
            let hi = ((src[pos + 8] as i64) << 24) | ((src[pos + 9] as i64) << 16)
                | ((src[pos + 10] as i64) << 8) | src[pos + 11];
            let lo = ((src[pos + 12] as i64) << 24) | ((src[pos + 13] as i64) << 16)
                | ((src[pos + 14] as i64) << 8) | src[pos + 15];
            if hi != 0 || lo < 16 {
                return false;
            }
            sz = lo;
        } else if sz == 0 {
            return true;
        } else if sz < 8 {
            return false;
        }
        if pos + sz > n {
            return true;
        }
        let is_moof = src[pos + 4] == 'm' && src[pos + 5] == 'o' && src[pos + 6] == 'o' && src[pos + 7] == 'f';
        if is_moof {
            let nxt = pos + sz;
            if nxt + 8 > n {
                return true;
            }
            let nsz = ((src[nxt] as i64) << 24) | ((src[nxt + 1] as i64) << 16)
                | ((src[nxt + 2] as i64) << 8) | src[nxt + 3];
            if nsz >= 8 && nxt + nsz > n {
                return true;
            }
            return false;
        }
        pos += sz;
    }
    return true;
}

fn pipeline_step_mp4<D>(p: AudioStreamPipeline&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult {
    let out_ch = max(1, dec.stream_info.channels as i64);
    let is_pcm = pipeline_is_raw_block_stream(dec.format);
    let pcm_cap = min(out_pcm.len / out_ch, 1024);
    var acc_frames: i64 = 0;
    var acc_bytes:  i64 = 0;
    loop {
        var saved_cur = p.mp4_cur;
        var sample = p.mp4_cur_sample;
        if !p.mp4_has_sample {
            var st = Mp4Status.Ok;
            sample, st = p.mp4_cur.next(p.raw_buf[..]);
            if st == Mp4Status.NeedMore {
                if acc_frames > 0 {
                    p.mp4_cur = saved_cur;
                    pipeline_compact_mp4_fragment(p, false);
                    return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None };
                }
                if p.eos {
                    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
                }
                pipeline_compact_mp4_fragment(p, true);
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
            }
            if st == Mp4Status.Invalid && !p.eos && p.mp4_cur.kind == Mp4CursorKind.Fragment
                && pipeline_mp4_frag_needs_more(p.raw_buf[..], p.mp4_cur.moof_scan_pos) {
                if acc_frames > 0 {
                    p.mp4_cur = saved_cur;
                    pipeline_compact_mp4_fragment(p, false);
                    return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None };
                }
                pipeline_compact_mp4_fragment(p, true);
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
            }
            if st == Mp4Status.End {
                if acc_frames > 0 {
                    p.mp4_cur = saved_cur;
                    pipeline_compact_mp4_fragment(p, false);
                    return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None };
                }
                if !p.eos && p.mp4_cur.kind == Mp4CursorKind.Fragment {
                    p.mp4_cur.done = false;
                    pipeline_compact_mp4_fragment(p, true);
                    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
                }
                if dec.format == kometa_codec::AudioFormat.Aiff && dec.aiff_ref().ima4_pkt_pos < dec.aiff_ref().ima4_pkt_len {
                    let rem_out = out_pcm[(acc_frames * out_ch)..];
                    let res = dec.decode_raw_packet("", rem_out);
                    if res.err.ok() && res.frames_written > 0 {
                        acc_frames += res.frames_written;
                        return kometa_codec::DecodeResult {
                            bytes_consumed: acc_bytes,
                            frames_written: acc_frames,
                            err:            kometa_codec::CodecError.None,
                        };
                    }
                    if !res.err.ok() && acc_frames == 0 {
                        return res;
                    }
                }
                return kometa_codec::DecodeResult {
                    bytes_consumed: 0,
                    frames_written: 0,
                    err:            kometa_codec::CodecError.None,
                };
            }
            if !st.ok() {
                if acc_frames > 0 {
                    p.mp4_cur = saved_cur;
                    pipeline_compact_mp4_fragment(p, false);
                    return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None };
                }
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
            }
        }

        var pkt = sample.slice(p.raw_buf[..]);
        if p.mp4_has_sample && p.mp4_pkt_off > 0 {
            pkt = pkt[p.mp4_pkt_off..];
        }
        let rem_out = out_pcm[(acc_frames * out_ch)..];
        let res = dec.decode_raw_packet(pkt, rem_out);
        if !res.err.ok() {
            if !p.mp4_has_sample && res.err == kometa_codec::CodecError.OutputBufferTooSmall {
                p.mp4_cur = saved_cur;
            }
            if acc_frames > 0 {
                if !p.mp4_has_sample { p.mp4_cur = saved_cur; }
                pipeline_compact_mp4_fragment(p, false);
                return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None };
            }
            return res;
        }
        if is_pcm && res.bytes_consumed < pkt.len && (res.bytes_consumed > 0 || res.frames_written > 0) {
            p.mp4_cur_sample = sample;
            p.mp4_has_sample = true;
            p.mp4_pkt_off += res.bytes_consumed;
            acc_frames += res.frames_written;
            acc_bytes += res.bytes_consumed;
            if acc_frames == 0 {
                continue;
            }
            return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None };
        }
        p.mp4_has_sample = false;
        p.mp4_pkt_off = 0;
        acc_frames += res.frames_written;
        acc_bytes += res.bytes_consumed;
        if acc_frames == 0 {
            pipeline_compact_mp4_fragment(p, false);
            continue;
        }
        if !is_pcm || acc_frames >= pcm_cap {
            pipeline_compact_mp4_fragment(p, false);
            return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None };
        }
    }
}

fn pipeline_step_asf_pkt<D>(
    p:       const AudioStreamPipeline&,
    dec:     D&,
    out_pcm: f32[:],
) -> i64, kometa_codec::DecodeResult {
    let full_pkt = p.asf_pkt.slice(p.asf_cur, p.raw_buf[..]);
    if p.asf_pkt_off >= full_pkt.len {
        return full_pkt.len, kometa_codec::DecodeResult { .. };
    }
    let pkt_slice = if p.asf_pkt_off > 0 { full_pkt[p.asf_pkt_off..] } else { full_pkt };
    return full_pkt.len, dec.decode_raw_packet(pkt_slice, out_pcm);
}

fn pipeline_step_asf<D>(p: AudioStreamPipeline&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult {
    loop {
        if !p.asf_has_pkt {
            let pkt_n, st = p.asf_cur.next_incremental(p.raw_buf[..]);
            if st == AsfStatus.NeedMore {
                if p.eos {
                    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
                }
                pipeline_compact_asf(p, true);
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
            }
            if st == AsfStatus.End {
                let pkt_limit_done = p.asf_cur.total_packets > 0 && p.asf_cur.pkt_idx >= p.asf_cur.total_packets;
                let live_need_more = !p.eos
                    && !pkt_limit_done
                    && (p.asf_cur.data_end < 0 || p.asf_cur.total_packets == 0)
                    && p.asf_cur.pkt_pos >= p.raw_buf.len;
                if live_need_more {
                    p.asf_cur.done = false;
                    pipeline_compact_asf(p, true);
                    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
                }
                if dec.format == kometa_codec::AudioFormat.Wma && p.asf_need_eof_flush {
                    p.asf_need_eof_flush = false;
                    let fres = dec.decode_raw_packet(p.raw_buf[0..0], out_pcm);
                    if !fres.err.ok() {
                        if fres.err == kometa_codec::CodecError.OutputBufferTooSmall {
                            p.asf_need_eof_flush = true;
                        }
                        return fres;
                    }
                    if fres.frames_written > 0 {
                        return fres;
                    }
                }
                return kometa_codec::DecodeResult {
                    bytes_consumed: 0,
                    frames_written: 0,
                    err:            kometa_codec::CodecError.None,
                };
            }
            if !st.ok() {
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
            }
            p.asf_pkt = pkt_n;
            p.asf_has_pkt = true;
            p.asf_pkt_off = 0;
        }

        let full_len, res = pipeline_step_asf_pkt(p, dec, out_pcm);
        if p.asf_pkt_off >= full_len {
            p.asf_has_pkt = false;
            p.asf_pkt_off = 0;
            pipeline_compact_asf(p, false);
            continue;
        }
        let slice_len = full_len - p.asf_pkt_off;
        if !res.err.ok() {
            return res;
        }
        if dec.format == kometa_codec::AudioFormat.Wma {
            p.asf_need_eof_flush = true;
        }
        if dec.format == kometa_codec::AudioFormat.Wma && res.bytes_consumed == 0 && res.frames_written > 0 {
            return res;
        }
        if res.bytes_consumed > 0 && res.bytes_consumed < slice_len {
            p.asf_pkt_off += res.bytes_consumed;
            return res;
        }
        p.asf_has_pkt = false;
        p.asf_pkt_off = 0;
        pipeline_compact_asf(p, false);
        if res.frames_written > 0 {
            return res;
        }
    }
}

fn pipeline_step_webm<D>(p: AudioStreamPipeline&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult {
    let is_block_stream = pipeline_is_raw_block_stream(dec.format);
    loop {
        let saved_cur = p.webm_cur;
        var sample = p.webm_cur_sample;
        if !p.webm_has_sample {
            var st = WebmStatus.Ok;
            sample, st = p.webm_cur.next(p.raw_buf[..]);
            if st == WebmStatus.NeedMore {
                if p.eos {
                    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
                }
                pipeline_compact_webm(p, true);
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
            }
            if st == WebmStatus.End {
                if !p.eos {
                    p.webm_cur.done = false;
                    pipeline_compact_webm(p, true);
                    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
                }
                if dec.format == kometa_codec::AudioFormat.Wma && p.webm_wma_flush {
                    let empty_s = p.raw_buf[0..0];
                    let fres = dec.decode_raw_packet(empty_s, out_pcm);
                    if !fres.err.ok() || fres.frames_written == 0 {
                        p.webm_wma_flush = false;
                    }
                    if !fres.err.ok() || fres.frames_written > 0 {
                        return fres;
                    }
                }
                if dec.format == kometa_codec::AudioFormat.Aiff && dec.aiff_ref().ima4_pkt_pos < dec.aiff_ref().ima4_pkt_len {
                    let empty_s = p.raw_buf[0..0];
                    let fres = dec.decode_raw_packet(empty_s, out_pcm);
                    return fres;
                }
                return kometa_codec::DecodeResult {
                    bytes_consumed: 0,
                    frames_written: 0,
                    err:            kometa_codec::CodecError.None,
                };
            }
            if !st.ok() {
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
            }
        }

        let is_cont = p.webm_has_sample;
        var pkt = sample.slice(p.raw_buf[..]);
        if is_cont && p.webm_pkt_off > 0 {
            pkt = pkt[p.webm_pkt_off..];
        }
        let apply_strip = p.webm_pkt_off == 0 && p.webm_info.audio.has_header_stripping();
        let strip_off: i64 = if apply_strip { p.webm_info.audio.header_strip_len } else { 0 };
        let input_len = pkt.len + strip_off;
        var res = pipeline_webm_decode_sample(p.webm_info.audio, dec, pkt, out_pcm, apply_strip);
        if !res.err.ok() {
            if !is_cont && res.err == kometa_codec::CodecError.OutputBufferTooSmall {
                p.webm_cur = saved_cur;
            }
            return res;
        }
        if dec.format == kometa_codec::AudioFormat.Wma {
            p.webm_wma_flush = true;
        }
        if dec.format == kometa_codec::AudioFormat.Wma && res.bytes_consumed == 0 && res.frames_written > 0 {
            p.webm_cur_sample = sample;
            p.webm_has_sample = true;
            return res;
        }

        let sr_u64: u64 = dec.stream_info.sample_rate;
        let pre_discard_frames = res.frames_written;
        if sample.discard_padding_ns > 0 && res.frames_written > 0 && sr_u64 > 0 && (!is_block_stream || res.bytes_consumed >= input_len) {
            let pad_ns:   u64 = sample.discard_padding_ns as! u64;
            let drop_u64: u64 = (pad_ns * sr_u64) / 1_000_000_000;
            let drop_i:   i64 = drop_u64 as! i64;
            if drop_i > 0 {
                res.frames_written = if drop_i < res.frames_written { res.frames_written - drop_i } else { 0 };
            }
        }

        var partial = false;
        if is_block_stream && res.bytes_consumed < input_len && (res.bytes_consumed > 0 || res.frames_written > 0) {
            partial = true;
            p.webm_cur_sample = sample;
            p.webm_has_sample = true;
            let pkt_adv = if res.bytes_consumed > strip_off { res.bytes_consumed - strip_off } else { 0 };
            p.webm_pkt_off += pkt_adv;
        } else {
            p.webm_has_sample = false;
            p.webm_pkt_off = 0;
        }

        if p.webm_pending_seek {
            var blk_dur_ns = sample.duration_ns;
            if partial || blk_dur_ns == 0 {
                if pre_discard_frames > 0 && sr_u64 > 0 {
                    blk_dur_ns = ((pre_discard_frames as! u64) * 1_000_000_000) / sr_u64;
                }
            }
            if partial && sr_u64 > 0 && res.frames_written > 0 {
                p.webm_cur_sample.time_ns += blk_dur_ns;
            }
            if sample.time_ns + blk_dur_ns <= p.webm_target_ns {
                if !partial {
                    pipeline_compact_webm(p, false);
                }
                continue;
            }
            if sample.time_ns < p.webm_target_ns && sr_u64 > 0 && res.frames_written > 0 {
                let skip_ns = p.webm_target_ns - sample.time_ns;
                let skip_f: i64 = ((skip_ns * sr_u64) / 1_000_000_000) as! i64;
                pipeline_trim_front_frames(dec, out_pcm, res, skip_f);
            }
            p.webm_pending_seek = false;
            if res.frames_written == 0 {
                if !partial {
                    pipeline_compact_webm(p, false);
                }
                continue;
            }
        }

        if !partial {
            pipeline_compact_webm(p, false);
        }
        if res.frames_written > 0 {
            return res;
        }
    }
}

// Drives one incremental decode step using data currently buffered in `p`, writing interleaved
// normalized `f32` PCM samples into `out_pcm` and compacting consumed bytes in O(1) memory.
// Returns `CodecError.NeedMoreInput` when more HTTP bytes are needed, or `(frames_written: 0, err: None)` at EOS.
//
// Example:
//   let res = pipe.decode_step(dec, pcm_out[..]);
fn decode_step<D>(p: AudioStreamPipeline&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult {
    if p.container == StreamContainerKind.Unprobed {
        if p.raw_buf.len == 0 {
            if p.eos {
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.InvalidHeader };
            }
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
        }
        if !p.eos && p.cfg.input_mode == StreamInputMode.Auto {
            if p.raw_buf.len < 12 {
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
            }
            if pipeline_is_asf_guid_prefix(p.raw_buf[..]) {
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
            }
        }

        let want_mp4 = p.cfg.input_mode == StreamInputMode.Mp4
            || (p.cfg.input_mode == StreamInputMode.Auto && (mp4_probe(p.raw_buf[..]) || pipeline_has_mp4_magic(p.raw_buf[..])));
        if want_mp4 {
            let perr = pipeline_init_mp4(p, dec);
            if !perr.ok() {
                return kometa_codec::DecodeResult { err: perr };
            }
        } else {
            let want_webm = p.cfg.input_mode == StreamInputMode.Webm
                || (p.cfg.input_mode == StreamInputMode.Auto && (webm_probe(p.raw_buf[..]) || pipeline_has_webm_magic(p.raw_buf[..])));
            if want_webm {
                let perr = pipeline_init_webm(p, dec);
                if !perr.ok() {
                    return kometa_codec::DecodeResult { err: perr };
                }
            } else {
                let want_asf = p.cfg.input_mode == StreamInputMode.Asf
                    || (p.cfg.input_mode == StreamInputMode.Auto && asf_probe(p.raw_buf[..]));
                if want_asf {
                    let perr = pipeline_init_asf(p, dec);
                    if !perr.ok() {
                        return kometa_codec::DecodeResult { err: perr };
                    }
                } else {
                    p.container = StreamContainerKind.Elementary;
                }
            }
        }
    }

    match p.container {
        Elementary => {
            if !p.decoder_ready {
                if p.cfg.downmix_stereo {
                    dec.set_downmix_stereo(true);
                }
                let err = dec.init(p.raw_buf[..]);
                if !err.ok() {
                    return kometa_codec::DecodeResult { err: err };
                }
                p.decoder_ready = true;
            }
            let res = dec.decode_chunk(p.raw_buf[..], out_pcm);
            if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
                return res;
            }
            let _ = pipeline_compact_elementary(p, dec, !res.err.ok() || res.frames_written == 0);
            if res.err == kometa_codec::CodecError.NeedMoreInput && p.eos {
                return kometa_codec::DecodeResult {
                    bytes_consumed: res.bytes_consumed,
                    frames_written: 0,
                    err:            kometa_codec::CodecError.None,
                };
            }
            return res;
        },
        Mp4 => {
            return pipeline_step_mp4(p, dec, out_pcm);
        },
        Webm => {
            return pipeline_step_webm(p, dec, out_pcm);
        },
        Asf => {
            return pipeline_step_asf(p, dec, out_pcm);
        },
        Unprobed => {
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.InvalidHeader };
        },
    }
}

// Seeks non-discarded buffered audio/container streams in `p` to `target_ms` milliseconds.
// Returns `NeedMoreInput` if prefix bytes required for seeking were already compacted away.
fn seek_to_ms<D>(p: AudioStreamPipeline&, dec: D&, target_ms: u64) -> kometa_codec::CodecError {
    guard p.decoder_ready else { return kometa_codec::CodecError.InvalidHeader; }
    match p.container {
        Elementary => {
            return dec.seek_to_ms(p.raw_buf[..], target_ms);
        },
        Mp4 => {
            guard p.discarded_bytes == 0 else { return kometa_codec::CodecError.NeedMoreInput; }
            let target_us: u64 = if target_ms <= 0xFFFF_FFFF_FFFF_FFFF / 1000 {
                target_ms * 1000
            } else {
                0xFFFF_FFFF_FFFF_FFFF
            };
            guard mp4_seek_time_us(p.mp4_cur, p.raw_buf[..], p.mp4_info, target_us) else {
                return kometa_codec::CodecError.NeedMoreInput;
            }
            p.mp4_has_sample = false;
            p.mp4_pkt_off = 0;
            let _ = dec.flush_raw_state();
            return kometa_codec::CodecError.None;
        },
        Webm => {
            guard p.discarded_bytes == 0 else { return kometa_codec::CodecError.NeedMoreInput; }
            let target_ns: u64 = if target_ms <= 0xFFFF_FFFF_FFFF_FFFF / 1_000_000 {
                target_ms * 1_000_000
            } else {
                0xFFFF_FFFF_FFFF_FFFF
            };
            let preroll_ns: u64 = if p.webm_info.audio.codec == WebmAudioCodec.Opus {
                p.webm_info.audio.seek_pre_roll_ns
            } else {
                0
            };
            let seek_ns: u64 = if target_ns > preroll_ns { target_ns - preroll_ns } else { 0 };
            guard webm_seek_time_ns(p.webm_cur, p.raw_buf[..], p.webm_info, seek_ns) else {
                return kometa_codec::CodecError.NeedMoreInput;
            }
            p.webm_cur_sample = WebmSample { .. };
            p.webm_has_sample = false;
            p.webm_pkt_off = 0;
            p.webm_wma_flush = false;
            let _ = dec.flush_raw_state();
            dec.seek_skip_frames = 0;
            if p.webm_info.audio.codec == WebmAudioCodec.Opus && seek_ns == 0 {
                let delay_s = pipeline_webm_opus_delay_samples(p.webm_info.audio);
                dec.opus_ref().skip_remaining = if delay_s > 0 { delay_s } else { dec.opus_ref().head.pre_skip };
            }
            p.webm_pending_seek = target_ns > 0;
            p.webm_target_ns = target_ns;
            return kometa_codec::CodecError.None;
        },
        Asf => {
            guard p.discarded_bytes == 0 else { return kometa_codec::CodecError.NeedMoreInput; }
            guard asf_seek_time_ms(p.asf_cur, p.raw_buf[..], p.asf_info, target_ms) else {
                return kometa_codec::CodecError.NeedMoreInput;
            }
            p.asf_has_pkt = false;
            p.asf_pkt_off = 0;
            p.asf_need_eof_flush = false;
            let _ = dec.flush_raw_state();
            return kometa_codec::CodecError.None;
        },
        Unprobed => {
            return kometa_codec::CodecError.InvalidHeader;
        },
    }
}

// ---- HLS M3U8 playlist helper ----------------------------------------------

// Resets `hls` completely (clearing dispatched sequence history and `#EXT-X-MAP`).
fn reset(hls: HlsPlaylistCursor&) {
    hls.m3u8 = M3u8Cursor { .. };
    hls.init_uri.clear();
    hls.init_br_len = -1;
    hls.init_br_off = -1;
    hls.has_init_map = false;
    hls.init_dirty = false;
    hls.has_last_dispatched = false;
    hls.last_dispatched_seq = 0;
    hls.end_list = false;
    hls.target_duration_sec = 0;
    hls.media_sequence = 0;
}

// Opens (or reloads) a Media `.m3u8` playlist in `hls` while preserving `last_dispatched_seq`
// so live playlist reloads skip previously emitted segments seamlessly.
//
// Example:
//   var hls = kometa::HlsPlaylistCursor { .. };
//   assert(hls.begin_playlist(m3u8_bytes));
fn begin_playlist(hls: HlsPlaylistCursor&, src: const u8[:]) -> bool {
    let cur, ok = m3u8_open(src);
    guard ok else { return false; }
    hls.m3u8 = cur;
    return true;
}

// Advances to the next unseen media segment in `src`, tracking `#EXT-X-MAP` updates and
// updating `last_dispatched_seq`. Returns `(HlsNextSegment, HlsStepStatus)`.
fn next_segment(hls: HlsPlaylistCursor&, src: const u8[:]) -> HlsNextSegment, HlsStepStatus {
    loop {
        let item = hls.m3u8.next(src);
        hls.end_list = hls.m3u8.header.end_list;
        hls.target_duration_sec = hls.m3u8.header.target_duration_sec;
        hls.media_sequence = hls.m3u8.header.media_sequence;
        match item {
            InitMap m => {
                let raw_uri = m.map.uri.slice(src);
                var same = hls.has_init_map && raw_uri.len == hls.init_uri.len
                    && m.map.byte_range_len == hls.init_br_len && m.map.byte_range_off == hls.init_br_off;
                if same {
                    for i in raw_uri.len {
                        if raw_uri[i] != hls.init_uri[i] {
                            same = false;
                            break;
                        }
                    }
                }
                hls.init_uri.clear();
                let copy_len = if raw_uri.len < hls.init_uri.cap { raw_uri.len } else { hls.init_uri.cap };
                if copy_len > 0 {
                    hls.init_uri.append(raw_uri[..copy_len]);
                }
                hls.init_br_len = m.map.byte_range_len;
                hls.init_br_off = m.map.byte_range_off;
                hls.has_init_map = true;
                if !same {
                    hls.init_dirty = true;
                }
            },
            Segment s => {
                if hls.has_last_dispatched && s.seg.sequence <= hls.last_dispatched_seq {
                    continue;
                }
                hls.last_dispatched_seq = s.seg.sequence;
                hls.has_last_dispatched = true;

                var out = HlsNextSegment {
                    seg:          s.seg,
                    init_br_len:  hls.init_br_len,
                    init_br_off:  hls.init_br_off,
                    has_init_map: hls.has_init_map,
                    init_changed: hls.init_dirty,
                    ..
                };
                if hls.has_init_map && hls.init_uri.len > 0 {
                    out.init_uri.append(hls.init_uri[..]);
                }
                hls.init_dirty = false;
                return out, HlsStepStatus.Segment;
            },
            Variant _v => {},
            End => {
                return HlsNextSegment { .. }, HlsStepStatus.End;
            },
            Error => {
                return HlsNextSegment { .. }, HlsStepStatus.Error;
            },
        }
    }
}

// Selects the highest-bandwidth variant from a Master `.m3u8` playlist (`<= max_bandwidth` if `> 0`,
// otherwise overall highest bandwidth; falls back to lowest bandwidth if all exceed `max_bandwidth`).
fn hls_pick_variant(master_src: const u8[:], max_bandwidth: u64 = 0) -> M3u8Variant, bool {
    var cur, ok = m3u8_open(master_src);
    guard ok else { return M3u8Variant { .. }, false; }

    var best_fit = M3u8Variant { .. };
    var have_fit = false;
    var min_var = M3u8Variant { .. };
    var have_any = false;

    loop {
        let item = cur.next(master_src);
        match item {
            Variant v => {
                if !have_any || v.var_info.bandwidth < min_var.bandwidth {
                    min_var = v.var_info;
                    have_any = true;
                }
                if max_bandwidth == 0 || v.var_info.bandwidth <= max_bandwidth {
                    if !have_fit || v.var_info.bandwidth > best_fit.bandwidth {
                        best_fit = v.var_info;
                        have_fit = true;
                    }
                }
            },
            Segment _s => {},
            InitMap _m => {},
            End => { break; },
            Error => { return M3u8Variant { .. }, false; },
        }
    }

    if have_fit {
        return best_fit, true;
    }
    if have_any {
        return min_var, true;
    }
    return M3u8Variant { .. }, false;
}

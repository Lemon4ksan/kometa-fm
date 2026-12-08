// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Sans-IO incremental streaming pipeline bridging HTTP/ICY byte streams, CP1251 metadata
// normalization, container/raw auto-detection (MP3, ADTS AAC, Ogg, FLAC, WAV, MP4/fMP4, WebM),
// O(1) sliding-window compaction, `AudioDecoder`, and HLS M3U8 playlist tracking.
namespace kometa;

import std;
import media.cp1251;
import media.icy;
import media.id3v2;
import media.m3u8;
import media.mp4;
import media.webm;
import codec.types;
import codec.decoder;

const STREAM_PIPELINE_BUF_CAP:     i64 = 524288; // 512 KiB sliding window (`0 data stacks`)
const STREAM_PIPELINE_COMPACT_MIN: i64 = 16384;  // Batch prefix shift threshold to minimize memmove
const STREAM_META_TEXT_CAP:        i64 = 512;
const STREAM_HLS_URI_CAP:          i64 = 512;

// Caller input hint for `AudioStreamPipeline`.
enum StreamInputMode {
    Auto,
    Mp4,
    Webm,
    Elementary,
}

// Probed container layer active inside `AudioStreamPipeline`.
enum StreamContainerKind {
    Unprobed,
    Elementary,
    Mp4,
    Webm,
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
    cfg:              StreamPipelineConfig = StreamPipelineConfig { .. },
    container:        StreamContainerKind  = StreamContainerKind.Unprobed,
    eos:              bool                 = false,
    decoder_ready:    bool                 = false,
    raw_buf:          u8[..524288]         = [],
    icy:              IcyDemuxer           = IcyDemuxer { .. },
    icy_active:       bool                 = false,
    meta_pending:     StreamMetaUpdate     = StreamMetaUpdate { .. },
    has_meta_pending: bool                 = false,
    mp4_info:         Mp4ContainerInfo     = Mp4ContainerInfo { .. },
    mp4_cur:          Mp4SampleCursor      = Mp4SampleCursor { .. },
    mp4_frag_base_ok: bool                 = false,
    webm_info:        WebmContainerInfo    = WebmContainerInfo { .. },
    webm_cur:         WebmClusterCursor    = WebmClusterCursor { .. },
    discarded_bytes:  u64                  = 0,
    fed_bytes:        u64                  = 0,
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
    p.webm_info = WebmContainerInfo { .. };
    p.webm_cur = WebmClusterCursor { .. };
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
    return p.raw_buf.cap - p.raw_buf.len;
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
        let space = p.raw_buf.cap - p.raw_buf.len;
        let take = if chunk.len < space { chunk.len } else { space };
        if take > 0 {
            p.raw_buf.append(chunk[..take]);
            p.fed_bytes += take as! u64;
        }
        return take;
    }

    var pos: i64 = 0;
    while pos < chunk.len {
        if p.icy.state == IcyState.Error {
            break;
        }
        let space = p.raw_buf.cap - p.raw_buf.len;
        var feed_end = chunk.len;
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
    p.raw_buf.resize(keep);
    p.discarded_bytes += actual as! u64;
}

inline fn pipeline_has_webm_magic(src: const u8[:]) -> bool {
    guard src.len >= 4 else { return false; }
    return src[0] == 0x1A && src[1] == 0x45 && src[2] == 0xDF && src[3] == 0xA3;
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

fn pipeline_init_mp4(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&) -> kometa_codec::CodecError {
    let src = p.raw_buf[..];
    let info, st = mp4_parse(src);
    if st == Mp4Status.NeedMore {
        if !p.eos && p.raw_buf.len < p.raw_buf.cap {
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
        Mp3 => {
            init_err = dec.init_raw_mp3(info.audio.sample_rate, info.audio.channels);
        },
        Unknown => {
            return kometa_codec::CodecError.UnsupportedFormat;
        },
        // Fallback for Stage-1 Mp4AudioCodec variants (Alac/Ac3/Eac3/Pcm) wired in Stage-2.
        _ => {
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

fn pipeline_init_webm(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&) -> kometa_codec::CodecError {
    let src = p.raw_buf[..];
    let info, st = webm_parse(src);
    if st == WebmStatus.NeedMore {
        if !p.eos && p.raw_buf.len < p.raw_buf.cap {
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
        Opus => {
            init_err = dec.init_raw_opus(info.audio.codec_private_bytes(src));
        },
        Vorbis => {
            let cp = info.audio.codec_private_bytes(src);
            let p0, ok0 = vorbis_header_packet(cp, 0);
            let p1, ok1 = vorbis_header_packet(cp, 1);
            let p2, ok2 = vorbis_header_packet(cp, 2);
            guard ok0 && ok1 && ok2 else {
                return kometa_codec::CodecError.InvalidHeader;
            }
            init_err = dec.init_raw_vorbis(p0, p1, p2);
        },
        Flac => {
            init_err = dec.init_raw_flac(info.audio.flac_streaminfo_bytes(src));
        },
        Unknown => {
            return kometa_codec::CodecError.UnsupportedFormat;
        },
    }
    if !init_err.ok() {
        return init_err;
    }

    let cur, ok = webm_open_clusters(src, info);
    guard ok else { return kometa_codec::CodecError.InvalidHeader; }

    p.webm_info = info;
    p.webm_cur = cur;
    p.container = StreamContainerKind.Webm;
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

    while !p.mp4_cur.in_moof && p.mp4_cur.moof_scan_pos < p.raw_buf.len {
        let top, st = mp4_next_box(p.raw_buf[..], p.mp4_cur.moof_scan_pos, p.raw_buf.len, true);
        if !st.ok() || top.box_type == MP4_BOX_MOOF {
            break;
        }
        p.mp4_cur.moof_scan_pos = top.end;
    }
}

fn pipeline_compact_mp4_fragment(p: AudioStreamPipeline&, force: bool) {
    guard p.mp4_cur.kind == Mp4CursorKind.Fragment else { return; }
    if !p.mp4_cur.in_trun && (force || p.raw_buf.len >= (p.raw_buf.cap >> 1)) {
        pipeline_mp4_advance_completed_frag(p);
    }

    if !p.mp4_cur.in_moof {
        var drop = p.mp4_cur.moof_scan_pos;
        if drop > p.raw_buf.len {
            drop = p.raw_buf.len;
        }
        guard drop > 0 else { return; }
        if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (p.raw_buf.cap >> 1) {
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
    if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (p.raw_buf.cap >> 1) {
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
    if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (p.raw_buf.cap >> 1) {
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

fn pipeline_compact_elementary(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&, force: bool) -> i64 {
    let drop = dec.cursor_offset();
    guard drop > 0 else { return 0; }
    if !force && drop < STREAM_PIPELINE_COMPACT_MIN && p.raw_buf.len < (p.raw_buf.cap >> 1) {
        return 0;
    }
    if dec.rebase_input(drop) {
        pipeline_shift_prefix(p, drop);
        return drop;
    }
    return 0;
}

// Forces immediate compaction of all safely consumed bytes inside `p.raw_buf` and rebases cursors.
fn compact(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&) -> i64 {
    match p.container {
        Elementary => { return pipeline_compact_elementary(p, dec, true); },
        Mp4 => {
            let before = p.raw_buf.len;
            pipeline_compact_mp4_fragment(p, true);
            return before - p.raw_buf.len;
        },
        Webm => {
            let before = p.raw_buf.len;
            pipeline_compact_webm(p, true);
            return before - p.raw_buf.len;
        },
        Unprobed => { return 0; },
    }
}

fn pipeline_mp4_frag_needs_more(src: const u8[:], start_pos: i64) -> bool {
    var pos = if start_pos >= 0 { start_pos } else { 0 };
    while pos < src.len {
        if pos + 8 > src.len {
            return true;
        }
        let s0: i64 = src[pos];
        let s1: i64 = src[pos + 1];
        let s2: i64 = src[pos + 2];
        let s3: i64 = src[pos + 3];
        var sz: i64 = (s0 << 24) | (s1 << 16) | (s2 << 8) | s3;
        if sz == 1 {
            if pos + 16 > src.len {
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
        if pos + sz > src.len {
            return true;
        }
        let is_moof = src[pos + 4] == 'm' && src[pos + 5] == 'o' && src[pos + 6] == 'o' && src[pos + 7] == 'f';
        if is_moof {
            let nxt = pos + sz;
            if nxt + 8 > src.len {
                return true;
            }
            let nsz = ((src[nxt] as i64) << 24) | ((src[nxt + 1] as i64) << 16)
                | ((src[nxt + 2] as i64) << 8) | src[nxt + 3];
            if nsz >= 8 && nxt + nsz > src.len {
                return true;
            }
            return false;
        }
        pos += sz;
    }
    return true;
}

fn pipeline_step_mp4(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult {
    loop {
        let saved_cur = p.mp4_cur;
        let sample, st = p.mp4_cur.next(p.raw_buf[..]);
        if st == Mp4Status.NeedMore {
            if p.eos {
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
            }
            pipeline_compact_mp4_fragment(p, true);
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
        }
        if st == Mp4Status.Invalid && !p.eos && p.mp4_cur.kind == Mp4CursorKind.Fragment
            && pipeline_mp4_frag_needs_more(p.raw_buf[..], p.mp4_cur.moof_scan_pos) {
            pipeline_compact_mp4_fragment(p, true);
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
        }
        if st == Mp4Status.End {
            if !p.eos && p.mp4_cur.kind == Mp4CursorKind.Fragment {
                p.mp4_cur.done = false;
                pipeline_compact_mp4_fragment(p, true);
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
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

        let pkt = sample.slice(p.raw_buf[..]);
        let res = dec.decode_raw_packet(pkt, out_pcm);
        if !res.err.ok() {
            if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
                p.mp4_cur = saved_cur;
            }
            return res;
        }
        pipeline_compact_mp4_fragment(p, false);
        if res.frames_written > 0 || p.eos {
            return res;
        }
    }
}

fn pipeline_step_webm(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult {
    loop {
        let saved_cur = p.webm_cur;
        let sample, st = p.webm_cur.next(p.raw_buf[..]);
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
            return kometa_codec::DecodeResult {
                bytes_consumed: 0,
                frames_written: 0,
                err:            kometa_codec::CodecError.None,
            };
        }
        if !st.ok() {
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream };
        }

        let pkt = sample.slice(p.raw_buf[..]);
        var res = dec.decode_raw_packet(pkt, out_pcm);
        if !res.err.ok() {
            if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
                p.webm_cur = saved_cur;
            }
            return res;
        }

        if sample.discard_padding_ns > 0 && res.frames_written > 0 && dec.stream_info.sample_rate > 0 {
            let sr_u64:   u64 = dec.stream_info.sample_rate;
            let pad_ns:   u64 = sample.discard_padding_ns as! u64;
            let drop_u64: u64 = (pad_ns * sr_u64) / 1_000_000_000;
            let drop_i:   i64 = drop_u64 as! i64;
            if drop_i > 0 {
                res.frames_written = if drop_i < res.frames_written { res.frames_written - drop_i } else { 0 };
            }
        }

        pipeline_compact_webm(p, false);
        if res.frames_written > 0 || p.eos {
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
fn decode_step(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult {
    if p.container == StreamContainerKind.Unprobed {
        if p.raw_buf.len == 0 {
            if p.eos {
                return kometa_codec::DecodeResult { err: kometa_codec::CodecError.InvalidHeader };
            }
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
        }
        if !p.eos && p.raw_buf.len < 12 && p.cfg.input_mode == StreamInputMode.Auto {
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.NeedMoreInput };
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
                p.container = StreamContainerKind.Elementary;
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
        Unprobed => {
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.InvalidHeader };
        },
    }
}

// Seeks non-discarded buffered audio/container streams in `p` to `target_ms` milliseconds.
// Returns `NeedMoreInput` if prefix bytes required for seeking were already compacted away.
fn seek_to_ms(p: AudioStreamPipeline&, dec: kometa_codec::AudioDecoder&, target_ms: u64) -> kometa_codec::CodecError {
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
            guard webm_seek_time_ns(p.webm_cur, p.raw_buf[..], p.webm_info, target_ns) else {
                return kometa_codec::CodecError.NeedMoreInput;
            }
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

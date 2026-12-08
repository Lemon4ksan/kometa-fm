// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Sans-IO chunked random-access file probe, duration resolver,
// seek planner, and sliding-window PCM decoder across WAV, FLAC, MP3, ADTS AAC,
// Ogg (Opus/Vorbis/FLAC), MP4/M4A (including `moov`-after-`mdat`), and WebM/MKA.
// Zero OS calls, zero sockets, zero heap allocations, zero extra data stacks.
namespace kometa;

import std;
import media.id3v2;
import media.mp4;
import media.webm;
import codec.types;
import codec.wav;
import codec.flac;
import codec.mp3;
import codec.aac;
import codec.ogg_packet;
import codec.decoder;

const DECK_SOURCE_META_CAP:    i64 = 524288;
const DECK_SOURCE_IO_CAP:      i64 = 131072;
const DECK_SOURCE_PROBE_WIN:   i64 = 65536;
const DECK_SOURCE_BISECT_WIN:  i64 = 65536;
const DECK_SOURCE_BISECT_STOP: i64 = 32768;
const DECK_SOURCE_MP3_PREROLL: i64 = 4096;

// Byte-range read request emitted by `DeckSource` for an external random-access file/mmap reader.
struct ReadNeed {
    offset:    i64  = 0,
    min_bytes: i64  = 0,
    max_bytes: i64  = 0,
    required:  bool = false,
}

// Lifecycle status returned by `DeckSource.feed_read`, `DeckSource.step`, and `DeckSource.seek_to_*`.
enum DeckSourceStatus {
    NeedRead,
    Ready,
    PcmFrame,
    Eos,
    Error,
}

// Resolved container/codec track summary for a local random-access audio file.
struct DeckTrackInfo {
    format:          kometa_codec::AudioFormat = kometa_codec::AudioFormat.Unknown,
    sample_rate:     u32                       = 0,
    channels:        u8                        = 0,
    bits_per_sample: u8                        = 0,
    total_frames:    u64                       = 0,
    duration_ms:     u64                       = 0,
    file_size:       i64                       = 0,
    seekable:        bool                      = false,
}

enum DeckBackendKind {
    None,
    Wav,
    Flac,
    Mp3,
    Ogg,
    AacAdts,
    Mp4,
    Webm,
}

enum DeckPhase {
    Uninit,
    ProbeId3Skip,
    ProbeHead,
    ProbeWavWalk,
    ProbeFlacWalk,
    ProbeFlacPayload,
    ProbeMp4Scan,
    ProbeMp4LoadMoov,
    ProbeOggTail,
    ProbeWebmCues,
    SeekFlacBisect,
    SeekFlacFinish,
    SeekOggBisect,
    SeekOggFinish,
    SeekMp3Preroll,
    SeekWebmScan,
    Streaming,
    Eos,
    Failed,
}

// Zero-allocation chunked file source & seek engine driven by caller `ReadNeed` fulfillment.
root struct DeckSource {
    file_size:      i64             = 0,
    downmix_stereo: bool            = false,
    backend:        DeckBackendKind = DeckBackendKind.None,
    phase:          DeckPhase       = DeckPhase.Uninit,
    track_info:     DeckTrackInfo   = DeckTrackInfo { .. },
    need_req:       ReadNeed        = ReadNeed { .. },
    ready:          bool            = false,
    current_frame:  u64             = 0,

    meta_buf:     u8[..DECK_SOURCE_META_CAP] = [],
    io_buf:       u8[..DECK_SOURCE_IO_CAP]   = [],
    io_win_start: i64                        = 0,
    io_cursor:    i64                        = 0,
    pending_seek: bool                       = false,

    id3_skip_off:     i64 = 0,
    audio_data_start: i64 = 0,
    audio_data_end:   i64 = 0,

    wav_hdr:      kometa_codec::WavHeader = kometa_codec::WavHeader { .. },
    wav_have_fmt: bool                    = false,
    wav_scan_pos: i64                     = 0,

    flac_scan_pos:   i64  = 0,
    flac_block_type: u8   = 0,
    flac_block_len:  i64  = 0,
    flac_block_last: bool = false,
    flac_got_si:     bool = false,
    flac_got_st:     bool = false,

    mp3_hdr:         kometa_codec::Mp3Header     = kometa_codec::Mp3Header { .. },
    mp3_xing:        kometa_codec::Mp3XingInfo   = kometa_codec::Mp3XingInfo { .. },
    mp3_seek_target: i64                         = 0,
    aac_hdr:         kometa_codec::AacAdtsHeader = kometa_codec::AacAdtsHeader { .. },

    ogg_pre_skip:   u64  = 0,
    ogg_serial:     u32  = 0,
    ogg_has_serial: bool = false,
    ogg_tail_from:  i64  = 0,

    mp4_info:     Mp4ContainerInfo = Mp4ContainerInfo { .. },
    mp4_cur:      Mp4SampleCursor  = Mp4SampleCursor { .. },
    mp4_scan_pos: i64              = 0,
    mp4_moov_off: i64              = 0,
    mp4_moov_sz:  i64              = 0,

    webm_info:         WebmContainerInfo = WebmContainerInfo { .. },
    webm_cur:          WebmClusterCursor = WebmClusterCursor { .. },
    webm_cues_in_meta: WebmSpan          = WebmSpan { .. },
    webm_cues_from:    i64               = 0,
    webm_cues_elem_sz: i64               = 0,
    webm_scan_pos:     i64               = 0,
    webm_scan_best:    i64               = -1,
    webm_target_ns:    u64               = 0,

    bisect_lo:           i64 = 0,
    bisect_hi:           i64 = 0,
    bisect_best_off:     i64 = 0,
    bisect_best_sample:  u64 = 0,
    bisect_target:       u64 = 0,
    bisect_win_off:      i64 = 0,
    bisect_win_expected: i64 = 0,
}

inline fn deck_u64_frames_to_ms(frames: u64, sr: u32) -> u64 {
    guard sr > 0 && frames > 0 else { return 0; }
    let sr_u64: u64 = sr;
    let sec = frames / sr_u64;
    let rem = frames % sr_u64;
    return sec * 1000 + (rem * 1000) / sr_u64;
}

inline fn deck_ms_to_frames(ms: u64, sr: u32) -> u64 {
    guard sr > 0 else { return 0; }
    let sr_u64:  u64 = sr;
    let max_u64: u64 = 0xFFFF_FFFF_FFFF_FFFF;
    if ms <= max_u64 / sr_u64 {
        return (ms * sr_u64) / 1000;
    }
    let whole = ms / 1000;
    let rem = ms % 1000;
    let hi = if whole <= max_u64 / sr_u64 { whole * sr_u64 } else { max_u64 };
    let tail = (rem * sr_u64) / 1000;
    return if tail <= max_u64 - hi { hi + tail } else { max_u64 };
}

fn deck_read_be_u32(src: const u8[:], off: i64) -> u32 {
    let b0: u32 = src[off];
    let b1: u32 = src[off + 1];
    let b2: u32 = src[off + 2];
    let b3: u32 = src[off + 3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

fn deck_read_le_u32(src: const u8[:], off: i64) -> u32 {
    let b0: u32 = src[off];
    let b1: u32 = src[off + 1];
    let b2: u32 = src[off + 2];
    let b3: u32 = src[off + 3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

inline fn deck_set_need(ds: DeckSource&, offset: i64, min_b: i64, max_b: i64) -> DeckSourceStatus {
    if offset < 0 || offset >= ds.file_size {
        ds.phase = DeckPhase.Failed;
        ds.need_req = ReadNeed { .. };
        return DeckSourceStatus.Error;
    }
    let avail = ds.file_size - offset;
    let clamped_max = clamp(max_b, 1, avail);
    let clamped_min = clamp(min_b, 1, clamped_max);
    ds.need_req = ReadNeed {
        offset:    offset,
        min_bytes: clamped_min,
        max_bytes: clamped_max,
        required:  true,
    };
    return DeckSourceStatus.NeedRead;
}

inline fn deck_mark_ready(ds: DeckSource&) -> DeckSourceStatus {
    ds.phase = DeckPhase.Streaming;
    ds.ready = true;
    ds.need_req = ReadNeed { .. };
    return DeckSourceStatus.Ready;
}

inline fn deck_mark_failed(ds: DeckSource&) -> DeckSourceStatus {
    ds.phase = DeckPhase.Failed;
    ds.need_req = ReadNeed { .. };
    return DeckSourceStatus.Error;
}

// Initializes `ds` for chunked random-access probing and decoding over a file of `file_size` bytes.
//
// Example:
//   ds.reset(file_len, false);
//   let nd = ds.need();
fn reset(ds: DeckSource&, file_size: i64, downmix_stereo: bool = false) {
    ds.file_size = file_size;
    ds.downmix_stereo = downmix_stereo;
    ds.backend = DeckBackendKind.None;
    ds.phase = if file_size > 0 { DeckPhase.ProbeId3Skip } else { DeckPhase.Failed };
    ds.track_info = DeckTrackInfo { file_size: file_size, .. };
    ds.need_req = ReadNeed { .. };
    ds.ready = false;
    ds.current_frame = 0;

    ds.meta_buf.clear();
    ds.io_buf.clear();
    ds.io_win_start = 0;
    ds.io_cursor = 0;
    ds.pending_seek = false;

    ds.id3_skip_off = 0;
    ds.audio_data_start = 0;
    ds.audio_data_end = file_size;

    ds.wav_hdr = kometa_codec::WavHeader { .. };
    ds.wav_have_fmt = false;
    ds.wav_scan_pos = 0;

    ds.flac_scan_pos = 0;
    ds.flac_block_type = 0;
    ds.flac_block_len = 0;
    ds.flac_block_last = false;
    ds.flac_got_si = false;
    ds.flac_got_st = false;

    ds.mp3_hdr = kometa_codec::Mp3Header { .. };
    ds.mp3_xing = kometa_codec::Mp3XingInfo { .. };
    ds.mp3_seek_target = 0;
    ds.aac_hdr = kometa_codec::AacAdtsHeader { .. };

    ds.ogg_pre_skip = 0;
    ds.ogg_serial = 0;
    ds.ogg_has_serial = false;
    ds.ogg_tail_from = 0;

    ds.mp4_info = Mp4ContainerInfo { .. };
    ds.mp4_cur = Mp4SampleCursor { .. };
    ds.mp4_scan_pos = 0;
    ds.mp4_moov_off = 0;
    ds.mp4_moov_sz = 0;

    ds.webm_info = WebmContainerInfo { .. };
    ds.webm_cur = WebmClusterCursor { .. };
    ds.webm_cues_in_meta = WebmSpan { .. };
    ds.webm_cues_from = 0;
    ds.webm_cues_elem_sz = 0;
    ds.webm_scan_pos = 0;
    ds.webm_scan_best = -1;
    ds.webm_target_ns = 0;

    ds.bisect_lo = 0;
    ds.bisect_hi = 0;
    ds.bisect_best_off = 0;
    ds.bisect_best_sample = 0;
    ds.bisect_target = 0;
    ds.bisect_win_off = 0;
    ds.bisect_win_expected = 0;

    if file_size > 0 {
        let _ = deck_set_need(ds, 0, min(12, file_size), min(DECK_SOURCE_PROBE_WIN, file_size));
    }
}

// Returns the active `ReadNeed` byte range when status is `DeckSourceStatus.NeedRead`.
fn need(ds: const DeckSource&) -> ReadNeed {
    return ds.need_req;
}

// Returns probed container/codec track info (`format != Unknown` once `Ready`).
fn info(ds: const DeckSource&) -> DeckTrackInfo {
    return ds.track_info;
}

// Returns the current 0-based output PCM frame position.
fn position_frames(ds: const DeckSource&, dec: const kometa_codec::AudioDecoder&) -> u64 {
    guard ds.ready && dec.is_ready() else { return 0; }
    return ds.current_frame;
}

// Returns the current playhead timestamp in milliseconds.
fn position_ms(ds: const DeckSource&, dec: const kometa_codec::AudioDecoder&) -> u64 {
    guard ds.ready && dec.is_ready() else { return 0; }
    return deck_u64_frames_to_ms(ds.current_frame, ds.track_info.sample_rate);
}

// ---- Probe implementations -------------------------------------------------

fn deck_append_io_window(ds: DeckSource&, file_offset: i64, data: const u8[:]) -> bool {
    if data.len == 0 {
        return true;
    }
    if ds.io_buf.len > 0 && file_offset == ds.io_win_start + ds.io_buf.len {
        let space = DECK_SOURCE_IO_CAP - ds.io_buf.len;
        let copy_n = min(space, data.len);
        guard copy_n > 0 else { return false; }
        ds.io_buf.append(data[..copy_n]);
        return true;
    }
    ds.io_buf.clear();
    ds.io_win_start = file_offset;
    ds.io_cursor = 0;
    let copy_n = min(DECK_SOURCE_IO_CAP, data.len);
    ds.io_buf.append(data[..copy_n]);
    return true;
}

fn deck_probe_wav_chunk(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    loop {
        if ds.io_cursor + 8 > ds.io_buf.len {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_failed(ds);
            }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            ds.wav_scan_pos = ds.io_win_start;
            let rem_need = 8 - ds.io_buf.len;
            return deck_set_need(ds, win_end, rem_need, min(DECK_SOURCE_PROBE_WIN, ds.file_size - win_end));
        }

        let buf = ds.io_buf[ds.io_cursor..];
        let tag0 = buf[0]; let tag1 = buf[1]; let tag2 = buf[2]; let tag3 = buf[3];
        let chunk_sz: i64 = deck_read_le_u32(buf, 4);
        let pad_byte: i64 = chunk_sz & 1;

        if tag0 == 'f' && tag1 == 'm' && tag2 == 't' && tag3 == ' ' {
            if 8 + chunk_sz > buf.len {
                if ds.io_win_start + ds.io_cursor + 8 + chunk_sz > ds.file_size {
                    return deck_mark_failed(ds);
                }
                let next_pos = ds.io_win_start + ds.io_cursor;
                ds.io_buf.clear();
                ds.io_cursor = 0;
                ds.wav_scan_pos = next_pos;
                return deck_set_need(ds, next_pos, 8 + chunk_sz, max(DECK_SOURCE_PROBE_WIN, 8 + chunk_sz));
            }
            // Reuse `wav_parse_header` semantics on minimal synthetic [RIFF..WAVE + fmt + data(0)] view?
            // Build tiny [RIFF..WAVE + fmt_chunk + empty data] in 128-byte buffer cleanly!
            guard chunk_sz <= 64 else { return deck_mark_failed(ds); }
            var tmp: u8[..128] = [];
            tmp.append("RIFF");
            tmp.push(0); tmp.push(0); tmp.push(0); tmp.push(0);
            tmp.append("WAVE");
            tmp.append(buf[..8 + chunk_sz]);
            tmp.append("data");
            tmp.push(0); tmp.push(0); tmp.push(0); tmp.push(0);
            let hdr, herr = kometa_codec::wav_parse_header(tmp[..]);
            guard herr.ok() else { return deck_mark_failed(ds); }
            ds.wav_hdr = hdr;
            ds.wav_have_fmt = true;
            ds.io_cursor += 8 + chunk_sz + pad_byte;
            continue;
        }

        if tag0 == 'd' && tag1 == 'a' && tag2 == 't' && tag3 == 'a' {
            guard ds.wav_have_fmt else { return deck_mark_failed(ds); }
            let data_off = ds.io_win_start + ds.io_cursor + 8;
            let max_avail = if data_off <= ds.file_size { ds.file_size - data_off } else { 0 };
            let eff_sz: i64 = if chunk_sz > 0 && chunk_sz <= max_avail { chunk_sz } else { max_avail };
            ds.wav_hdr.data_offset = data_off;
            ds.wav_hdr.data_size = eff_sz as! u64;
            let ba: u64 = ds.wav_hdr.block_align;
            ds.wav_hdr.info.total_frames = if ba > 0 { (eff_sz as! u64) / ba } else { 0 };

            // Keep any PCM bytes already loaded after "data" inside `io_buf`!
            let shift = ds.io_cursor + 8;
            let rem = ds.io_buf.len - shift;
            for i in rem {
                ds.io_buf[i] = ds.io_buf[shift + i];
            }
            ds.io_buf.resize(rem);
            ds.io_win_start = data_off;
            ds.io_cursor = 0;

            ds.audio_data_start = data_off;
            ds.audio_data_end = data_off + eff_sz;

            dec.reset();
            if ds.downmix_stereo {
                dec.set_downmix_stereo(true);
            }
            dec.format = kometa_codec::AudioFormat.Wav;
            dec.wav = kometa_codec::WavDecoder {
                header:      ds.wav_hdr,
                bytes_read:  0,
                initialized: true,
            };
            dec.stream_info = ds.wav_hdr.info;
            if ds.downmix_stereo && ds.wav_hdr.info.channels > 2 {
                dec.stream_info.channels = 2;
            }
            dec.raw_channels = ds.wav_hdr.info.channels;
            dec.raw_mode = false;
            dec.src_pos = 0;
            dec.data_start_pos = 0;
            dec.ready = true;

            ds.backend = DeckBackendKind.Wav;
            ds.track_info = DeckTrackInfo {
                format:          kometa_codec::AudioFormat.Wav,
                sample_rate:     dec.stream_info.sample_rate,
                channels:        dec.stream_info.channels,
                bits_per_sample: dec.stream_info.bits_per_sample,
                total_frames:    ds.wav_hdr.info.total_frames,
                duration_ms:     deck_u64_frames_to_ms(ds.wav_hdr.info.total_frames, dec.stream_info.sample_rate),
                file_size:       ds.file_size,
                seekable:        ds.wav_hdr.block_align > 0 && dec.stream_info.sample_rate > 0,
            };
            return deck_mark_ready(ds);
        }

        // Skip JUNK/bext/LIST/id3 chunks cleanly — jump via ReadNeed if chunk crosses `io_buf`.
        let skip = 8 + chunk_sz + pad_byte;
        guard skip >= 8 else { return deck_mark_failed(ds); }
        if ds.io_cursor + skip <= ds.io_buf.len {
            ds.io_cursor += skip;
            continue;
        }
        let next_pos = ds.io_win_start + ds.io_cursor + skip;
        guard next_pos < ds.file_size else { return deck_mark_failed(ds); }
        ds.io_buf.clear();
        ds.io_cursor = 0;
        ds.wav_scan_pos = next_pos;
        return deck_set_need(ds, next_pos, 8, DECK_SOURCE_PROBE_WIN);
    }
}

fn deck_finish_flac_init(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    guard ds.flac_got_si else { return deck_mark_failed(ds); }
    let si = dec.flac.stream_info;

    dec.format = kometa_codec::AudioFormat.Flac;
    dec.raw_mode = true;
    dec.stream_info = si.to_audio_info();
    dec.raw_channels = si.channels;
    if ds.downmix_stereo && si.channels > 2 {
        dec.stream_info.channels = 2;
    }
    dec.ready = true;

    ds.backend = DeckBackendKind.Flac;
    ds.audio_data_start = ds.flac_scan_pos;
    ds.audio_data_end = ds.file_size;
    ds.io_buf.clear();
    ds.io_win_start = ds.audio_data_start;
    ds.io_cursor = 0;

    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.Flac,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: si.bits_per_sample,
        total_frames:    si.total_samples,
        duration_ms:     deck_u64_frames_to_ms(si.total_samples, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        dec.stream_info.sample_rate > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_probe_flac_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    var cur_off = file_offset;
    var cur_data = data;

    if ds.phase == DeckPhase.ProbeFlacPayload {
        if cur_off != ds.flac_scan_pos + ds.meta_buf.len {
            return deck_mark_failed(ds);
        }
        let need_more = ds.flac_block_len - ds.meta_buf.len;
        let copy_n = min(need_more, cur_data.len);
        ds.meta_buf.append(cur_data[..copy_n]);
        if ds.meta_buf.len < ds.flac_block_len {
            let rem = ds.flac_block_len - ds.meta_buf.len;
            return deck_set_need(ds, ds.flac_scan_pos + ds.meta_buf.len, 1, rem);
        }

        if ds.flac_block_type == kometa_codec::FLAC_META_STREAMINFO {
            guard ds.flac_block_len == 34 else { return deck_mark_failed(ds); }
            if ds.downmix_stereo {
                dec.set_downmix_stereo(true);
            }
            let err = dec.init_raw_flac(ds.meta_buf[..34]);
            guard err.ok() else { return deck_mark_failed(ds); }
            ds.flac_got_si = true;
        } else if ds.flac_block_type == kometa_codec::FLAC_META_SEEKTABLE {
            let st_err = kometa_codec::flac_parse_seektable(dec.flac, ds.meta_buf[..]);
            guard st_err.ok() else { return deck_mark_failed(ds); }
            ds.flac_got_st = true;
        }

        ds.meta_buf.clear();
        ds.flac_scan_pos += ds.flac_block_len;
        if ds.flac_block_last {
            return deck_finish_flac_init(ds, dec);
        }
        ds.phase = DeckPhase.ProbeFlacWalk;
        ds.io_buf.clear();
        ds.io_win_start = ds.flac_scan_pos;
        ds.io_cursor = 0;
        if copy_n >= cur_data.len {
            return deck_set_need(ds, ds.flac_scan_pos, 4, DECK_SOURCE_PROBE_WIN);
        }
        cur_off = ds.flac_scan_pos;
        cur_data = cur_data[copy_n..];
    }

    guard deck_append_io_window(ds, cur_off, cur_data) else { return deck_mark_failed(ds); }
    loop {
        if ds.io_cursor + 4 > ds.io_buf.len {
            let win_end = ds.io_win_start + ds.io_buf.len;
            guard win_end < ds.file_size else { return deck_mark_failed(ds); }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            ds.flac_scan_pos = ds.io_win_start;
            let rem_need = 4 - ds.io_buf.len;
            return deck_set_need(ds, win_end, rem_need, min(DECK_SOURCE_PROBE_WIN, ds.file_size - win_end));
        }

        let hdr0 = ds.io_buf[ds.io_cursor];
        let is_last = (hdr0 & 0x80) != 0;
        let btype: u8 = hdr0 & 0x7F;
        guard btype != kometa_codec::FLAC_META_INVALID else { return deck_mark_failed(ds); }
        let b1:      i64 = ds.io_buf[ds.io_cursor + 1];
        let b2:      i64 = ds.io_buf[ds.io_cursor + 2];
        let b3:      i64 = ds.io_buf[ds.io_cursor + 3];
        let blk_len: i64 = (b1 << 16) | (b2 << 8) | b3;
        ds.io_cursor += 4;
        let blk_off = ds.io_win_start + ds.io_cursor;

        let want_parse = btype == kometa_codec::FLAC_META_STREAMINFO || btype == kometa_codec::FLAC_META_SEEKTABLE;
        if want_parse {
            guard blk_len <= DECK_SOURCE_META_CAP else { return deck_mark_failed(ds); }
            if ds.io_cursor + blk_len <= ds.io_buf.len {
                let blk = ds.io_buf[ds.io_cursor..ds.io_cursor + blk_len];
                if btype == kometa_codec::FLAC_META_STREAMINFO {
                    guard blk_len == 34 else { return deck_mark_failed(ds); }
                    if ds.downmix_stereo {
                        dec.set_downmix_stereo(true);
                    }
                    let err = dec.init_raw_flac(blk);
                    guard err.ok() else { return deck_mark_failed(ds); }
                    ds.flac_got_si = true;
                } else {
                    let st_err = kometa_codec::flac_parse_seektable(dec.flac, blk);
                    guard st_err.ok() else { return deck_mark_failed(ds); }
                    ds.flac_got_st = true;
                }
                ds.io_cursor += blk_len;
                ds.flac_scan_pos = blk_off + blk_len;
                if is_last {
                    return deck_finish_flac_init(ds, dec);
                }
                continue;
            }
            ds.flac_block_type = btype;
            ds.flac_block_len = blk_len;
            ds.flac_block_last = is_last;
            ds.flac_scan_pos = blk_off;
            ds.meta_buf.clear();
            let avail = ds.io_buf.len - ds.io_cursor;
            if avail > 0 {
                ds.meta_buf.append(ds.io_buf[ds.io_cursor..]);
            }
            ds.io_buf.clear();
            ds.io_cursor = 0;
            ds.phase = DeckPhase.ProbeFlacPayload;
            let rem = blk_len - ds.meta_buf.len;
            return deck_set_need(ds, blk_off + ds.meta_buf.len, 1, rem);
        }

        if ds.io_cursor + blk_len <= ds.io_buf.len {
            ds.io_cursor += blk_len;
            ds.flac_scan_pos = blk_off + blk_len;
            if is_last {
                return deck_finish_flac_init(ds, dec);
            }
            continue;
        }
        ds.flac_scan_pos = blk_off + blk_len;
        ds.io_buf.clear();
        ds.io_cursor = 0;
        guard ds.flac_scan_pos <= ds.file_size else { return deck_mark_failed(ds); }
        if is_last {
            return deck_finish_flac_init(ds, dec);
        }
        return deck_set_need(ds, ds.flac_scan_pos, 4, DECK_SOURCE_PROBE_WIN);
    }
}

fn deck_finish_mp4_init(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    let info, st = mp4_parse(ds.meta_buf[..]);
    guard st.ok() && info.audio.found else { return deck_mark_failed(ds); }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }

    var err = kometa_codec::CodecError.UnsupportedFormat;
    match info.audio.codec {
        Aac => { err = dec.init_raw_aac(info.audio.asc_bytes()); },
        Opus => { err = dec.init_raw_opus(info.audio.opus_head_bytes()); },
        Flac => { err = dec.init_raw_flac(info.audio.flac_streaminfo(ds.meta_buf[..])); },
        Mp3 => { err = dec.init_raw_mp3(info.audio.sample_rate, info.audio.channels); },
        Unknown => { return deck_mark_failed(ds); },
        // Fallback for Stage-1 Mp4AudioCodec variants (Alac/Ac3/Eac3/Pcm) wired in Stage-2.
        _ => { return deck_mark_failed(ds); },
    }
    guard err.ok() else { return deck_mark_failed(ds); }

    let cur, ok_cur = mp4_open_samples(ds.meta_buf[..], info);
    let is_frag = info.audio.is_fragmented || info.has_moof;
    if is_frag {
        ds.mp4_cur = Mp4SampleCursor {
            kind:           Mp4CursorKind.Fragment,
            track_id:       info.audio.track_id,
            timescale:      info.audio.timescale,
            trex_def_desc:  info.audio.trex_default_desc_idx,
            trex_def_dur:   info.audio.trex_default_duration,
            trex_def_size:  info.audio.trex_default_size,
            trex_def_flags: info.audio.trex_default_flags,
            ..
        };
        ds.io_win_start = ds.mp4_moov_off + ds.mp4_moov_sz;
    } else {
        guard ok_cur && cur.kind == Mp4CursorKind.Table else {
            return deck_mark_failed(ds);
        }
        ds.mp4_cur = cur;
        ds.io_win_start = 0;
    }

    ds.mp4_info = info;
    ds.backend = DeckBackendKind.Mp4;
    ds.io_buf.clear();
    ds.io_cursor = 0;

    let sr = if dec.stream_info.sample_rate > 0 { dec.stream_info.sample_rate } else { info.audio.sample_rate };
    let ts:      u64 = if info.audio.timescale > 0 { info.audio.timescale } else { info.movie_timescale };
    let raw_dur: u64 = if info.audio.duration > 0 { info.audio.duration } else { info.movie_duration };
    var tot_frames: u64 = 0;
    if ts > 0 && raw_dur > 0 && sr > 0 {
        let sr64: u64 = sr;
        tot_frames = if raw_dur <= 0xFFFF_FFFF_FFFF_FFFF / sr64 {
            (raw_dur * sr64) / ts
        } else {
            (raw_dur / ts) * sr64
        };
    }

    let out_fmt = if info.audio.codec == Mp4AudioCodec.Opus {
        kometa_codec::AudioFormat.OggOpus
    } else if info.audio.codec == Mp4AudioCodec.Flac {
        kometa_codec::AudioFormat.Flac
    } else if info.audio.codec == Mp4AudioCodec.Mp3 {
        kometa_codec::AudioFormat.Mp3
    } else {
        kometa_codec::AudioFormat.AacAdts
    };

    ds.track_info = DeckTrackInfo {
        format:          out_fmt,
        sample_rate:     sr,
        channels:        dec.stream_info.channels,
        bits_per_sample: 32,
        total_frames:    tot_frames,
        duration_ms:     deck_u64_frames_to_ms(tot_frames, sr),
        file_size:       ds.file_size,
        seekable:        !is_frag && ts > 0 && sr > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_probe_mp4_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    if ds.phase == DeckPhase.ProbeMp4LoadMoov {
        guard file_offset == ds.mp4_moov_off + ds.meta_buf.len else {
            return deck_mark_failed(ds);
        }
        let need_n = ds.mp4_moov_sz - ds.meta_buf.len;
        let take = min(need_n, data.len);
        ds.meta_buf.append(data[..take]);
        if ds.meta_buf.len < ds.mp4_moov_sz {
            return deck_set_need(ds, ds.mp4_moov_off + ds.meta_buf.len, 1, ds.mp4_moov_sz - ds.meta_buf.len);
        }
        return deck_finish_mp4_init(ds, dec);
    }

    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    loop {
        if ds.io_cursor + 8 > ds.io_buf.len {
            let win_end = ds.io_win_start + ds.io_buf.len;
            guard win_end < ds.file_size else { return deck_mark_failed(ds); }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            ds.mp4_scan_pos = ds.io_win_start;
            return deck_set_need(ds, win_end, min(16 - ds.io_buf.len, ds.file_size - win_end), min(DECK_SOURCE_PROBE_WIN, ds.file_size - win_end));
        }
        let box, box_sz_raw, is_eof_sized, st = mp4_peek_box_header(ds.io_buf[..], ds.io_cursor, ds.io_buf.len, true);
        if st == Mp4Status.NeedMore {
            let win_end = ds.io_win_start + ds.io_buf.len;
            guard win_end < ds.file_size else { return deck_mark_failed(ds); }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            ds.mp4_scan_pos = ds.io_win_start;
            return deck_set_need(ds, win_end, min(16 - ds.io_buf.len, ds.file_size - win_end), min(DECK_SOURCE_PROBE_WIN, ds.file_size - win_end));
        }
        guard st.ok() else { return deck_mark_failed(ds); }

        let cur_file_off = ds.io_win_start + box.offset;
        let max_box_avail = ds.file_size - cur_file_off;
        let box_sz = if is_eof_sized { max_box_avail } else { box_sz_raw };
        guard box_sz >= 8 && box_sz <= max_box_avail else {
            return deck_mark_failed(ds);
        }

        if box.box_type == MP4_BOX_MOOV {
            guard box_sz <= DECK_SOURCE_META_CAP else { return deck_mark_failed(ds); }
            ds.mp4_moov_off = cur_file_off;
            ds.mp4_moov_sz = box_sz;
            let in_end = min(box.offset + box_sz, ds.io_buf.len);
            ds.meta_buf.clear();
            ds.meta_buf.append(ds.io_buf[box.offset..in_end]);
            ds.io_buf.clear();
            ds.io_cursor = 0;
            if ds.meta_buf.len == box_sz {
                return deck_finish_mp4_init(ds, dec);
            }
            ds.phase = DeckPhase.ProbeMp4LoadMoov;
            return deck_set_need(ds, cur_file_off + ds.meta_buf.len, 1, box_sz - ds.meta_buf.len);
        }

        if box.offset + box_sz <= ds.io_buf.len {
            ds.io_cursor = box.offset + box_sz;
            continue;
        }
        let next_pos = cur_file_off + box_sz;
        guard next_pos < ds.file_size else { return deck_mark_failed(ds); }
        ds.io_buf.clear();
        ds.io_cursor = 0;
        ds.mp4_scan_pos = next_pos;
        return deck_set_need(ds, next_pos, min(16, ds.file_size - next_pos), DECK_SOURCE_PROBE_WIN);
    }
}

fn deck_ogg_scan_last_granule(buf: const u8[:], serial: u32, has_serial: bool) -> u64, bool {
    var pos:    i64 = 0;
    var best_g: u64 = 0;
    var found = false;
    while pos < buf.len {
        let off, p_len, _fl, gran, ok = kometa_codec::ogg_scan_next_page(
            buf, pos, buf.len, serial, has_serial, true,
        );
        if !ok {
            break;
        }
        if gran != kometa_codec::OGG_PKT_UNSET_GRAN {
            best_g = gran;
            found = true;
        }
        pos = off + p_len;
    }
    return best_g, found;
}

fn deck_ogg_reader_reset_at_window(r: kometa_codec::OggPacketReader&, byte_pos: i64) {
    r.byte_pos = byte_pos;
    r.page_off = 0;
    r.page_hdr_len = 0;
    r.page_total_len = 0;
    r.page_seg_count = 0;
    r.page_seg_idx = 0;
    r.page_body_pos = 0;
    r.page_flags = 0;
    r.page_granule = 0;
    r.page_serial = 0;
    r.have_page = false;
    r.data_start_pos = 0;
}

fn deck_ogg_set_decoder_window(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, win_off: i64, byte_pos: i64) {
    dec.src_pos = 0;
    dec.data_start_pos = 0;
    dec.rebased_bytes = 0;
    ds.io_win_start = win_off;
    ds.io_cursor = 0;
    match dec.format {
        OggOpus => { deck_ogg_reader_reset_at_window(dec.opus.ogg, byte_pos); },
        OggVorbis => { deck_ogg_reader_reset_at_window(dec.vorbis.ogg, byte_pos); },
        OggFlac => { deck_ogg_reader_reset_at_window(dec.ogg_flac.ogg, byte_pos); },
        _ => {},
    }
}

fn deck_finish_ogg_init(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, last_gran: u64, has_gran: bool) -> DeckSourceStatus {
    var total_frames: u64 = 0;
    if has_gran {
        total_frames = if last_gran > ds.ogg_pre_skip { last_gran - ds.ogg_pre_skip } else { 0 };
    }
    ds.backend = DeckBackendKind.Ogg;
    ds.io_buf.clear();
    deck_ogg_set_decoder_window(ds, dec, ds.audio_data_start, 0);
    ds.track_info = DeckTrackInfo {
        format:          dec.format,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: dec.stream_info.bits_per_sample,
        total_frames:    total_frames,
        duration_ms:     deck_u64_frames_to_ms(total_frames, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        dec.stream_info.sample_rate > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_probe_ogg_tail_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let have_end = ds.io_win_start + ds.io_buf.len;
    if have_end < ds.file_size {
        return deck_set_need(ds, have_end, 1, ds.file_size - have_end);
    }
    let gran, ok_g = deck_ogg_scan_last_granule(ds.io_buf[..], ds.ogg_serial, ds.ogg_has_serial);
    return deck_finish_ogg_init(ds, dec, gran, ok_g);
}

fn deck_init_ogg_from_meta(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    let err = dec.init(ds.meta_buf[..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        let next_off = ds.id3_skip_off + ds.meta_buf.len;
        if next_off < ds.file_size && ds.meta_buf.len < DECK_SOURCE_META_CAP {
            return deck_set_need(ds, next_off, 1, min(DECK_SOURCE_PROBE_WIN, DECK_SOURCE_META_CAP - ds.meta_buf.len));
        }
        return deck_mark_failed(ds);
    }
    guard err.ok() else { return deck_mark_failed(ds); }

    let hdr_end = dec.cursor_offset();
    ds.audio_data_start = ds.id3_skip_off + hdr_end;
    ds.audio_data_end = ds.file_size;
    ds.ogg_pre_skip = if dec.format == kometa_codec::AudioFormat.OggOpus {
        dec.opus.head.pre_skip
    } else {
        0
    };
    match dec.format {
        OggOpus => {
            ds.ogg_serial = dec.opus.ogg.stream_serial;
            ds.ogg_has_serial = dec.opus.ogg.has_stream_serial;
        },
        OggVorbis => {
            ds.ogg_serial = dec.vorbis.ogg.stream_serial;
            ds.ogg_has_serial = dec.vorbis.ogg.has_stream_serial;
        },
        OggFlac => {
            ds.ogg_serial = dec.ogg_flac.ogg.stream_serial;
            ds.ogg_has_serial = dec.ogg_flac.ogg.has_stream_serial;
        },
        _ => { return deck_mark_failed(ds); },
    }

    if ds.id3_skip_off + ds.meta_buf.len >= ds.file_size {
        let gran, ok_g = deck_ogg_scan_last_granule(ds.meta_buf[hdr_end..], ds.ogg_serial, ds.ogg_has_serial);
        return deck_finish_ogg_init(ds, dec, gran, ok_g);
    }
    let tail_from = max(ds.audio_data_start, ds.file_size - DECK_SOURCE_PROBE_WIN);
    ds.ogg_tail_from = tail_from;
    ds.io_buf.clear();
    ds.io_win_start = tail_from;
    ds.io_cursor = 0;
    ds.phase = DeckPhase.ProbeOggTail;
    return deck_set_need(ds, tail_from, 1, ds.file_size - tail_from);
}

fn deck_finish_webm_init(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    let first_cl = if ds.webm_info.first_cluster_offset >= 0 {
        ds.webm_info.first_cluster_offset
    } else {
        ds.webm_info.segment_data_start
    };
    ds.backend = DeckBackendKind.Webm;
    ds.audio_data_start = first_cl;
    ds.audio_data_end = ds.file_size;
    ds.io_buf.clear();
    ds.io_win_start = first_cl;
    ds.io_cursor = 0;

    ds.webm_cur = WebmClusterCursor {
        track_number:         ds.webm_info.audio.track_number,
        timecode_scale_ns:    ds.webm_info.timecode_scale_ns,
        default_duration_ns:  ds.webm_info.audio.default_duration_ns,
        duration_ns:          ds.webm_info.duration_ns,
        segment_data_start:   ds.webm_info.segment_data_start - first_cl,
        segment_end:          if ds.webm_info.segment_end >= 0 { ds.webm_info.segment_end - first_cl } else { -1 },
        segment_unknown_size: ds.webm_info.segment_unknown_size,
        scan_pos:             0,
        ..
    };

    let dur_ms = ds.webm_info.duration_ns / 1_000_000;
    let sr = dec.stream_info.sample_rate;
    let tot_frames = deck_ms_to_frames(dur_ms, sr);
    ds.track_info = DeckTrackInfo {
        format:          dec.format,
        sample_rate:     sr,
        channels:        dec.stream_info.channels,
        bits_per_sample: dec.stream_info.bits_per_sample,
        total_frames:    tot_frames,
        duration_ms:     dur_ms,
        file_size:       ds.file_size,
        seekable:        ds.webm_cues_in_meta.len() > 0 || sr > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_probe_webm_cues_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    let cur_end = ds.webm_cues_from + (ds.meta_buf.len - ds.webm_cues_in_meta.start);
    guard file_offset == cur_end else { return deck_mark_failed(ds); }
    let space = DECK_SOURCE_META_CAP - ds.meta_buf.len;
    let take = min(space, data.len);
    guard take > 0 else { return deck_mark_failed(ds); }
    ds.meta_buf.append(data[..take]);

    let elem, decl_end, st = webm_peek_element_header(ds.meta_buf[..], ds.webm_cues_in_meta.start, ds.meta_buf.len, 4, 8);
    if st == WebmStatus.NeedMore {
        let next_off = ds.webm_cues_from + (ds.meta_buf.len - ds.webm_cues_in_meta.start);
        if next_off < ds.file_size && ds.meta_buf.len < DECK_SOURCE_META_CAP {
            return deck_set_need(ds, next_off, 1, min(DECK_SOURCE_PROBE_WIN, DECK_SOURCE_META_CAP - ds.meta_buf.len));
        }
        return deck_finish_webm_init(ds, dec);
    }
    guard st.ok() && elem.id == WEBM_ID_CUES && !elem.is_unknown_size else {
        ds.webm_cues_in_meta = WebmSpan { .. };
        return deck_finish_webm_init(ds, dec);
    }
    if decl_end > ds.meta_buf.len {
        let need_rem = decl_end - ds.meta_buf.len;
        let next_off = ds.webm_cues_from + (ds.meta_buf.len - ds.webm_cues_in_meta.start);
        if need_rem > DECK_SOURCE_META_CAP - ds.meta_buf.len || next_off >= ds.file_size || need_rem > ds.file_size - next_off {
            ds.webm_cues_in_meta = WebmSpan { .. };
            return deck_finish_webm_init(ds, dec);
        }
        return deck_set_need(ds, next_off, 1, need_rem);
    }
    ds.webm_cues_in_meta.end = decl_end;
    return deck_finish_webm_init(ds, dec);
}

fn deck_init_webm_from_meta(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    let info, st = webm_parse(ds.meta_buf[..]);
    if st == WebmStatus.NeedMore {
        if ds.meta_buf.len < ds.file_size && ds.meta_buf.len < DECK_SOURCE_META_CAP {
            return deck_set_need(ds, ds.meta_buf.len, 1, min(DECK_SOURCE_PROBE_WIN, DECK_SOURCE_META_CAP - ds.meta_buf.len));
        }
        return deck_mark_failed(ds);
    }
    guard st.ok() && info.audio.found else { return deck_mark_failed(ds); }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    var init_err = kometa_codec::CodecError.UnsupportedFormat;
    match info.audio.codec {
        Opus => { init_err = dec.init_raw_opus(info.audio.codec_private_bytes(ds.meta_buf[..])); },
        Vorbis => {
            let cp = info.audio.codec_private_bytes(ds.meta_buf[..]);
            let p0, ok0 = vorbis_header_packet(cp, 0);
            let p1, ok1 = vorbis_header_packet(cp, 1);
            let p2, ok2 = vorbis_header_packet(cp, 2);
            guard ok0 && ok1 && ok2 else { return deck_mark_failed(ds); }
            init_err = dec.init_raw_vorbis(p0, p1, p2);
        },
        Flac => { init_err = dec.init_raw_flac(info.audio.flac_streaminfo_bytes(ds.meta_buf[..])); },
        Unknown => { return deck_mark_failed(ds); },
    }
    guard init_err.ok() else { return deck_mark_failed(ds); }

    ds.webm_info = info;
    if info.has_cues && info.cues_span.len() > 0 {
        ds.webm_cues_in_meta = info.cues_span;
        return deck_finish_webm_init(ds, dec);
    }
    if info.cues_seek_offset >= 0 && info.cues_seek_offset < ds.file_size {
        ds.webm_cues_from = info.cues_seek_offset;
        ds.webm_cues_in_meta = WebmSpan { start: ds.meta_buf.len, end: ds.meta_buf.len };
        ds.phase = DeckPhase.ProbeWebmCues;
        let max_b = min(DECK_SOURCE_PROBE_WIN, DECK_SOURCE_META_CAP - ds.meta_buf.len);
        return deck_set_need(ds, info.cues_seek_offset, 4, max_b);
    }
    return deck_finish_webm_init(ds, dec);
}

fn deck_init_mp3_from_meta(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    let sync_off, hdr, ok = kometa_codec::mp3_find_sync(ds.meta_buf[..], 0);
    if !ok {
        let next_off = ds.id3_skip_off + ds.meta_buf.len;
        if next_off < ds.file_size && ds.meta_buf.len < DECK_SOURCE_PROBE_WIN {
            return deck_set_need(ds, next_off, 1, min(DECK_SOURCE_PROBE_WIN - ds.meta_buf.len, ds.file_size - next_off));
        }
        return deck_mark_failed(ds);
    }
    if sync_off + hdr.frame_bytes > ds.meta_buf.len {
        let next_off = ds.id3_skip_off + ds.meta_buf.len;
        if next_off < ds.file_size {
            return deck_set_need(ds, next_off, 1, sync_off + hdr.frame_bytes - ds.meta_buf.len);
        }
        return deck_mark_failed(ds);
    }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    let err = dec.init_raw_mp3(hdr.sample_rate, hdr.channels);
    guard err.ok() else { return deck_mark_failed(ds); }

    var xing = kometa_codec::Mp3XingInfo { .. };
    let px, xok = kometa_codec::mp3_parse_xing_header(ds.meta_buf[sync_off..sync_off + hdr.frame_bytes], hdr);
    if xok {
        xing = px;
    }
    ds.mp3_hdr = hdr;
    ds.mp3_xing = xing;
    dec.mp3.last_header = hdr;
    dec.mp3.xing = xing;

    let skip_first = if xing.valid { xing.header_bytes } else { 0 };
    ds.audio_data_start = ds.id3_skip_off + sync_off + skip_first;
    ds.audio_data_end = ds.file_size;

    var tot_frames: u64 = 0;
    let spf: u64 = hdr.samples_per_frame as! u64;
    if xing.valid && xing.has_frames && xing.total_frames > 0 {
        tot_frames = xing.total_frames * spf;
    } else if hdr.bitrate_kbps > 0 && ds.audio_data_end > ds.audio_data_start {
        let data_bytes = (ds.audio_data_end - ds.audio_data_start) as! u64;
        let bps_bytes: u64 = (hdr.bitrate_kbps as u64) * 125;
        let sr64:      u64 = hdr.sample_rate;
        if bps_bytes > 0 {
            tot_frames = (data_bytes * sr64) / bps_bytes;
        }
    }

    // Seed `io_buf` with already-fetched MP3 frame bytes past `sync_off + skip_first`.
    ds.io_buf.clear();
    let keep_from = sync_off + skip_first;
    if keep_from < ds.meta_buf.len {
        let take = min(DECK_SOURCE_IO_CAP, ds.meta_buf.len - keep_from);
        ds.io_buf.append(ds.meta_buf[keep_from..keep_from + take]);
    }
    ds.io_win_start = ds.audio_data_start;
    ds.io_cursor = 0;
    ds.meta_buf.clear();

    ds.backend = DeckBackendKind.Mp3;
    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.Mp3,
        sample_rate:     hdr.sample_rate,
        channels:        hdr.channels,
        bits_per_sample: 32,
        total_frames:    tot_frames,
        duration_ms:     deck_u64_frames_to_ms(tot_frames, hdr.sample_rate),
        file_size:       ds.file_size,
        seekable:        hdr.sample_rate > 0 && (tot_frames > 0 || hdr.bitrate_kbps > 0),
    };
    return deck_mark_ready(ds);
}

fn deck_init_aac_from_meta(ds: DeckSource&, dec: kometa_codec::AudioDecoder&) -> DeckSourceStatus {
    let sync_off, hdr, ok = kometa_codec::aac_find_adts_sync(ds.meta_buf[..], 0);
    if !ok {
        let next_off = ds.id3_skip_off + ds.meta_buf.len;
        if next_off < ds.file_size && ds.meta_buf.len < DECK_SOURCE_PROBE_WIN {
            return deck_set_need(ds, next_off, 1, min(DECK_SOURCE_PROBE_WIN - ds.meta_buf.len, ds.file_size - next_off));
        }
        return deck_mark_failed(ds);
    }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    let err = dec.init(ds.meta_buf[sync_off..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        let next_off = ds.id3_skip_off + ds.meta_buf.len;
        if next_off < ds.file_size && ds.meta_buf.len < DECK_SOURCE_PROBE_WIN {
            return deck_set_need(ds, next_off, 1, min(DECK_SOURCE_PROBE_WIN - ds.meta_buf.len, ds.file_size - next_off));
        }
        return deck_mark_failed(ds);
    }
    guard err.ok() else { return deck_mark_failed(ds); }

    ds.aac_hdr = hdr;
    ds.audio_data_start = ds.id3_skip_off + sync_off;
    ds.audio_data_end = ds.file_size;

    var est_frames: u64 = 0;
    if hdr.frame_bytes > 0 && ds.audio_data_end > ds.audio_data_start {
        let f_cnt = ((ds.audio_data_end - ds.audio_data_start) as! u64) / (hdr.frame_bytes as! u64);
        est_frames = f_cnt * (hdr.samples_per_frame as! u64);
    }

    ds.io_buf.clear();
    if sync_off < ds.meta_buf.len {
        let take = min(DECK_SOURCE_IO_CAP, ds.meta_buf.len - sync_off);
        ds.io_buf.append(ds.meta_buf[sync_off..sync_off + take]);
    }
    ds.io_win_start = ds.audio_data_start;
    ds.io_cursor = 0;
    ds.meta_buf.clear();
    dec.src_pos = 0;
    dec.data_start_pos = 0;

    ds.backend = DeckBackendKind.AacAdts;
    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.AacAdts,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: 32,
        total_frames:    est_frames,
        duration_ms:     deck_u64_frames_to_ms(est_frames, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        hdr.frame_bytes > 0 && dec.stream_info.sample_rate > 0,
    };
    return deck_mark_ready(ds);
}

inline fn deck_is_mp4_magic(src: const u8[:]) -> bool {
    guard src.len >= 8 else { return false; }
    let t0 = src[4]; let t1 = src[5]; let t2 = src[6]; let t3 = src[7];
    return (t0 == 'f' && t1 == 't' && t2 == 'y' && t3 == 'p')
        || (t0 == 's' && t1 == 't' && t2 == 'y' && t3 == 'p')
        || (t0 == 'm' && t1 == 'o' && t2 == 'o' && t3 == 'v')
        || (t0 == 'f' && t1 == 'r' && t2 == 'e' && t3 == 'e')
        || (t0 == 's' && t1 == 'k' && t2 == 'i' && t3 == 'p')
        || (t0 == 'w' && t1 == 'i' && t2 == 'd' && t3 == 'e')
        || (t0 == 'm' && t1 == 'd' && t2 == 'a' && t3 == 't');
}

fn deck_probe_head_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    if ds.phase == DeckPhase.ProbeId3Skip {
        guard file_offset == ds.id3_skip_off + ds.meta_buf.len else {
            return deck_mark_failed(ds);
        }
        let take = min(DECK_SOURCE_META_CAP - ds.meta_buf.len, data.len);
        ds.meta_buf.append(data[..take]);
        while ds.meta_buf.len >= 3 && ds.meta_buf[0] == 'I' && ds.meta_buf[1] == 'D' && ds.meta_buf[2] == '3' {
            if ds.meta_buf.len < ID3V2_HEADER_LEN {
                return deck_set_need(ds, ds.id3_skip_off + ds.meta_buf.len, ID3V2_HEADER_LEN - ds.meta_buf.len, DECK_SOURCE_PROBE_WIN);
            }
            let ihdr, iok = id3v2_parse_header(ds.meta_buf[..ID3V2_HEADER_LEN]);
            guard iok else { return deck_mark_failed(ds); }
            let next_off = ds.id3_skip_off + ihdr.total_size;
            guard next_off < ds.file_size else { return deck_mark_failed(ds); }
            if ihdr.total_size < ds.meta_buf.len {
                // Keep post-ID3 tail directly inside `meta_buf` and check for stacked tags iteratively!
                let rem = ds.meta_buf.len - ihdr.total_size;
                for i in rem {
                    ds.meta_buf[i] = ds.meta_buf[ihdr.total_size + i];
                }
                ds.meta_buf.resize(rem);
                ds.id3_skip_off = next_off;
                continue;
            }
            ds.meta_buf.clear();
            ds.id3_skip_off = next_off;
            return deck_set_need(ds, next_off, min(12, ds.file_size - next_off), DECK_SOURCE_PROBE_WIN);
        }
        let min_head = min(12, ds.file_size - ds.id3_skip_off);
        if ds.meta_buf.len < min_head {
            let rem_off = ds.id3_skip_off + ds.meta_buf.len;
            return deck_set_need(ds, rem_off, min_head - ds.meta_buf.len, min(DECK_SOURCE_PROBE_WIN, ds.file_size - rem_off));
        }

        let head = ds.meta_buf[..];
        if ds.id3_skip_off == 0 && head.len >= 12 && head[0] == 'R' && head[1] == 'I' && head[2] == 'F' && head[3] == 'F'
            && head[8] == 'W' && head[9] == 'A' && head[10] == 'V' && head[11] == 'E' {
            ds.io_buf.clear();
            let copy_n = min(DECK_SOURCE_IO_CAP, head.len);
            ds.io_buf.append(head[..copy_n]);
            ds.io_win_start = 0;
            ds.io_cursor = 12;
            ds.wav_scan_pos = 12;
            ds.meta_buf.clear();
            ds.phase = DeckPhase.ProbeWavWalk;
            return deck_probe_wav_chunk(ds, dec);
        }

        if head.len >= 4 && head[0] == 'f' && head[1] == 'L' && head[2] == 'a' && head[3] == 'C' {
            ds.io_buf.clear();
            let copy_n = min(DECK_SOURCE_IO_CAP, head.len);
            ds.io_buf.append(head[..copy_n]);
            ds.io_win_start = ds.id3_skip_off;
            ds.io_cursor = 4;
            ds.flac_scan_pos = ds.id3_skip_off + 4;
            ds.meta_buf.clear();
            ds.phase = DeckPhase.ProbeFlacWalk;
            return deck_probe_flac_step(ds, dec, ds.io_win_start + ds.io_buf.len, "");
        }

        if ds.id3_skip_off == 0 && head.len >= 8 && deck_is_mp4_magic(head) {
            ds.io_buf.clear();
            let copy_n = min(DECK_SOURCE_IO_CAP, head.len);
            ds.io_buf.append(head[..copy_n]);
            ds.io_win_start = 0;
            ds.io_cursor = 0;
            ds.mp4_scan_pos = 0;
            ds.meta_buf.clear();
            ds.phase = DeckPhase.ProbeMp4Scan;
            return deck_probe_mp4_step(ds, dec, ds.io_buf.len, "");
        }

        if ds.id3_skip_off == 0 && head.len >= 4 && head[0] == 0x1A && head[1] == 0x45 && head[2] == 0xDF && head[3] == 0xA3 {
            ds.backend = DeckBackendKind.Webm;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_webm_from_meta(ds, dec);
        }

        if head.len >= 4 && head[0] == 'O' && head[1] == 'g' && head[2] == 'g' && head[3] == 'S' {
            ds.backend = DeckBackendKind.Ogg;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_ogg_from_meta(ds, dec);
        }

        if head.len >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0 {
            if (head[1] & kometa_codec::AAC_ADTS_SYNC_B1_MASK) == kometa_codec::AAC_ADTS_SYNC_B1_VAL {
                ds.backend = DeckBackendKind.AacAdts;
                ds.phase = DeckPhase.ProbeHead;
                return deck_init_aac_from_meta(ds, dec);
            }
            ds.backend = DeckBackendKind.Mp3;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_mp3_from_meta(ds, dec);
        }

        // MP3/AAC following trailing garbage past ID3v2
        if ds.id3_skip_off > 0 {
            let mp3_off, _mh, found_mp3 = kometa_codec::mp3_find_sync(head, 0);
            let aac_off, _ah, found_aac = kometa_codec::aac_find_adts_sync(head, 0);
            if found_aac && (!found_mp3 || aac_off < mp3_off) {
                ds.backend = DeckBackendKind.AacAdts;
                ds.phase = DeckPhase.ProbeHead;
                return deck_init_aac_from_meta(ds, dec);
            }
            ds.backend = DeckBackendKind.Mp3;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_mp3_from_meta(ds, dec);
        }
        return deck_mark_failed(ds);
    }

    // Continuation reads during ProbeHead (`Webm`, `Ogg`, `Mp3`, `AacAdts`)
    guard file_offset == ds.id3_skip_off + ds.meta_buf.len else { return deck_mark_failed(ds); }
    let take = min(DECK_SOURCE_META_CAP - ds.meta_buf.len, data.len);
    guard take > 0 else { return deck_mark_failed(ds); }
    ds.meta_buf.append(data[..take]);
    match ds.backend {
        Webm => { return deck_init_webm_from_meta(ds, dec); },
        Ogg => { return deck_init_ogg_from_meta(ds, dec); },
        Mp3 => { return deck_init_mp3_from_meta(ds, dec); },
        AacAdts => { return deck_init_aac_from_meta(ds, dec); },
        _ => { return deck_mark_failed(ds); },
    }
}

// ---- Streaming window steppers ---------------------------------------------

fn deck_shift_io_prefix(ds: DeckSource&, drop: i64) {
    let actual = clamp(drop, 0, ds.io_buf.len);
    guard actual > 0 else { return; }
    let keep = ds.io_buf.len - actual;
    for i in keep {
        ds.io_buf[i] = ds.io_buf[actual + i];
    }
    ds.io_buf.resize(keep);
    ds.io_win_start += actual;
    ds.io_cursor = if ds.io_cursor >= actual { ds.io_cursor - actual } else { 0 };
}

fn deck_trim_pcm_skip(dec: kometa_codec::AudioDecoder&, out_pcm: f32[:], res: kometa_codec::DecodeResult&) {
    guard dec.seek_skip_frames > 0 && res.frames_written > 0 else { return; }
    let ch: i64 = dec.stream_info.channels;
    guard ch > 0 else { return; }
    let drop = min(dec.seek_skip_frames, res.frames_written);
    let keep = res.frames_written - drop;
    if keep > 0 {
        let drop_s = drop * ch;
        let keep_s = keep * ch;
        for i in keep_s {
            out_pcm[i] = out_pcm[drop_s + i];
        }
    }
    dec.seek_skip_frames -= drop;
    res.frames_written = keep;
}

fn deck_mark_eos(ds: DeckSource&) -> kometa_codec::DecodeResult, DeckSourceStatus {
    ds.phase = DeckPhase.Eos;
    ds.need_req = ReadNeed { .. };
    return kometa_codec::DecodeResult { .. }, DeckSourceStatus.Eos;
}

fn deck_err_res(ds: DeckSource&) -> kometa_codec::DecodeResult, DeckSourceStatus {
    let _ = deck_mark_failed(ds);
    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream }, DeckSourceStatus.Error;
}

fn deck_step_wav(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    let ba: i64 = ds.wav_hdr.block_align;
    guard ba > 0 else { return deck_err_res(ds); }
    let cur_file_pos = ds.io_win_start + dec.src_pos;
    if cur_file_pos >= ds.audio_data_end {
        return deck_mark_eos(ds);
    }

    let valid_end_in_file = min(ds.io_win_start + ds.io_buf.len, ds.audio_data_end);
    let rem_in_buf = valid_end_in_file - cur_file_pos;
    if rem_in_buf < ba {
        if valid_end_in_file >= ds.audio_data_end {
            return deck_mark_eos(ds);
        }
        if dec.src_pos > 0 {
            deck_shift_io_prefix(ds, dec.src_pos);
            dec.src_pos = 0;
        }
        let max_b = min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - (ds.io_win_start + ds.io_buf.len));
        let st = deck_set_need(ds, ds.io_win_start + ds.io_buf.len, 1, max_b);
        return kometa_codec::DecodeResult { .. }, st;
    }

    let slice_end = valid_end_in_file - ds.io_win_start;
    let res = dec.decode_chunk(ds.io_buf[..slice_end], out_pcm);
    if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
        return res, DeckSourceStatus.Ready;
    }
    guard res.err.ok() else { return res, deck_mark_failed(ds); }
    if res.frames_written == 0 && res.bytes_consumed == 0 {
        return deck_mark_eos(ds);
    }
    ds.current_frame += res.frames_written as! u64;
    return res, DeckSourceStatus.PcmFrame;
}

fn deck_step_flac(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if ds.io_cursor >= ds.io_buf.len {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            ds.io_buf.clear();
            ds.io_win_start = win_end;
            ds.io_cursor = 0;
            let st = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - win_end));
            return kometa_codec::DecodeResult { .. }, st;
        }

        var res = dec.decode_raw_packet(ds.io_buf[ds.io_cursor..], out_pcm);
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
            let st = deck_set_need(ds, ds.io_win_start + ds.io_buf.len, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - (ds.io_win_start + ds.io_buf.len)));
            return kometa_codec::DecodeResult { .. }, st;
        }
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        ds.io_cursor += res.bytes_consumed;
        deck_trim_pcm_skip(dec, out_pcm, res);
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_step_mp3(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if ds.io_buf.len - ds.io_cursor < 4 {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            let st = deck_set_need(ds, ds.io_win_start + ds.io_buf.len, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - (ds.io_win_start + ds.io_buf.len)));
            return kometa_codec::DecodeResult { .. }, st;
        }

        let cur_abs = ds.io_win_start + ds.io_cursor;
        let rem_file = ds.file_size - cur_abs;
        let rem_slice = ds.io_buf[ds.io_cursor..];
        if rem_file <= 128 && rem_slice[0] == 'T' && rem_slice[1] == 'A' && rem_slice[2] == 'G' {
            return deck_mark_eos(ds);
        }

        var frame_off = ds.io_cursor;
        var hdr, herr = kometa_codec::mp3_parse_header(rem_slice);
        if !herr.ok() && herr != kometa_codec::CodecError.NeedMoreInput {
            let s_off, s_hdr, ok_s = kometa_codec::mp3_find_sync(ds.io_buf[..], ds.io_cursor);
            if !ok_s {
                let win_end = ds.io_win_start + ds.io_buf.len;
                if win_end >= ds.file_size {
                    return deck_mark_eos(ds);
                }
                let keep_pos = max(ds.io_cursor, ds.io_buf.len - 3);
                deck_shift_io_prefix(ds, keep_pos);
                let st = deck_set_need(ds, ds.io_win_start + ds.io_buf.len, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - (ds.io_win_start + ds.io_buf.len)));
                return kometa_codec::DecodeResult { .. }, st;
            }
            frame_off = s_off;
            hdr = s_hdr;
        } else if !herr.ok() {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            let st = deck_set_need(ds, ds.io_win_start + ds.io_buf.len, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - (ds.io_win_start + ds.io_buf.len)));
            return kometa_codec::DecodeResult { .. }, st;
        }

        if frame_off + hdr.frame_bytes > ds.io_buf.len {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            if frame_off > 0 {
                deck_shift_io_prefix(ds, frame_off);
            }
            let st = deck_set_need(ds, ds.io_win_start + ds.io_buf.len, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - (ds.io_win_start + ds.io_buf.len)));
            return kometa_codec::DecodeResult { .. }, st;
        }

        ds.io_cursor = frame_off;
        var res = dec.decode_raw_packet(ds.io_buf[frame_off..frame_off + hdr.frame_bytes], out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        ds.io_cursor = frame_off + hdr.frame_bytes;
        deck_trim_pcm_skip(dec, out_pcm, res);
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_step_sliding_chunk(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if ds.io_buf.len == 0 {
            if ds.io_win_start >= ds.file_size {
                return deck_mark_eos(ds);
            }
            let st = deck_set_need(ds, ds.io_win_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.io_win_start));
            return kometa_codec::DecodeResult { .. }, st;
        }

        if ds.backend == DeckBackendKind.AacAdts && ds.pending_seek {
            let s_off, _sh, sok = kometa_codec::aac_find_adts_sync(ds.io_buf[..], 0);
            if !sok {
                let win_end = ds.io_win_start + ds.io_buf.len;
                if win_end >= ds.file_size {
                    return deck_mark_eos(ds);
                }
                if ds.io_buf.len > 8 {
                    deck_shift_io_prefix(ds, ds.io_buf.len - 8);
                }
                let st = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - win_end));
                return kometa_codec::DecodeResult { .. }, st;
            }
            if s_off > 0 {
                deck_shift_io_prefix(ds, s_off);
            }
            dec.src_pos = 0;
            dec.data_start_pos = 0;
            ds.pending_seek = false;
        }

        var res = dec.decode_chunk(ds.io_buf[..], out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            return res, DeckSourceStatus.Ready;
        }
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            let drop = dec.cursor_offset();
            if drop > 0 && dec.rebase_input(drop) {
                deck_shift_io_prefix(ds, drop);
            }
            guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
            let st = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - win_end));
            return kometa_codec::DecodeResult { .. }, st;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return deck_mark_eos(ds);
        }
        ds.current_frame += res.frames_written as! u64;
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_mp4_shift_fragment(ds: DeckSource&, drop: i64) {
    guard drop > 0 && drop <= ds.io_buf.len else { return; }
    deck_shift_io_prefix(ds, drop);
    ds.mp4_cur.moof_scan_pos -= drop;
    if ds.mp4_cur.in_moof {
        ds.mp4_cur.cur_moof_start -= drop;
        ds.mp4_cur.cur_moof_end -= drop;
        ds.mp4_cur.traf_scan_pos -= drop;
        ds.mp4_cur.cur_traf_end -= drop;
        ds.mp4_cur.trun_scan_pos -= drop;
        ds.mp4_cur.base_data_offset -= drop;
        ds.mp4_cur.data_cursor_off -= drop;
        if ds.mp4_cur.in_trun {
            ds.mp4_cur.trun_entries.start -= drop;
            ds.mp4_cur.trun_entries.end -= drop;
        }
    }
}

fn deck_step_mp4_fragment(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if ds.io_buf.len == 0 {
            let win_end = ds.io_win_start;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            let st = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - win_end));
            return kometa_codec::DecodeResult { .. }, st;
        }
        let saved_cur = ds.mp4_cur;
        let sample, st = ds.mp4_cur.next(ds.io_buf[..]);
        if st == Mp4Status.NeedMore {
            ds.mp4_cur = saved_cur;
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            var drop: i64 = 0;
            if !ds.mp4_cur.in_moof {
                drop = min(ds.mp4_cur.moof_scan_pos, ds.io_buf.len);
            } else {
                drop = ds.mp4_cur.cur_moof_start;
                drop = min(drop, ds.mp4_cur.base_data_offset);
                drop = min(drop, ds.mp4_cur.data_cursor_off);
                if ds.mp4_cur.in_trun {
                    drop = min(drop, ds.mp4_cur.trun_entries.start);
                }
            }
            if drop > 0 {
                deck_mp4_shift_fragment(ds, drop);
            }
            guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
            let nst = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - win_end));
            return kometa_codec::DecodeResult { .. }, nst;
        }
        if st == Mp4Status.End {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end < ds.file_size {
                let drop = min(ds.mp4_cur.moof_scan_pos, ds.io_buf.len);
                if drop > 0 {
                    deck_mp4_shift_fragment(ds, drop);
                }
                ds.mp4_cur.done = false;
                let nst = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - win_end));
                return kometa_codec::DecodeResult { .. }, nst;
            }
            return deck_mark_eos(ds);
        }
        guard st.ok() else { return deck_err_res(ds); }

        let pkt = sample.slice(ds.io_buf[..]);
        if pkt.len == 0 {
            continue;
        }
        var res = dec.decode_raw_packet(pkt, out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            ds.mp4_cur = saved_cur;
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_step_mp4(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    if ds.mp4_cur.kind == Mp4CursorKind.Fragment {
        return deck_step_mp4_fragment(ds, dec, out_pcm);
    }
    loop {
        let saved_cur = ds.mp4_cur;
        let sample, st = mp4_next_sample_in_file(ds.mp4_cur, ds.meta_buf[..], ds.file_size);
        if st == Mp4Status.End {
            return deck_mark_eos(ds);
        }
        guard st.ok() else { return deck_err_res(ds); }

        let s_len = sample.data.len();
        guard s_len >= 0 && s_len <= DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
        if s_len == 0 {
            continue;
        }

        let win_end = ds.io_win_start + ds.io_buf.len;
        if sample.data.start < ds.io_win_start || sample.data.end > win_end {
            ds.mp4_cur = saved_cur;
            if sample.data.start >= ds.io_win_start && sample.data.start < win_end {
                deck_shift_io_prefix(ds, sample.data.start - ds.io_win_start);
            } else {
                ds.io_buf.clear();
                ds.io_win_start = sample.data.start;
                ds.io_cursor = 0;
            }
            let req_off = ds.io_win_start + ds.io_buf.len;
            let req_min = max(1, sample.data.end - req_off);
            let req_max = min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - req_off);
            let nst = deck_set_need(ds, req_off, req_min, req_max);
            return kometa_codec::DecodeResult { .. }, nst;
        }

        let local_s = sample.data.start - ds.io_win_start;
        let local_e = sample.data.end - ds.io_win_start;
        var res = dec.decode_raw_packet(ds.io_buf[local_s..local_e], out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            ds.mp4_cur = saved_cur;
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        deck_trim_pcm_skip(dec, out_pcm, res);
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_webm_shift_window(ds: DeckSource&, drop: i64) {
    guard drop > 0 && drop <= ds.io_buf.len else { return; }
    deck_shift_io_prefix(ds, drop);
    ds.webm_cur.scan_pos = 0;
    ds.webm_cur.segment_data_start -= drop;
    if ds.webm_cur.segment_end >= 0 {
        ds.webm_cur.segment_end -= drop;
    }
    if ds.webm_cur.cluster_end >= 0 {
        ds.webm_cur.cluster_end -= drop;
    }
}

fn deck_webm_open_window_at(ds: DeckSource&, file_off: i64) {
    ds.io_buf.clear();
    ds.io_win_start = file_off;
    ds.io_cursor = 0;
    ds.webm_cur = WebmClusterCursor {
        track_number:         ds.webm_info.audio.track_number,
        timecode_scale_ns:    ds.webm_info.timecode_scale_ns,
        default_duration_ns:  ds.webm_info.audio.default_duration_ns,
        duration_ns:          ds.webm_info.duration_ns,
        segment_data_start:   ds.webm_info.segment_data_start - file_off,
        segment_end:          if ds.webm_info.segment_end >= 0 { ds.webm_info.segment_end - file_off } else { -1 },
        segment_unknown_size: ds.webm_info.segment_unknown_size,
        scan_pos:             0,
        ..
    };
}

fn deck_step_webm(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if ds.io_buf.len == 0 {
            if ds.io_win_start >= ds.file_size {
                return deck_mark_eos(ds);
            }
            let nst = deck_set_need(ds, ds.io_win_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.io_win_start));
            return kometa_codec::DecodeResult { .. }, nst;
        }

        let saved_cur = ds.webm_cur;
        let sample, st = ds.webm_cur.next_incremental(ds.io_buf[..]);
        if st == WebmStatus.End {
            return deck_mark_eos(ds);
        }
        if st == WebmStatus.NeedMore {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.file_size {
                return deck_mark_eos(ds);
            }
            if !ds.webm_cur.in_cluster && !ds.webm_cur.in_block {
                let seg_lim = if ds.webm_cur.segment_unknown_size || ds.webm_cur.segment_end < 0 {
                    ds.file_size - ds.io_win_start
                } else {
                    ds.webm_cur.segment_end
                };
                let peek_lim = min(seg_lim, ds.io_buf.len);
                let top, decl_end, st_p = webm_peek_element_header(ds.io_buf[..], ds.webm_cur.scan_pos, peek_lim, 4, 8);
                if st_p.ok() && top.id != WEBM_ID_CLUSTER && !top.is_unknown_size && decl_end > DECK_SOURCE_IO_CAP {
                    let jump_off = ds.io_win_start + decl_end;
                    if jump_off >= ds.file_size {
                        return deck_mark_eos(ds);
                    }
                    deck_webm_open_window_at(ds, jump_off);
                    let nst = deck_set_need(ds, jump_off, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - jump_off));
                    return kometa_codec::DecodeResult { .. }, nst;
                }
                if ds.webm_cur.scan_pos > 0 {
                    deck_webm_shift_window(ds, ds.webm_cur.scan_pos);
                }
            } else if !ds.webm_cur.in_block && ds.webm_cur.scan_pos > 0 {
                deck_webm_shift_window(ds, ds.webm_cur.scan_pos);
            }
            guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
            let next_off = ds.io_win_start + ds.io_buf.len;
            let nst = deck_set_need(ds, next_off, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - next_off));
            return kometa_codec::DecodeResult { .. }, nst;
        }
        guard st.ok() else { return deck_err_res(ds); }

        if ds.pending_seek && sample.duration_ns > 0 && sample.time_ns + sample.duration_ns <= ds.webm_target_ns {
            if !ds.webm_cur.in_block && ds.webm_cur.scan_pos > 16384 {
                deck_webm_shift_window(ds, ds.webm_cur.scan_pos);
            }
            continue;
        }

        let pkt = sample.slice(ds.io_buf[..]);
        var res = dec.decode_raw_packet(pkt, out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            ds.webm_cur = saved_cur;
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }

        if sample.discard_padding_ns > 0 && res.frames_written > 0 && dec.stream_info.sample_rate > 0 {
            let sr_u64: u64 = dec.stream_info.sample_rate;
            let pad_ns: u64 = sample.discard_padding_ns as! u64;
            let drop_i: i64 = ((pad_ns * sr_u64) / 1_000_000_000) as! i64;
            if drop_i > 0 {
                res.frames_written = if drop_i < res.frames_written { res.frames_written - drop_i } else { 0 };
            }
        }

        if ds.pending_seek {
            let sr_w = ds.track_info.sample_rate;
            var blk_dur_ns = sample.duration_ns;
            if blk_dur_ns == 0 && res.frames_written > 0 && sr_w > 0 {
                blk_dur_ns = ((res.frames_written as! u64) * 1_000_000_000) / sr_w;
            }
            if sample.time_ns + blk_dur_ns <= ds.webm_target_ns {
                if !ds.webm_cur.in_block && ds.webm_cur.scan_pos > 16384 {
                    deck_webm_shift_window(ds, ds.webm_cur.scan_pos);
                }
                continue;
            }
            if sample.time_ns < ds.webm_target_ns && sr_w > 0 {
                let skip_ns = ds.webm_target_ns - sample.time_ns;
                dec.seek_skip_frames = ((skip_ns * sr_w) / 1_000_000_000) as! i64;
                deck_trim_pcm_skip(dec, out_pcm, res);
            }
            ds.pending_seek = false;
        }

        if !ds.webm_cur.in_block && ds.webm_cur.scan_pos > 16384 {
            deck_webm_shift_window(ds, ds.webm_cur.scan_pos);
        }
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

// ---- Chunked seek & bisection state machines -------------------------------

fn deck_seek_flac_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }

    if ds.phase == DeckPhase.SeekFlacBisect {
        let sync_off, hdr, consumed, found = kometa_codec::flac_find_sync(dec.flac, ds.io_buf[..], 0, ds.io_buf.len);
        if !found {
            let have_end = ds.io_win_start + ds.io_buf.len;
            if ds.io_buf.len < DECK_SOURCE_BISECT_WIN && have_end < ds.bisect_hi {
                let want_rem = min(DECK_SOURCE_BISECT_WIN - ds.io_buf.len, ds.bisect_hi - have_end);
                return deck_set_need(ds, have_end, 1, want_rem);
            }
            ds.bisect_hi = ds.bisect_win_off;
        } else {
            let fs = kometa_codec::flac_frame_start_sample(dec.flac, hdr);
            if fs <= ds.bisect_target {
                ds.bisect_best_off = ds.bisect_win_off + sync_off;
                ds.bisect_best_sample = fs;
                ds.bisect_lo = ds.bisect_win_off + sync_off + consumed;
            } else {
                ds.bisect_hi = ds.bisect_win_off + sync_off;
            }
        }

        if ds.bisect_hi - ds.bisect_lo > DECK_SOURCE_BISECT_STOP {
            let mid = ds.bisect_lo + ((ds.bisect_hi - ds.bisect_lo) >> 1);
            ds.bisect_win_off = mid;
            ds.io_buf.clear();
            ds.io_win_start = mid;
            ds.io_cursor = 0;
            return deck_set_need(ds, mid, 1, min(DECK_SOURCE_BISECT_WIN, ds.bisect_hi - mid));
        }

        ds.phase = DeckPhase.SeekFlacFinish;
        ds.io_buf.clear();
        ds.io_win_start = ds.bisect_best_off;
        ds.io_cursor = 0;
        return deck_set_need(ds, ds.bisect_best_off, 1, min(DECK_SOURCE_PROBE_WIN, ds.file_size - ds.bisect_best_off));
    }

    // Phase: SeekFlacFinish — walk buffered FLAC frames to locate exact containing frame.
    var scan:        i64 = 0;
    var best_off:    i64 = 0;
    var best_sample: u64 = ds.bisect_best_sample;
    var found_exact = false;

    while scan < ds.io_buf.len {
        let sync_off, hdr, consumed, ok = kometa_codec::flac_find_sync(dec.flac, ds.io_buf[..], scan, ds.io_buf.len);
        if !ok {
            break;
        }
        let fs = kometa_codec::flac_frame_start_sample(dec.flac, hdr);
        if fs <= ds.bisect_target {
            best_off = sync_off;
            best_sample = fs;
            scan = sync_off + consumed;
        } else {
            found_exact = true;
            break;
        }
    }

    let have_end = ds.io_win_start + ds.io_buf.len;
    if !found_exact && have_end < ds.bisect_hi && have_end < ds.file_size {
        if best_off > 0 {
            deck_shift_io_prefix(ds, best_off);
            ds.bisect_best_off = ds.io_win_start;
            ds.bisect_best_sample = best_sample;
        }
        if ds.io_buf.len < DECK_SOURCE_IO_CAP {
            let rem = min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - have_end);
            return deck_set_need(ds, have_end, 1, rem);
        }
    }

    deck_shift_io_prefix(ds, best_off);
    ds.io_cursor = 0;
    let _ = dec.flush_raw_state();
    dec.seek_skip_frames = if ds.bisect_target > best_sample {
        (ds.bisect_target - best_sample) as! i64
    } else {
        0
    };
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

fn deck_seek_ogg_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let target_gran = if ds.bisect_target <= 0xFFFF_FFFF_FFFF_FFFF - ds.ogg_pre_skip {
        ds.bisect_target + ds.ogg_pre_skip
    } else {
        0xFFFF_FFFF_FFFF_FFFF
    };

    if ds.phase == DeckPhase.SeekOggBisect {
        var pos:        i64  = 0;
        var found_page: bool = false;
        var p_off:      i64  = 0;
        var p_len:      i64  = 0;
        var p_flags:    u8   = 0;
        var p_gran:     u64  = 0;

        while pos < ds.io_buf.len {
            let o, l, f, g, ok = kometa_codec::ogg_scan_next_page(
                ds.io_buf[..], pos, ds.io_buf.len, ds.ogg_serial, ds.ogg_has_serial, true,
            );
            if !ok {
                break;
            }
            if g != kometa_codec::OGG_PKT_UNSET_GRAN {
                p_off = o;
                p_len = l;
                p_flags = f;
                p_gran = g;
                found_page = true;
                break;
            }
            pos = o + l;
        }

        if !found_page {
            let have_end = ds.io_win_start + ds.io_buf.len;
            if ds.io_buf.len < DECK_SOURCE_PROBE_WIN && have_end < ds.bisect_hi {
                let want = min(DECK_SOURCE_PROBE_WIN - ds.io_buf.len, ds.bisect_hi - have_end);
                return deck_set_need(ds, have_end, 1, want);
            }
            ds.bisect_hi = ds.bisect_win_off;
        } else {
            if p_gran <= target_gran {
                if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) == 0 {
                    ds.bisect_best_off = ds.bisect_win_off + p_off;
                    ds.bisect_best_sample = p_gran;
                }
                ds.bisect_lo = ds.bisect_win_off + p_off + p_len;
            } else {
                ds.bisect_hi = ds.bisect_win_off + p_off;
            }
        }

        if ds.bisect_hi - ds.bisect_lo > DECK_SOURCE_PROBE_WIN {
            let mid = ds.bisect_lo + ((ds.bisect_hi - ds.bisect_lo) >> 1);
            ds.bisect_win_off = mid;
            ds.io_buf.clear();
            ds.io_win_start = mid;
            ds.io_cursor = 0;
            return deck_set_need(ds, mid, 1, min(DECK_SOURCE_PROBE_WIN, ds.bisect_hi - mid));
        }

        ds.phase = DeckPhase.SeekOggFinish;
        let load_from = max(ds.audio_data_start, ds.bisect_best_off);
        if load_from >= ds.file_size {
            let _ = dec.flush_raw_state();
            ds.current_frame = ds.bisect_target;
            ds.io_buf.clear();
            ds.io_win_start = ds.file_size;
            ds.phase = DeckPhase.Eos;
            ds.need_req = ReadNeed { .. };
            return DeckSourceStatus.Ready;
        }
        ds.io_buf.clear();
        ds.io_win_start = load_from;
        ds.io_cursor = 0;
        ds.bisect_best_sample = 0;
        return deck_set_need(ds, load_from, 1, min(DECK_SOURCE_PROBE_WIN, ds.file_size - load_from));
    }

    // Phase: SeekOggFinish
    var scan:            i64 = 0;
    var best_start_off:  i64 = 0;
    var best_start_gran: u64 = ds.bisect_best_sample;
    var last_clean_off:  i64 = 0;
    var prev_clean_gran: u64 = ds.bisect_best_sample;
    var prev_page_gran:  u64 = ds.bisect_best_sample;
    var settled = false;

    while scan < ds.io_buf.len {
        let p_off, p_len, p_flags, p_gran, ok = kometa_codec::ogg_scan_next_page(
            ds.io_buf[..], scan, ds.io_buf.len, ds.ogg_serial, ds.ogg_has_serial, true,
        );
        if !ok {
            break;
        }
        if p_gran == kometa_codec::OGG_PKT_UNSET_GRAN {
            if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) == 0 {
                last_clean_off = p_off;
                prev_clean_gran = prev_page_gran;
            }
            scan = p_off + p_len;
            continue;
        }
        if p_gran <= target_gran {
            if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) == 0 {
                last_clean_off = p_off;
                prev_clean_gran = prev_page_gran;
            }
            best_start_off = p_off + p_len;
            best_start_gran = p_gran;
            prev_page_gran = p_gran;
            scan = p_off + p_len;
            continue;
        }
        if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) != 0 {
            best_start_off = last_clean_off;
            best_start_gran = prev_clean_gran;
        } else {
            best_start_off = p_off;
            best_start_gran = prev_page_gran;
        }
        settled = true;
        break;
    }

    let have_end = ds.io_win_start + ds.io_buf.len;
    if !settled && have_end < ds.file_size {
        if last_clean_off > 0 {
            deck_shift_io_prefix(ds, last_clean_off);
            ds.bisect_best_sample = prev_clean_gran;
        } else if scan > 0 {
            deck_shift_io_prefix(ds, scan);
            ds.bisect_best_sample = prev_page_gran;
        }
        guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_mark_failed(ds); }
        let rem = min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - have_end);
        return deck_set_need(ds, have_end, 1, rem);
    }

    if !settled && ds.io_win_start + best_start_off >= ds.file_size {
        let _ = dec.flush_raw_state();
        ds.current_frame = ds.bisect_target;
        ds.io_buf.clear();
        ds.io_win_start = ds.file_size;
        ds.phase = DeckPhase.Eos;
        ds.need_req = ReadNeed { .. };
        return DeckSourceStatus.Ready;
    }

    deck_shift_io_prefix(ds, best_start_off);
    let _ = dec.flush_raw_state();
    deck_ogg_set_decoder_window(ds, dec, ds.io_win_start, 0);
    if dec.format == kometa_codec::AudioFormat.OggOpus && best_start_gran < ds.ogg_pre_skip {
        dec.opus.skip_remaining = (ds.ogg_pre_skip - best_start_gran) as! i64;
    }
    let landed_pcm: u64 = if best_start_gran > ds.ogg_pre_skip { best_start_gran - ds.ogg_pre_skip } else { 0 };
    dec.seek_skip_frames = if ds.bisect_target > landed_pcm {
        (ds.bisect_target - landed_pcm) as! i64
    } else {
        0
    };
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

fn deck_seek_mp3_preroll_step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let have_end = ds.io_win_start + ds.io_buf.len;
    let target_end = min(ds.file_size, ds.mp3_seek_target + 4096);
    if have_end < target_end && ds.io_buf.len < DECK_SOURCE_BISECT_WIN {
        return deck_set_need(ds, have_end, 1, target_end - have_end);
    }

    let s0, _h0, ok0 = kometa_codec::mp3_find_sync(ds.io_buf[..], 0);
    guard ok0 else { return deck_mark_failed(ds); }

    let _ = dec.flush_raw_state();
    dec.mp3.last_header = ds.mp3_hdr;
    dec.mp3.xing = ds.mp3_xing;

    var scratch: f32[2304] = [0.0; 2304];
    var cur = s0;
    let target_local = max(0, ds.mp3_seek_target - ds.io_win_start);
    while cur < target_local && cur + 4 <= ds.io_buf.len {
        let fh, ferr = kometa_codec::mp3_parse_header(ds.io_buf[cur..]);
        if !ferr.ok() || cur + fh.frame_bytes > ds.io_buf.len {
            break;
        }
        let next_pos = cur + fh.frame_bytes;
        if next_pos <= target_local {
            let _ = dec.mp3.decode_frame(ds.io_buf[cur..next_pos], scratch[..]);
            cur = next_pos;
        } else {
            break;
        }
    }

    deck_shift_io_prefix(ds, cur);
    ds.io_cursor = 0;
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

// ---- Public Sans-IO driver entrypoints -------------------------------------

// Supplies a byte chunk starting at `file_offset` fulfilling `ds.need()`.
//
// Example:
//   let st = ds.feed_read(dec, nd.offset, chunk[..read_len]);
fn feed_read(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard ds.need_req.required && file_offset == ds.need_req.offset
        && data.len > 0 && file_offset >= 0 && file_offset + data.len <= ds.file_size else {
        return deck_mark_failed(ds);
    }

    match ds.phase {
        ProbeId3Skip => { return deck_probe_head_step(ds, dec, file_offset, data); },
        ProbeHead => { return deck_probe_head_step(ds, dec, file_offset, data); },
        ProbeWavWalk => {
            guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
            return deck_probe_wav_chunk(ds, dec);
        },
        ProbeFlacWalk => { return deck_probe_flac_step(ds, dec, file_offset, data); },
        ProbeFlacPayload => { return deck_probe_flac_step(ds, dec, file_offset, data); },
        ProbeMp4Scan => { return deck_probe_mp4_step(ds, dec, file_offset, data); },
        ProbeMp4LoadMoov => { return deck_probe_mp4_step(ds, dec, file_offset, data); },
        ProbeOggTail => { return deck_probe_ogg_tail_step(ds, dec, file_offset, data); },
        ProbeWebmCues => { return deck_probe_webm_cues_step(ds, dec, file_offset, data); },
        SeekFlacBisect => { return deck_seek_flac_step(ds, dec, file_offset, data); },
        SeekFlacFinish => { return deck_seek_flac_step(ds, dec, file_offset, data); },
        SeekOggBisect => { return deck_seek_ogg_step(ds, dec, file_offset, data); },
        SeekOggFinish => { return deck_seek_ogg_step(ds, dec, file_offset, data); },
        SeekMp3Preroll => { return deck_seek_mp3_preroll_step(ds, dec, file_offset, data); },
        Streaming => {
            guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
            ds.need_req = ReadNeed { .. };
            return DeckSourceStatus.Ready;
        },
        _ => { return deck_mark_failed(ds); },
    }
}

// Decodes one frame/chunk of interleaved PCM into `out_pcm`.
//
// Example:
//   let res, st = ds.step(dec, pcm[..]);
//   if st == kometa::DeckSourceStatus.NeedRead { /* feed_read(dec, nd.offset, chunk) */ }
fn step(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    if ds.phase == DeckPhase.Eos {
        return kometa_codec::DecodeResult { .. }, DeckSourceStatus.Eos;
    }
    guard ds.ready && ds.phase == DeckPhase.Streaming else {
        return kometa_codec::DecodeResult { err: kometa_codec::CodecError.InvalidHeader }, DeckSourceStatus.Error;
    }
    match ds.backend {
        Wav => { return deck_step_wav(ds, dec, out_pcm); },
        Flac => { return deck_step_flac(ds, dec, out_pcm); },
        Mp3 => { return deck_step_mp3(ds, dec, out_pcm); },
        Ogg => { return deck_step_sliding_chunk(ds, dec, out_pcm); },
        AacAdts => { return deck_step_sliding_chunk(ds, dec, out_pcm); },
        Mp4 => { return deck_step_mp4(ds, dec, out_pcm); },
        Webm => { return deck_step_webm(ds, dec, out_pcm); },
        None => { return deck_err_res(ds); },
    }
}

// Initiates a seek to 0-based output frame `target_frame`.
// Returns `Ready`, `NeedRead` (pump `need()` -> `feed_read`), or `Error`.
//
// Example:
//   let sst = ds.seek_to_frame(dec, 48000);
fn seek_to_frame(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, target_frame: u64) -> DeckSourceStatus {
    guard ds.ready && dec.is_ready() else { return deck_mark_failed(ds); }
    var target = target_frame;
    if ds.track_info.total_frames > 0 && target > ds.track_info.total_frames {
        target = ds.track_info.total_frames;
    }

    match ds.backend {
        Wav => {
            let ba: u64 = ds.wav_hdr.block_align;
            guard ba > 0 else { return deck_mark_failed(ds); }
            let byte_off_u64 = target * ba;
            let file_off = min(ds.audio_data_end, ds.audio_data_start + (byte_off_u64 as! i64));
            dec.wav.bytes_read = (file_off - ds.audio_data_start) as! u64;
            dec.src_pos = 0;
            dec.seek_skip_frames = 0;
            ds.current_frame = target;
            ds.io_buf.clear();
            ds.io_win_start = file_off;
            ds.io_cursor = 0;
            ds.phase = DeckPhase.Streaming;
            if file_off >= ds.audio_data_end {
                ds.phase = DeckPhase.Eos;
                return DeckSourceStatus.Ready;
            }
            return deck_set_need(ds, file_off, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - file_off));
        },

        Flac => {
            if target == 0 {
                let _ = dec.flush_raw_state();
                ds.current_frame = 0;
                ds.io_buf.clear();
                ds.io_win_start = ds.audio_data_start;
                ds.io_cursor = 0;
                ds.phase = DeckPhase.Streaming;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.audio_data_start));
            }
            var lo:       i64 = ds.audio_data_start;
            var hi:       i64 = ds.file_size;
            var best_off: i64 = ds.audio_data_start;
            var best_smp: u64 = 0;

            if dec.flac.seektable_len > 0 && ds.file_size > ds.audio_data_start {
                let max_rel_off: u64 = (ds.file_size - ds.audio_data_start) as! u64;
                var sp_lo: i64 = 0;
                var sp_hi: i64 = dec.flac.seektable_len;
                while sp_lo + 1 < sp_hi {
                    let mid_sp = sp_lo + ((sp_hi - sp_lo) >> 1);
                    if dec.flac.seektable[mid_sp].sample_number <= target {
                        sp_lo = mid_sp;
                    } else {
                        sp_hi = mid_sp;
                    }
                }
                let sp = dec.flac.seektable[sp_lo];
                if sp.sample_number <= target && sp.stream_offset < max_rel_off {
                    let sp_abs = ds.audio_data_start + (sp.stream_offset as! i64);
                    lo = sp_abs;
                    best_off = sp_abs;
                    best_smp = sp.sample_number;
                }
                if sp_lo + 1 < dec.flac.seektable_len {
                    let sp_next = dec.flac.seektable[sp_lo + 1];
                    if sp_next.stream_offset <= max_rel_off {
                        let nxt_abs = ds.audio_data_start + (sp_next.stream_offset as! i64);
                        if nxt_abs > lo && nxt_abs <= hi {
                            hi = nxt_abs;
                        }
                    }
                }
            }

            ds.bisect_lo = lo;
            ds.bisect_hi = hi;
            ds.bisect_best_off = best_off;
            ds.bisect_best_sample = best_smp;
            ds.bisect_target = target;
            ds.io_buf.clear();
            ds.io_cursor = 0;

            if hi - lo > DECK_SOURCE_BISECT_STOP {
                let mid = lo + ((hi - lo) >> 1);
                ds.bisect_win_off = mid;
                ds.io_win_start = mid;
                ds.phase = DeckPhase.SeekFlacBisect;
                return deck_set_need(ds, mid, 1, min(DECK_SOURCE_BISECT_WIN, hi - mid));
            }
            ds.phase = DeckPhase.SeekFlacFinish;
            ds.io_win_start = best_off;
            return deck_set_need(ds, best_off, 1, min(DECK_SOURCE_PROBE_WIN, ds.file_size - best_off));
        },

        Ogg => {
            if target == 0 {
                let _ = dec.flush_raw_state();
                deck_ogg_set_decoder_window(ds, dec, ds.audio_data_start, 0);
                if dec.format == kometa_codec::AudioFormat.OggOpus {
                    dec.opus.skip_remaining = dec.opus.head.pre_skip;
                }
                ds.current_frame = 0;
                ds.io_buf.clear();
                ds.phase = DeckPhase.Streaming;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.audio_data_start));
            }
            ds.bisect_lo = ds.audio_data_start;
            ds.bisect_hi = ds.file_size;
            ds.bisect_best_off = ds.audio_data_start;
            ds.bisect_best_sample = 0;
            ds.bisect_target = target;
            ds.io_buf.clear();
            ds.io_cursor = 0;

            if ds.bisect_hi - ds.bisect_lo > DECK_SOURCE_PROBE_WIN {
                let mid = ds.bisect_lo + ((ds.bisect_hi - ds.bisect_lo) >> 1);
                ds.bisect_win_off = mid;
                ds.io_win_start = mid;
                ds.phase = DeckPhase.SeekOggBisect;
                return deck_set_need(ds, mid, 1, min(DECK_SOURCE_PROBE_WIN, ds.bisect_hi - mid));
            }
            ds.phase = DeckPhase.SeekOggFinish;
            ds.io_win_start = ds.audio_data_start;
            return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_PROBE_WIN, ds.file_size - ds.audio_data_start));
        },

        Mp3 => {
            if target == 0 {
                let _ = dec.flush_raw_state();
                dec.mp3.last_header = ds.mp3_hdr;
                dec.mp3.xing = ds.mp3_xing;
                ds.current_frame = 0;
                ds.io_buf.clear();
                ds.io_win_start = ds.audio_data_start;
                ds.io_cursor = 0;
                ds.phase = DeckPhase.Streaming;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.audio_data_start));
            }
            var est_off = ds.audio_data_start;
            if ds.mp3_xing.valid && ds.mp3_xing.has_toc && ds.mp3_xing.has_frames && ds.mp3_xing.total_frames > 0 {
                let spf:     u64 = ds.mp3_hdr.samples_per_frame as! u64;
                let total_s: u64 = ds.mp3_xing.total_frames * spf;
                let tb: i64 = if ds.mp3_xing.has_bytes && (ds.mp3_xing.total_bytes as i64) > 0 {
                    min(ds.mp3_xing.total_bytes as i64, ds.file_size - ds.audio_data_start)
                } else {
                    ds.file_size - ds.audio_data_start
                };
                let pct = clamp((target * 100.0) / total_s, 0.0, 99.9999);
                let idx: i64 = pct as! i64;
                let frac = pct - idx;
                let fa: f64 = ds.mp3_xing.toc[idx];
                let fb: f64 = if idx < 99 { ds.mp3_xing.toc[idx + 1] } else { 256.0 };
                let fx = fa + frac * (fb - fa);
                est_off = ds.audio_data_start + (((fx * tb) / 256.0) as! i64);
            } else if ds.mp3_hdr.bitrate_kbps > 0 && ds.mp3_hdr.sample_rate > 0 {
                let delta = (target * ds.mp3_hdr.bitrate_kbps * 125) / ds.mp3_hdr.sample_rate;
                est_off = min(ds.file_size, ds.audio_data_start + (delta as! i64));
            }
            est_off = clamp(est_off, ds.audio_data_start, ds.file_size);
            let preroll = max(ds.audio_data_start, est_off - DECK_SOURCE_MP3_PREROLL);
            ds.mp3_seek_target = est_off;
            ds.bisect_target = target;
            ds.io_buf.clear();
            ds.io_win_start = preroll;
            ds.io_cursor = 0;
            ds.phase = DeckPhase.SeekMp3Preroll;
            return deck_set_need(ds, preroll, 1, min(DECK_SOURCE_BISECT_WIN, ds.file_size - preroll));
        },

        Mp4 => {
            guard ds.track_info.seekable && ds.mp4_cur.kind == Mp4CursorKind.Table else {
                return deck_mark_failed(ds);
            }
            let sr = ds.track_info.sample_rate;
            guard sr > 0 else { return deck_mark_failed(ds); }
            let target_us = (target * 1_000_000) / sr;
            guard mp4_seek_time_us_in_file(ds.mp4_cur, ds.meta_buf[..], ds.mp4_info, target_us, ds.file_size) else {
                return deck_mark_failed(ds);
            }
            let _ = dec.flush_raw_state();
            let eff_ts: u64 = if ds.mp4_cur.timescale > 0 { ds.mp4_cur.timescale } else { ds.mp4_info.movie_timescale };
            let landed_f = if eff_ts > 0 { (ds.mp4_cur.dts * sr) / eff_ts } else { target };
            if dec.format == kometa_codec::AudioFormat.OggOpus {
                let pre: u64 = dec.opus.head.pre_skip;
                dec.opus.skip_remaining = if landed_f < pre { (pre - landed_f) as! i64 } else { 0 };
            }
            dec.seek_skip_frames = if target > landed_f { (target - landed_f) as! i64 } else { 0 };
            ds.current_frame = target;
            ds.io_buf.clear();
            ds.io_win_start = 0;
            ds.io_cursor = 0;
            ds.phase = DeckPhase.Streaming;
            ds.need_req = ReadNeed { .. };
            return DeckSourceStatus.Ready;
        },

        Webm => {
            let sr = ds.track_info.sample_rate;
            guard sr > 0 else { return deck_mark_failed(ds); }
            let target_ns = (target * 1_000_000_000) / sr;
            let scale_ns = if ds.webm_info.timecode_scale_ns > 0 { ds.webm_info.timecode_scale_ns } else { WEBM_DEFAULT_TC_NS };
            let target_ticks = target_ns / scale_ns;

            var jump_off = ds.audio_data_start;
            if ds.webm_cues_in_meta.len() > 0 {
                let cues_slice = ds.webm_cues_in_meta.slice(ds.meta_buf[..]);
                let coff, ok_c = webm_find_cue_cluster_offset_in_file(
                    cues_slice, ds.webm_info.audio.track_number, ds.webm_info.segment_data_start, target_ticks, ds.file_size,
                );
                if ok_c {
                    jump_off = coff;
                }
            }
            let _ = dec.flush_raw_state();
            if dec.format == kometa_codec::AudioFormat.OggOpus && target == 0 {
                dec.opus.skip_remaining = dec.opus.head.pre_skip;
            }
            deck_webm_open_window_at(ds, jump_off);
            ds.pending_seek = target > 0;
            ds.webm_target_ns = target_ns;
            ds.current_frame = target;
            ds.phase = DeckPhase.Streaming;
            return deck_set_need(ds, jump_off, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - jump_off));
        },

        AacAdts => {
            let sr = ds.track_info.sample_rate;
            guard sr > 0 && ds.aac_hdr.frame_bytes > 0 else { return deck_mark_failed(ds); }
            let spf: u64 = if ds.aac_hdr.samples_per_frame > 0 { ds.aac_hdr.samples_per_frame as! u64 } else { 1024 };
            let frame_idx = target / spf;
            let fb_u64:    u64 = ds.aac_hdr.frame_bytes as! u64;
            let avail_u64: u64 = if ds.file_size > ds.audio_data_start { (ds.file_size - ds.audio_data_start) as! u64 } else { 0 };
            let _ = dec.flush_raw_state();
            dec.src_pos = 0;
            dec.data_start_pos = 0;
            ds.io_buf.clear();
            ds.io_cursor = 0;
            if fb_u64 == 0 || frame_idx >= avail_u64 / fb_u64 {
                ds.current_frame = ds.track_info.total_frames;
                ds.io_win_start = ds.file_size;
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            let file_off = ds.audio_data_start + ((frame_idx * fb_u64) as! i64);
            ds.current_frame = target;
            ds.io_win_start = file_off;
            ds.pending_seek = target > 0;
            ds.phase = DeckPhase.Streaming;
            return deck_set_need(ds, file_off, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - file_off));
        },

        None => { return deck_mark_failed(ds); },
    }
}

// Seeks `ds` and `dec` to timestamp `target_ms` milliseconds.
//
// Example:
//   let sst = ds.seek_to_ms(dec, 5000);
//   if sst == kometa::DeckSourceStatus.NeedRead { ... }
fn seek_to_ms(ds: DeckSource&, dec: kometa_codec::AudioDecoder&, target_ms: u64) -> DeckSourceStatus {
    guard ds.ready && ds.track_info.sample_rate > 0 else { return deck_mark_failed(ds); }
    let target_frame = deck_ms_to_frames(target_ms, ds.track_info.sample_rate);
    return ds.seek_to_frame(dec, target_frame);
}

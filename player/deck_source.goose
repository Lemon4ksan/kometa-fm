// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Sans-IO chunked random-access file probe, duration resolver,
// seek planner, and sliding-window PCM decoder across WAV, AIFF/AIFF-C, DSD (.dsf/.dff),
// FLAC, MP3, ADTS AAC, AC-3/E-AC-3, WavPack, APE, Musepack, Ogg (Opus/Vorbis/FLAC),
// MP4/M4A (including `moov`-after-`mdat` and large-artwork compaction), WebM/MKA, and ASF/WMA.
// Zero OS calls, zero sockets, zero heap allocations, zero extra data stacks.
namespace kometa;

import std;
import media.id3v2;
import media.mp4;
import media.webm;
import media.asf;
import codec.types;
import codec.wav;
import codec.aiff;
import codec.dsd;
import codec.flac;
import codec.mp3;
import codec.aac;
import codec.ac3;
import codec.wavpack;
import codec.ape;
import codec.mpc;
import codec.ogg_packet;
import codec.decoder;
import .stream_pipeline;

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
    Aiff,
    Dsd,
    Flac,
    Mp3,
    Ogg,
    AacAdts,
    Ac3,
    WavPack,
    Ape,
    Mpc,
    Mp4,
    Webm,
    Asf,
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
    SeekAsfWindow,
    SeekWavPackBisect,
    SeekWavPackFinish,
    SeekMpcScan,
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

    meta_buf:     u8[>..] = [],
    io_buf:       u8[>..] = [],
    io_win_start: i64     = 0,
    io_cursor:    i64     = 0,
    pending_seek: bool    = false,

    id3_skip_off:     i64 = 0,
    audio_data_start: i64 = 0,
    audio_data_end:   i64 = 0,

    wav_hdr:               kometa_codec::WavHeader = kometa_codec::WavHeader { .. },
    wav_have_fmt:          bool                    = false,
    wav_is_rf64:           bool                    = false,
    wav_have_ds64:         bool                    = false,
    wav_ds64_data_size:    u64                     = 0,
    wav_ds64_sample_count: u64                     = 0,
    wav_have_fact:         bool                    = false,
    wav_fact_samples:      u32                     = 0,
    wav_scan_pos:          i64                     = 0,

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
    ac3_au_bytes:    i64                         = 0,
    ac3_spf:         i64                         = 1536,

    ogg_pre_skip:   u64  = 0,
    ogg_serial:     u32  = 0,
    ogg_has_serial: bool = false,
    ogg_tail_from:  i64  = 0,

    reject_reason:      Mp4RejectReason  = Mp4RejectReason.None,
    mp4_no_audio:       bool             = false,
    mp4_saw_moof:       bool             = false,
    mp4_compact_active: bool             = false,
    mp4_compact_pos:    i64              = 0,
    mp4_compactor:      Mp4MoovCompactor = Mp4MoovCompactor { .. },
    mp4_info:           Mp4ContainerInfo = Mp4ContainerInfo { .. },
    mp4_cur:            Mp4SampleCursor  = Mp4SampleCursor { .. },
    mp4_cur_sample:     Mp4Sample        = Mp4Sample { .. },
    mp4_has_sample:     bool             = false,
    mp4_pkt_off:        i64              = 0,
    mp4_scan_pos:       i64              = 0,
    mp4_moov_off:       i64              = 0,
    mp4_moov_sz:        i64              = 0,

    webm_info:         WebmContainerInfo = WebmContainerInfo { .. },
    webm_cur:          WebmClusterCursor = WebmClusterCursor { .. },
    webm_cur_sample:   WebmSample        = WebmSample { .. },
    webm_has_sample:   bool              = false,
    webm_pkt_off:      i64               = 0,
    webm_wma_flush:    bool              = false,
    webm_cues_in_meta: WebmSpan          = WebmSpan { .. },
    webm_cues_from:    i64               = 0,
    webm_cues_elem_sz: i64               = 0,
    webm_scan_pos:     i64               = 0,
    webm_scan_best:    i64               = -1,
    webm_target_ns:    u64               = 0,

    asf_info:           AsfContainerInfo = AsfContainerInfo { .. },
    asf_cur:            AsfPacketCursor  = AsfPacketCursor { .. },
    asf_pkt:            AsfPayload       = AsfPayload { .. },
    asf_has_pkt:        bool             = false,
    asf_pkt_off:        i64              = 0,
    asf_need_eof_flush: bool             = false,
    asf_seek_target_ms: u64              = 0,
    asf_seek_pkt_idx:   u64              = 0,
    asf_seek_phase:     u8               = 0,

    mpc_seek_cur_ap:    u64 = 0,
    mpc_seek_target_ap: u64 = 0,
    mpc_seek_bit_off:   i64 = 0,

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

fn deck_read_le_u32(src: const u8[:], off: i64) -> u32 {
    guard src.len >= 4 && off >= 0 && off <= src.len - 4 else { return 0; }
    let b = src[off..off + 4];
    let b0: u32 = b[0];
    let b1: u32 = b[1];
    let b2: u32 = b[2];
    let b3: u32 = b[3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

fn deck_read_le_u64(src: const u8[:], off: i64) -> u64 {
    let lo: u64 = deck_read_le_u32(src, off);
    let hi: u64 = deck_read_le_u32(src, off + 4);
    return lo | (hi << 32);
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

inline fn deck_fail_mp4(ds: DeckSource&, reason: Mp4RejectReason, no_audio: bool = false) -> DeckSourceStatus {
    ds.reject_reason = reason;
    ds.mp4_no_audio = no_audio;
    return deck_mark_failed(ds);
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
    ds.wav_is_rf64 = false;
    ds.wav_have_ds64 = false;
    ds.wav_ds64_data_size = 0;
    ds.wav_ds64_sample_count = 0;
    ds.wav_have_fact = false;
    ds.wav_fact_samples = 0;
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
    ds.ac3_au_bytes = 0;
    ds.ac3_spf = 1536;

    ds.ogg_pre_skip = 0;
    ds.ogg_serial = 0;
    ds.ogg_has_serial = false;
    ds.ogg_tail_from = 0;

    ds.reject_reason = Mp4RejectReason.None;
    ds.mp4_no_audio = false;
    ds.mp4_saw_moof = false;
    ds.mp4_compact_active = false;
    ds.mp4_compact_pos = 0;
    ds.mp4_compactor.reset(DECK_SOURCE_META_CAP);
    ds.mp4_info = Mp4ContainerInfo { .. };
    ds.mp4_cur = Mp4SampleCursor { .. };
    ds.mp4_cur_sample = Mp4Sample { .. };
    ds.mp4_has_sample = false;
    ds.mp4_pkt_off = 0;
    ds.mp4_scan_pos = 0;
    ds.mp4_moov_off = 0;
    ds.mp4_moov_sz = 0;

    ds.webm_info = WebmContainerInfo { .. };
    ds.webm_cur = WebmClusterCursor { .. };
    ds.webm_cur_sample = WebmSample { .. };
    ds.webm_has_sample = false;
    ds.webm_pkt_off = 0;
    ds.webm_wma_flush = false;
    ds.webm_cues_in_meta = WebmSpan { .. };
    ds.webm_cues_from = 0;
    ds.webm_cues_elem_sz = 0;
    ds.webm_scan_pos = 0;
    ds.webm_scan_best = -1;
    ds.webm_target_ns = 0;

    ds.asf_info = AsfContainerInfo { .. };
    pipeline_reset_asf_cursor(ds.asf_cur);
    ds.asf_pkt = AsfPayload { .. };
    ds.asf_has_pkt = false;
    ds.asf_pkt_off = 0;
    ds.asf_need_eof_flush = false;
    ds.asf_seek_target_ms = 0;
    ds.asf_seek_pkt_idx = 0;
    ds.asf_seek_phase = 0;

    ds.mpc_seek_cur_ap = 0;
    ds.mpc_seek_target_ap = 0;
    ds.mpc_seek_bit_off = 0;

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

// Returns a human-readable MP4 rejection reason (`""` if no MP4 rejection occurred).
fn reject_message(ds: const DeckSource&) -> const u8[:] {
    return match ds.reject_reason {
        DrmProtected => "MP4 DRM encrypted (enca/drms)",
        MoovTooLarge => "MP4 moov metadata too large",
        UnsupportedCodec => if ds.mp4_no_audio {
            "MP4 has no audio track"
        } else {
            "MP4 unsupported audio codec"
        },
        InvalidContainer => "Invalid MP4 container",
        None => "",
    };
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
fn position_frames<D>(ds: const DeckSource&, dec: const D&) -> u64 {
    guard ds.ready && dec.ready else { return 0; }
    return ds.current_frame;
}

// Returns the current playhead timestamp in milliseconds.
fn position_ms<D>(ds: const DeckSource&, dec: const D&) -> u64 {
    guard ds.ready && dec.ready else { return 0; }
    return deck_u64_frames_to_ms(ds.current_frame, ds.track_info.sample_rate);
}

// ---- Probe implementations -------------------------------------------------

inline fn deck_assign_lazy_buf(dst: u8[>..]&, src: const u8[:]) {
    let n = src.len;
    if n == 0 {
        dst.clear();
        return;
    }
    if dst.len >= n {
        dst[..n].copy_from(src);
        dst.resize(n, 0);
        return;
    }
    let old_len = dst.len;
    if old_len > 0 {
        dst[..old_len].copy_from(src[..old_len]);
    }
    dst.append(src[old_len..]);
}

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
    let copy_n = min(DECK_SOURCE_IO_CAP, data.len);
    deck_assign_lazy_buf(ds.io_buf, data[..copy_n]);
    ds.io_win_start = file_offset;
    ds.io_cursor = 0;
    return true;
}

fn deck_wav_need_chunk(ds: DeckSource&, need_bytes: i64) -> DeckSourceStatus {
    if ds.io_cursor > 0 {
        deck_shift_io_prefix(ds, ds.io_cursor);
    }
    ds.wav_scan_pos = ds.io_win_start;
    let win_end = ds.io_win_start + ds.io_buf.len;
    let rem_need = need_bytes - ds.io_buf.len;
    if rem_need <= 0 || win_end + rem_need > ds.file_size {
        return deck_mark_failed(ds);
    }
    return deck_set_need(ds, win_end, rem_need, min(max(DECK_SOURCE_PROBE_WIN, rem_need), ds.file_size - win_end));
}

fn deck_probe_wav_chunk<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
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

        let c_off = ds.io_cursor;
        let buf_len = ds.io_buf.len - c_off;
        let tag0 = ds.io_buf[c_off];
        let tag1 = ds.io_buf[c_off + 1];
        let tag2 = ds.io_buf[c_off + 2];
        let tag3 = ds.io_buf[c_off + 3];
        let chunk_sz: i64 = deck_read_le_u32(ds.io_buf[..], c_off + 4);
        let pad_byte: i64 = chunk_sz & 1;

        if tag0 == 'd' && tag1 == 's' && tag2 == '6' && tag3 == '4' {
            guard ds.wav_is_rf64 && !ds.wav_have_ds64 && chunk_sz >= 28 && chunk_sz != 0xFFFF_FFFF else {
                return deck_mark_failed(ds);
            }
            if 36 > buf_len {
                return deck_wav_need_chunk(ds, 36);
            }
            ds.wav_ds64_data_size = deck_read_le_u64(ds.io_buf[..], c_off + 16);
            ds.wav_ds64_sample_count = deck_read_le_u64(ds.io_buf[..], c_off + 24);
            ds.wav_have_ds64 = true;
        } else if tag0 == 'f' && tag1 == 'a' && tag2 == 'c' && tag3 == 't' {
            guard chunk_sz >= 4 else { return deck_mark_failed(ds); }
            if 12 > buf_len {
                return deck_wav_need_chunk(ds, 12);
            }
            ds.wav_fact_samples = deck_read_le_u32(ds.io_buf[..], c_off + 8);
            ds.wav_have_fact = true;
        } else if tag0 == 'f' && tag1 == 'm' && tag2 == 't' && tag3 == ' ' {
            guard chunk_sz <= 512 else { return deck_mark_failed(ds); }
            if 8 + chunk_sz > buf_len {
                return deck_wav_need_chunk(ds, 8 + chunk_sz);
            }
            // Reuse `wav_parse_header` on minimal synthetic [RIFF..WAVE + fmt_chunk + empty data].
            var tmp: u8[..544] = [];
            tmp.append("RIFF");
            tmp.push(0); tmp.push(0); tmp.push(0); tmp.push(0);
            tmp.append("WAVE");
            tmp.append(ds.io_buf[c_off..c_off + 8 + chunk_sz]);
            tmp.append("data");
            tmp.push(0); tmp.push(0); tmp.push(0); tmp.push(0);
            let hdr, herr = kometa_codec::wav_parse_header(tmp[..]);
            guard herr.ok() else { return deck_mark_failed(ds); }
            ds.wav_hdr = hdr;
            ds.wav_hdr.is_rf64 = ds.wav_is_rf64;
            ds.wav_have_fmt = true;
            ds.io_cursor += 8 + chunk_sz + pad_byte;
            continue;
        } else if tag0 == 'd' && tag1 == 'a' && tag2 == 't' && tag3 == 'a' {
            guard ds.wav_have_fmt else { return deck_mark_failed(ds); }
            if ds.wav_is_rf64 {
                guard ds.wav_have_ds64 else { return deck_mark_failed(ds); }
            }
            let data_off = ds.io_win_start + ds.io_cursor + 8;
            let max_avail = if data_off <= ds.file_size { ds.file_size - data_off } else { 0 };
            let max_avail_u64: u64 = max_avail as! u64;
            let decl_sz_u64: u64 = if ds.wav_is_rf64 && chunk_sz == 0xFFFF_FFFF {
                ds.wav_ds64_data_size
            } else {
                chunk_sz as! u64
            };
            let eff_sz_u64: u64 = if decl_sz_u64 > 0 && decl_sz_u64 <= max_avail_u64 { decl_sz_u64 } else { max_avail_u64 };
            let eff_sz:     i64 = eff_sz_u64 as! i64;
            ds.wav_hdr.is_rf64 = ds.wav_is_rf64;
            ds.wav_hdr.have_fact = ds.wav_have_fact;
            ds.wav_hdr.data_offset = data_off;
            ds.wav_hdr.data_size = eff_sz_u64;
            let ba: u64 = ds.wav_hdr.block_align;
            if ba > 0 {
                let tf, tf_err = kometa_codec::wav_compute_total_frames(
                    ds.wav_hdr, eff_sz_u64, ds.wav_have_ds64, ds.wav_ds64_sample_count, ds.wav_fact_samples,
                );
                ds.wav_hdr.info.total_frames = if tf_err.ok() { tf } else { 0 };
            } else {
                ds.wav_hdr.info.total_frames = 0;
            }

            // Keep any PCM bytes already loaded after "data" inside `io_buf`!
            let shift = ds.io_cursor + 8;
            let rem = ds.io_buf.len - shift;
            for i in rem {
                ds.io_buf[i] = ds.io_buf[shift + i];
            }
            ds.io_buf.resize(rem, 0);
            ds.io_win_start = data_off;
            ds.io_cursor = 0;

            ds.audio_data_start = data_off;
            ds.audio_data_end = data_off + eff_sz;

            dec.reset();
            if ds.downmix_stereo {
                dec.set_downmix_stereo(true);
            }
            dec.format = kometa_codec::AudioFormat.Wav;
            let wav_slot .= dec.wav_ref();
            wav_slot = kometa_codec::WavDecoder {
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

fn deck_finish_flac_init<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    guard ds.flac_got_si else { return deck_mark_failed(ds); }
    let si = dec.flac_ref().stream_info;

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

fn deck_probe_flac_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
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
            let st_err = kometa_codec::flac_parse_seektable(dec.flac_ref(), ds.meta_buf[..]);
            guard st_err.ok() else { return deck_mark_failed(ds); }
            ds.flac_got_st = true;
        }

        let next_scan_pos = ds.flac_scan_pos + ds.flac_block_len;
        let has_tail = copy_n < cur_data.len;
        if !ds.flac_block_last && has_tail {
            let tail_n = min(DECK_SOURCE_IO_CAP, cur_data.len - copy_n);
            deck_assign_lazy_buf(ds.io_buf, cur_data[copy_n..copy_n + tail_n]);
        }
        ds.meta_buf.clear();
        ds.flac_scan_pos = next_scan_pos;
        if ds.flac_block_last {
            return deck_finish_flac_init(ds, dec);
        }
        ds.phase = DeckPhase.ProbeFlacWalk;
        ds.io_win_start = ds.flac_scan_pos;
        ds.io_cursor = 0;
        if !has_tail {
            ds.io_buf.clear();
            return deck_set_need(ds, ds.flac_scan_pos, 4, DECK_SOURCE_PROBE_WIN);
        }
    } else {
        guard deck_append_io_window(ds, cur_off, cur_data) else { return deck_mark_failed(ds); }
    }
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
                    let st_err = kometa_codec::flac_parse_seektable(dec.flac_ref(), blk);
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

fn deck_finish_mp4_init<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    let info, st = mp4_parse(ds.meta_buf[..]);
    if !st.ok() {
        let rej = if info.reject_reason != Mp4RejectReason.None {
            info.reject_reason
        } else {
            Mp4RejectReason.InvalidContainer
        };
        return deck_fail_mp4(ds, rej);
    }
    guard info.has_moov else {
        return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
    }
    guard info.audio.found else {
        return deck_fail_mp4(ds, Mp4RejectReason.UnsupportedCodec, true);
    }
    guard !info.audio.is_encrypted && info.reject_reason != Mp4RejectReason.DrmProtected else {
        return deck_fail_mp4(ds, Mp4RejectReason.DrmProtected);
    }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }

    var err = kometa_codec::CodecError.UnsupportedFormat;
    match info.audio.codec {
        Aac => { err = dec.init_raw_aac(info.audio.asc_bytes()); },
        Opus => { err = dec.init_raw_opus(info.audio.opus_head_bytes()); },
        Flac => { err = dec.init_raw_flac(info.audio.flac_streaminfo(ds.meta_buf[..])); },
        Alac => { err = dec.init_raw_alac(info.audio.alac_magic_cookie()); },
        Ac3 => { err = dec.init_raw_ac3(false, info.audio.sample_rate, info.audio.channels); },
        Eac3 => { err = dec.init_raw_ac3(true, info.audio.sample_rate, info.audio.channels); },
        Pcm => {
            let enc = pipeline_mp4_pcm_encoding(info.audio.pcm);
            err = dec.init_raw_pcm(enc, info.audio.sample_rate, info.audio.channels, info.audio.pcm.bits_per_sample);
        },
        Mp3 => { err = dec.init_raw_mp3(info.audio.sample_rate, info.audio.channels); },
        Adpcm => {
            let enc = pipeline_mp4_adpcm_encoding(info.audio.adpcm.encoding);
            err = dec.init_raw_adpcm(
                enc,
                info.audio.sample_rate,
                info.audio.channels,
                info.audio.adpcm.block_align,
                info.audio.adpcm.samples_per_block,
                info.audio.adpcm.extra_bytes(),
            );
        },
        Unknown => { return deck_fail_mp4(ds, Mp4RejectReason.UnsupportedCodec); },
    }
    if !err.ok() {
        let rej = if err == kometa_codec::CodecError.UnsupportedFormat
            || err == kometa_codec::CodecError.UnsupportedChannelLayout
            || err == kometa_codec::CodecError.UnsupportedSampleRate
            || err == kometa_codec::CodecError.UnsupportedBitDepth {
            Mp4RejectReason.UnsupportedCodec
        } else {
            Mp4RejectReason.InvalidContainer
        };
        return deck_fail_mp4(ds, rej);
    }

    let cur, ok_cur = mp4_open_samples(ds.meta_buf[..], info);
    let is_frag = info.audio.is_fragmented || info.has_moof || ds.mp4_saw_moof;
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
            return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
        }
        ds.mp4_cur = cur;
        ds.io_win_start = 0;
    }

    ds.mp4_info = info;
    ds.mp4_cur_sample = Mp4Sample { .. };
    ds.mp4_has_sample = false;
    ds.mp4_pkt_off = 0;
    ds.backend = DeckBackendKind.Mp4;
    ds.io_buf.clear();
    ds.io_cursor = 0;

    let sr = if dec.stream_info.sample_rate > 0 { dec.stream_info.sample_rate } else { info.audio.sample_rate };
    let ts:      u64 = if info.audio.timescale > 0 { info.audio.timescale } else { info.movie_timescale };
    let raw_dur: u64 = if info.audio.duration > 0 { info.audio.duration } else { info.movie_duration };
    let tot_frames: u64 = if ts > 0 && raw_dur > 0 && sr > 0 {
        let sr64: u64 = sr;
        if raw_dur <= 0xFFFF_FFFF_FFFF_FFFF / sr64 {
            (raw_dur * sr64) / ts
        } else {
            (raw_dur / ts) * sr64
        }
    } else {
        0
    };

    let out_fmt = match info.audio.codec {
        Opus => kometa_codec::AudioFormat.OggOpus,
        Flac => kometa_codec::AudioFormat.Flac,
        Alac => kometa_codec::AudioFormat.Alac,
        Ac3 => kometa_codec::AudioFormat.Ac3,
        Eac3 => kometa_codec::AudioFormat.Eac3,
        Pcm => kometa_codec::AudioFormat.Pcm,
        Mp3 => kometa_codec::AudioFormat.Mp3,
        Aac => kometa_codec::AudioFormat.AacAdts,
        Adpcm => dec.format,
        Unknown => kometa_codec::AudioFormat.Unknown,
    };
    let out_bps: u8 = if dec.stream_info.bits_per_sample > 0 { dec.stream_info.bits_per_sample } else { 32 };

    ds.track_info = DeckTrackInfo {
        format:          out_fmt,
        sample_rate:     sr,
        channels:        dec.stream_info.channels,
        bits_per_sample: out_bps,
        total_frames:    tot_frames,
        duration_ms:     deck_u64_frames_to_ms(tot_frames, sr),
        file_size:       ds.file_size,
        seekable:        !is_frag && ts > 0 && sr > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_mp4_compact_feed<D>(ds: DeckSource&, dec: D&, chunk: const u8[:]) -> DeckSourceStatus {
    var tmp_meta: u8[..DECK_SOURCE_META_CAP] = [];
    if ds.meta_buf.len > 0 {
        tmp_meta.append(ds.meta_buf[..]);
    }
    let chunk_len = chunk.len;
    let _, cst = ds.mp4_compactor.feed(chunk, tmp_meta);
    deck_assign_lazy_buf(ds.meta_buf, tmp_meta[..]);
    ds.mp4_compact_pos += chunk_len;
    if cst == Mp4Status.Ok {
        return deck_finish_mp4_init(ds, dec);
    }
    if cst == Mp4Status.Invalid {
        let rej = if ds.mp4_compactor.reject_reason != Mp4RejectReason.None {
            ds.mp4_compactor.reject_reason
        } else {
            Mp4RejectReason.InvalidContainer
        };
        return deck_fail_mp4(ds, rej);
    }
    if ds.mp4_compact_pos >= ds.mp4_moov_sz {
        let fst = ds.mp4_compactor.finish(tmp_meta);
        deck_assign_lazy_buf(ds.meta_buf, tmp_meta[..]);
        if fst.ok() {
            return deck_finish_mp4_init(ds, dec);
        }
        let rej = if ds.mp4_compactor.reject_reason != Mp4RejectReason.None {
            ds.mp4_compactor.reject_reason
        } else {
            Mp4RejectReason.InvalidContainer
        };
        return deck_fail_mp4(ds, rej);
    }
    let rem = ds.mp4_moov_sz - ds.mp4_compact_pos;
    return deck_set_need(ds, ds.mp4_moov_off + ds.mp4_compact_pos, 1, min(DECK_SOURCE_PROBE_WIN, rem));
}

fn deck_probe_mp4_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    if ds.phase == DeckPhase.ProbeMp4LoadMoov {
        if ds.mp4_compact_active {
            guard file_offset == ds.mp4_moov_off + ds.mp4_compact_pos else {
                return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
            }
            let need_n = ds.mp4_moov_sz - ds.mp4_compact_pos;
            let take = min(need_n, data.len);
            guard take > 0 else {
                return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
            }
            return deck_mp4_compact_feed(ds, dec, data[..take]);
        }
        guard file_offset == ds.mp4_moov_off + ds.meta_buf.len else {
            return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
        }
        let need_n = ds.mp4_moov_sz - ds.meta_buf.len;
        let take = min(need_n, data.len);
        ds.meta_buf.append(data[..take]);
        if ds.meta_buf.len < ds.mp4_moov_sz {
            return deck_set_need(ds, ds.mp4_moov_off + ds.meta_buf.len, 1, ds.mp4_moov_sz - ds.meta_buf.len);
        }
        return deck_finish_mp4_init(ds, dec);
    }

    guard deck_append_io_window(ds, file_offset, data) else {
        return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
    }
    loop {
        if ds.io_cursor + 8 > ds.io_buf.len {
            let win_end = ds.io_win_start + ds.io_buf.len;
            guard win_end < ds.file_size else {
                return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
            }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            ds.mp4_scan_pos = ds.io_win_start;
            return deck_set_need(ds, win_end, min(16 - ds.io_buf.len, ds.file_size - win_end), min(DECK_SOURCE_PROBE_WIN, ds.file_size - win_end));
        }
        let box, box_sz_raw, is_eof_sized, st = mp4_peek_box_header(ds.io_buf[..], ds.io_cursor, ds.io_buf.len, true);
        if st == Mp4Status.NeedMore {
            let win_end = ds.io_win_start + ds.io_buf.len;
            guard win_end < ds.file_size else {
                return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
            }
            if ds.io_cursor > 0 {
                deck_shift_io_prefix(ds, ds.io_cursor);
            }
            ds.mp4_scan_pos = ds.io_win_start;
            return deck_set_need(ds, win_end, min(16 - ds.io_buf.len, ds.file_size - win_end), min(DECK_SOURCE_PROBE_WIN, ds.file_size - win_end));
        }
        guard st.ok() else { return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer); }

        let cur_file_off = ds.io_win_start + box.offset;
        let max_box_avail = ds.file_size - cur_file_off;
        let box_sz = if is_eof_sized { max_box_avail } else { box_sz_raw };
        guard box_sz >= 8 && box_sz <= max_box_avail else {
            return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
        }

        if box.box_type == MP4_BOX_MOOF {
            ds.mp4_saw_moof = true;
        }
        if box.box_type == MP4_BOX_MOOV {
            ds.mp4_moov_off = cur_file_off;
            ds.mp4_moov_sz = box_sz;
            if box_sz <= DECK_SOURCE_META_CAP {
                ds.mp4_compact_active = false;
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

            ds.mp4_compact_active = true;
            ds.mp4_compact_pos = 0;
            ds.mp4_compactor.reset(DECK_SOURCE_META_CAP);
            ds.meta_buf.clear();
            let feed_n = min(ds.io_buf.len - box.offset, box_sz);
            if feed_n > 0 {
                // `feed_n` copies into `ds.mp4_compactor` state; keep slice valid before clearing `io_buf`.
                let fst = deck_mp4_compact_feed(ds, dec, ds.io_buf[box.offset..box.offset + feed_n]);
                ds.io_buf.clear();
                ds.io_cursor = 0;
                if ds.phase == DeckPhase.Failed || ds.phase == DeckPhase.Streaming {
                    return fst;
                }
                ds.phase = DeckPhase.ProbeMp4LoadMoov;
                return fst;
            }
            ds.io_buf.clear();
            ds.io_cursor = 0;
            ds.phase = DeckPhase.ProbeMp4LoadMoov;
            return deck_set_need(ds, cur_file_off, 1, min(DECK_SOURCE_PROBE_WIN, box_sz));
        }

        if box.offset + box_sz <= ds.io_buf.len {
            ds.io_cursor = box.offset + box_sz;
            continue;
        }
        let next_pos = cur_file_off + box_sz;
        guard next_pos < ds.file_size else {
            return deck_fail_mp4(ds, Mp4RejectReason.InvalidContainer);
        }
        ds.io_buf.clear();
        ds.io_cursor = 0;
        ds.mp4_scan_pos = next_pos;
        return deck_set_need(ds, next_pos, min(16, ds.file_size - next_pos), DECK_SOURCE_PROBE_WIN);
    }
}

struct DeckBisectSampleState {
    best_sample: u64  = 0,
    prev_clean:  u64  = 0,
    prev_page:   u64  = 0,
    page_gran:   u64  = 0,
    found:       bool = false,
}

fn deck_ogg_scan_last_granule(buf: const u8[:], serial: u32, has_serial: bool) -> u64, bool {
    let buf_len = buf.len;
    var pos: i64 = 0;
    var res = DeckBisectSampleState {};
    while pos < buf_len {
        let off, p_len, _fl, gran, ok = kometa_codec::ogg_scan_next_page(
            buf, pos, buf_len, serial, has_serial, true,
        );
        if !ok {
            break;
        }
        if gran != kometa_codec::OGG_PKT_UNSET_GRAN {
            res.best_sample = gran;
            res.found = true;
        }
        pos = off + p_len;
    }
    return res.best_sample, res.found;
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

fn deck_ogg_set_decoder_window<D>(ds: DeckSource&, dec: D&, win_off: i64, byte_pos: i64) {
    dec.src_pos = 0;
    dec.data_start_pos = 0;
    dec.rebased_bytes = 0;
    ds.io_win_start = win_off;
    ds.io_cursor = 0;
    match dec.format {
        OggOpus => { deck_ogg_reader_reset_at_window(dec.opus_ref().ogg, byte_pos); },
        OggVorbis => { deck_ogg_reader_reset_at_window(dec.vorbis_ref().ogg, byte_pos); },
        OggFlac => { deck_ogg_reader_reset_at_window(dec.ogg_flac_ref().ogg, byte_pos); },
        _ => {},
    }
}

fn deck_finish_ogg_init<D>(ds: DeckSource&, dec: D&, last_gran: u64, has_gran: bool) -> DeckSourceStatus {
    let total_frames: u64 = if has_gran && last_gran > ds.ogg_pre_skip {
        last_gran - ds.ogg_pre_skip
    } else {
        0
    };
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

fn deck_probe_ogg_tail_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let have_end = ds.io_win_start + ds.io_buf.len;
    if have_end < ds.file_size {
        return deck_set_need(ds, have_end, 1, ds.file_size - have_end);
    }
    let gran, ok_g = deck_ogg_scan_last_granule(ds.io_buf[..], ds.ogg_serial, ds.ogg_has_serial);
    return deck_finish_ogg_init(ds, dec, gran, ok_g);
}

fn deck_init_ogg_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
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
        dec.opus_ref().head.pre_skip
    } else {
        0
    };
    match dec.format {
        OggOpus => {
            ds.ogg_serial = dec.opus_ref().ogg.stream_serial;
            ds.ogg_has_serial = dec.opus_ref().ogg.has_stream_serial;
        },
        OggVorbis => {
            ds.ogg_serial = dec.vorbis_ref().ogg.stream_serial;
            ds.ogg_has_serial = dec.vorbis_ref().ogg.has_stream_serial;
        },
        OggFlac => {
            ds.ogg_serial = dec.ogg_flac_ref().ogg.stream_serial;
            ds.ogg_has_serial = dec.ogg_flac_ref().ogg.has_stream_serial;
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

fn deck_finish_webm_init<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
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
    ds.webm_cur_sample = WebmSample { .. };
    ds.webm_has_sample = false;
    ds.webm_pkt_off = 0;
    ds.webm_wma_flush = false;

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

fn deck_probe_webm_cues_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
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

fn deck_init_webm_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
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
    let init_err = pipeline_init_webm_decoder(dec, info, ds.meta_buf[..]);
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

fn deck_init_mp3_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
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
    dec.mp3_ref().last_header = hdr;
    dec.mp3_ref().xing = xing;

    let skip_first = if xing.valid { xing.header_bytes } else { 0 };
    ds.audio_data_start = ds.id3_skip_off + sync_off + skip_first;
    ds.audio_data_end = ds.file_size;

    let spf: u64 = hdr.samples_per_frame as! u64;
    let tot_frames: u64 = if xing.valid && xing.has_frames && xing.total_frames > 0 {
        xing.total_frames * spf
    } else if hdr.bitrate_kbps > 0 && ds.audio_data_end > ds.audio_data_start {
        let data_bytes = (ds.audio_data_end - ds.audio_data_start) as! u64;
        let bps_bytes: u64 = (hdr.bitrate_kbps as u64) * 125;
        let sr64:      u64 = hdr.sample_rate;
        if bps_bytes > 0 { (data_bytes * sr64) / bps_bytes } else { 0 }
    } else {
        0
    };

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

fn deck_init_aac_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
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

    let est_frames: u64 = if hdr.frame_bytes > 0 && ds.audio_data_end > ds.audio_data_start {
        let f_cnt = ((ds.audio_data_end - ds.audio_data_start) as! u64) / (hdr.frame_bytes as! u64);
        f_cnt * (hdr.samples_per_frame as! u64)
    } else {
        0
    };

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

fn deck_need_more_meta(ds: DeckSource&, max_cap: i64 = DECK_SOURCE_META_CAP) -> DeckSourceStatus {
    let cap = min(max_cap, DECK_SOURCE_META_CAP);
    let next_off = ds.id3_skip_off + ds.meta_buf.len;
    if next_off < ds.file_size && ds.meta_buf.len < cap {
        return deck_set_need(ds, next_off, 1, min(DECK_SOURCE_PROBE_WIN, min(cap - ds.meta_buf.len, ds.file_size - next_off)));
    }
    return deck_mark_failed(ds);
}

fn deck_seed_io_from_meta(ds: DeckSource&, meta_off: i64, start_abs: i64, max_bytes: i64) {
    ds.io_buf.clear();
    if meta_off >= 0 && meta_off < ds.meta_buf.len && max_bytes > 0 {
        let take = min(DECK_SOURCE_IO_CAP, min(max_bytes, ds.meta_buf.len - meta_off));
        if take > 0 {
            ds.io_buf.append(ds.meta_buf[meta_off..meta_off + take]);
        }
    }
    ds.io_win_start = start_abs;
    ds.io_cursor = 0;
}

fn deck_open_asf_cursor_at(ds: DeckSource&, win_abs: i64, start_pkt_idx: u64) {
    pipeline_reset_asf_cursor(ds.asf_cur);
    ds.asf_cur.target_stream = ds.asf_info.audio.stream_number;
    ds.asf_cur.data_packets_offset = max(0, ds.audio_data_start - win_abs);
    ds.asf_cur.data_end = if ds.asf_info.data_end >= 0 { max(0, ds.audio_data_end - win_abs) } else { -1 };
    ds.asf_cur.min_packet_size = ds.asf_info.file_props.min_packet_size;
    ds.asf_cur.max_packet_size = ds.asf_info.file_props.max_packet_size;
    ds.asf_cur.total_packets = ds.asf_info.total_data_packets;
    ds.asf_cur.preroll_ms = ds.asf_info.file_props.preroll_ms;
    ds.asf_cur.spread_span = if ds.asf_info.audio.has_audio_spread { ds.asf_info.audio.spread_span } else { 1 };
    ds.asf_cur.spread_vpkt = ds.asf_info.audio.spread_virtual_pkt_len;
    ds.asf_cur.spread_vchunk = ds.asf_info.audio.spread_virtual_chunk_len;
    ds.asf_cur.pkt_pos = 0;
    ds.asf_cur.pkt_idx = start_pkt_idx;
}

fn deck_init_aiff_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    let adec, err = kometa_codec::aiff_init(ds.meta_buf[..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        return deck_need_more_meta(ds);
    }
    guard err.ok() else { return deck_mark_failed(ds); }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    dec.format = kometa_codec::AudioFormat.Aiff;
    let aiff_slot .= dec.aiff_ref();
    aiff_slot = adec;
    dec.stream_info = adec.to_audio_info();
    dec.stream_info.format = kometa_codec::AudioFormat.Aiff;
    dec.raw_channels = adec.header.channels;
    if ds.downmix_stereo && adec.header.channels > 2 {
        dec.stream_info.channels = 2;
    }
    dec.raw_mode = false;
    dec.src_pos = 0;
    dec.data_start_pos = 0;
    dec.ready = true;

    ds.backend = DeckBackendKind.Aiff;
    ds.audio_data_start = ds.id3_skip_off + adec.header.data_offset;
    let max_avail: u64 = if ds.audio_data_start < ds.file_size { (ds.file_size - ds.audio_data_start) as! u64 } else { 0 };
    let eff_sz:    i64 = (if adec.header.data_size < max_avail { adec.header.data_size } else { max_avail }) as! i64;
    ds.audio_data_end = ds.audio_data_start + eff_sz;
    deck_seed_io_from_meta(ds, adec.header.data_offset, ds.audio_data_start, eff_sz);
    ds.meta_buf.clear();

    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.Aiff,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: dec.stream_info.bits_per_sample,
        total_frames:    adec.header.total_frames,
        duration_ms:     deck_u64_frames_to_ms(adec.header.total_frames, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        adec.header.block_align > 0 && dec.stream_info.sample_rate > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_init_dsd_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    let ddec, err = kometa_codec::dsd_init(ds.meta_buf[..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        return deck_need_more_meta(ds);
    }
    guard err.ok() else { return deck_mark_failed(ds); }
    if ddec.header.container == kometa_codec::DsdContainerKind.Dsf {
        let blk_total = (ddec.header.block_size as i64) * ddec.header.channels;
        guard blk_total > 0 && blk_total <= DECK_SOURCE_IO_CAP else { return deck_mark_failed(ds); }
    }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    dec.format = kometa_codec::AudioFormat.Dsd;
    let dsd_slot .= dec.dsd_ref();
    dsd_slot = ddec;
    dec.stream_info = ddec.to_audio_info();
    dec.stream_info.format = kometa_codec::AudioFormat.Dsd;
    dec.raw_channels = ddec.header.channels;
    if ds.downmix_stereo && ddec.header.channels > 2 {
        dec.stream_info.channels = 2;
    }
    dec.raw_mode = false;
    dec.src_pos = 0;
    dec.data_start_pos = 0;
    dec.ready = true;

    ds.backend = DeckBackendKind.Dsd;
    ds.audio_data_start = ds.id3_skip_off + ddec.header.data_offset;
    let max_avail: u64 = if ds.audio_data_start < ds.file_size { (ds.file_size - ds.audio_data_start) as! u64 } else { 0 };
    let eff_sz:    i64 = (if ddec.header.data_size < max_avail { ddec.header.data_size } else { max_avail }) as! i64;
    ds.audio_data_end = ds.audio_data_start + eff_sz;
    deck_seed_io_from_meta(ds, ddec.header.data_offset, ds.audio_data_start, ds.file_size - ds.audio_data_start);
    ds.meta_buf.clear();

    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.Dsd,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: 32,
        total_frames:    ddec.header.total_frames,
        duration_ms:     deck_u64_frames_to_ms(ddec.header.total_frames, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        dec.stream_info.sample_rate > 0 && ddec.header.decimation >= 16,
    };
    return deck_mark_ready(ds);
}

fn deck_init_ac3_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    var sync_off: i64 = 0;
    if !(ds.meta_buf.len >= 2 && ds.meta_buf[0] == kometa_codec::AC3_SYNC_HI && ds.meta_buf[1] == kometa_codec::AC3_SYNC_LO) {
        let off, _, ok_s = kometa_codec::ac3_find_sync(ds.meta_buf[..], 0);
        if !ok_s {
            return deck_need_more_meta(ds, DECK_SOURCE_PROBE_WIN);
        }
        sync_off = off;
    }

    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    let err = dec.init(ds.meta_buf[sync_off..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        return deck_need_more_meta(ds, DECK_SOURCE_PROBE_WIN);
    }
    guard err.ok() else { return deck_mark_failed(ds); }

    let hdr, herr = kometa_codec::ac3_parse_header(ds.meta_buf[sync_off..]);
    guard herr.ok() else { return deck_mark_failed(ds); }
    var au_bytes: i64 = hdr.frame_bytes;
    if hdr.is_eac3 {
        let meta_len = ds.meta_buf.len;
        var n_dep: i64 = 0;
        while n_dep < 3 && sync_off + au_bytes + kometa_codec::AC3_MIN_HEADER_BYTES <= meta_len {
            if ds.meta_buf[sync_off + au_bytes] != kometa_codec::AC3_SYNC_HI
                || ds.meta_buf[sync_off + au_bytes + 1] != kometa_codec::AC3_SYNC_LO {
                break;
            }
            let dhdr, derr = kometa_codec::ac3_parse_header(ds.meta_buf[sync_off + au_bytes..]);
            if !derr.ok() || dhdr.stream_type != kometa_codec::Ac3StreamType.Dependent {
                break;
            }
            au_bytes += dhdr.frame_bytes;
            n_dep += 1;
        }
    }

    ds.ac3_au_bytes = au_bytes;
    ds.ac3_spf = hdr.samples_per_frame;
    ds.backend = DeckBackendKind.Ac3;
    ds.audio_data_start = ds.id3_skip_off + sync_off;
    ds.audio_data_end = ds.file_size;

    let est_frames: u64 = if au_bytes > 0 && ds.audio_data_end > ds.audio_data_start {
        let n_au = ((ds.audio_data_end - ds.audio_data_start) as! u64) / (au_bytes as! u64);
        n_au * (hdr.samples_per_frame as! u64)
    } else {
        0
    };

    deck_seed_io_from_meta(ds, sync_off, ds.audio_data_start, ds.file_size - ds.audio_data_start);
    ds.meta_buf.clear();
    dec.src_pos = 0;
    dec.data_start_pos = 0;

    ds.track_info = DeckTrackInfo {
        format:          dec.format,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: 32,
        total_frames:    est_frames,
        duration_ms:     deck_u64_frames_to_ms(est_frames, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        au_bytes > 0 && dec.stream_info.sample_rate > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_init_wavpack_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    let err = dec.init(ds.meta_buf[..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        return deck_need_more_meta(ds);
    }
    guard err.ok() && dec.format == kometa_codec::AudioFormat.WavPack else { return deck_mark_failed(ds); }

    ds.backend = DeckBackendKind.WavPack;
    ds.audio_data_start = ds.id3_skip_off;
    ds.audio_data_end = ds.file_size;
    deck_seed_io_from_meta(ds, 0, ds.audio_data_start, ds.file_size - ds.audio_data_start);
    ds.meta_buf.clear();
    dec.src_pos = 0;
    dec.data_start_pos = 0;

    let tot = dec.stream_info.total_frames;
    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.WavPack,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: dec.stream_info.bits_per_sample,
        total_frames:    tot,
        duration_ms:     deck_u64_frames_to_ms(tot, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        dec.stream_info.sample_rate > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_init_ape_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    let err = dec.init(ds.meta_buf[..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        return deck_need_more_meta(ds);
    }
    guard err.ok() && dec.format == kometa_codec::AudioFormat.Ape else { return deck_mark_failed(ds); }

    let data_off = dec.ape_ref().header.audio_data_off;
    ds.backend = DeckBackendKind.Ape;
    ds.audio_data_start = ds.id3_skip_off + data_off;
    ds.audio_data_end = ds.file_size;
    deck_seed_io_from_meta(ds, data_off, ds.audio_data_start, ds.file_size - ds.audio_data_start);
    ds.meta_buf.clear();
    dec.ape_ref().stream_pos = data_off;
    dec.src_pos = 0;
    dec.data_start_pos = 0;

    let tot = dec.stream_info.total_frames;
    let all_cached = dec.ape_ref().seektable_cached == dec.ape_ref().header.total_ape_frames;
    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.Ape,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: dec.stream_info.bits_per_sample,
        total_frames:    tot,
        duration_ms:     deck_u64_frames_to_ms(tot, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        dec.stream_info.sample_rate > 0 && dec.ape_ref().header.blocks_per_frame > 0 && all_cached,
    };
    return deck_mark_ready(ds);
}

fn deck_init_mpc_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    dec.reset();
    if ds.downmix_stereo {
        dec.set_downmix_stereo(true);
    }
    let err = dec.init(ds.meta_buf[..]);
    if err == kometa_codec::CodecError.NeedMoreInput {
        return deck_need_more_meta(ds);
    }
    guard err.ok() && dec.format == kometa_codec::AudioFormat.Mpc else { return deck_mark_failed(ds); }

    let data_off = dec.mpc_ref().header.data_offset;
    ds.backend = DeckBackendKind.Mpc;
    ds.audio_data_start = ds.id3_skip_off + data_off;
    ds.audio_data_end = ds.file_size;
    deck_seed_io_from_meta(ds, data_off, ds.audio_data_start, ds.file_size - ds.audio_data_start);
    ds.meta_buf.clear();
    let _ = dec.mpc_ref().rebase(data_off);
    dec.src_pos = 0;
    dec.data_start_pos = 0;

    let tot = dec.stream_info.total_frames;
    ds.track_info = DeckTrackInfo {
        format:          kometa_codec::AudioFormat.Mpc,
        sample_rate:     dec.stream_info.sample_rate,
        channels:        dec.stream_info.channels,
        bits_per_sample: 32,
        total_frames:    tot,
        duration_ms:     deck_u64_frames_to_ms(tot, dec.stream_info.sample_rate),
        file_size:       ds.file_size,
        seekable:        dec.stream_info.sample_rate > 0,
    };
    return deck_mark_ready(ds);
}

fn deck_init_asf_from_meta<D>(ds: DeckSource&, dec: D&) -> DeckSourceStatus {
    let info, st = asf_parse(ds.meta_buf[..]);
    if st == AsfStatus.NeedMore {
        return deck_need_more_meta(ds);
    }
    guard st.ok() && info.has_data && info.audio.found && !info.audio.encrypted else {
        return deck_mark_failed(ds);
    }
    guard info.file_props.max_packet_size <= (DECK_SOURCE_IO_CAP as! u32) else {
        return deck_mark_failed(ds);
    }

    dec.reset();
    if ds.downmix_stereo {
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
        Unknown, Other => { return deck_mark_failed(ds); },
    }
    guard init_err.ok() else { return deck_mark_failed(ds); }

    ds.asf_info = info;
    ds.asf_has_pkt = false;
    ds.asf_pkt_off = 0;
    ds.asf_need_eof_flush = false;
    ds.backend = DeckBackendKind.Asf;
    ds.audio_data_start = info.data_packets_offset;
    ds.audio_data_end = if info.data_end >= 0 { min(info.data_end, ds.file_size) } else { ds.file_size };

    deck_seed_io_from_meta(ds, info.data_packets_offset, info.data_packets_offset, ds.audio_data_end - info.data_packets_offset);
    if !info.simple_index.valid {
        ds.meta_buf.clear();
    }
    deck_open_asf_cursor_at(ds, info.data_packets_offset, 0);

    let sr = dec.stream_info.sample_rate;
    let dur_ms = info.duration_ms;
    let tot_frames = deck_ms_to_frames(dur_ms, sr);
    let can_seek = sr > 0 && (info.file_props.is_seekable || info.simple_index.valid || info.audio.avg_bytes_per_sec > 0 || dur_ms > 0);
    ds.track_info = DeckTrackInfo {
        format:          dec.format,
        sample_rate:     sr,
        channels:        dec.stream_info.channels,
        bits_per_sample: dec.stream_info.bits_per_sample,
        total_frames:    tot_frames,
        duration_ms:     dur_ms,
        file_size:       ds.file_size,
        seekable:        can_seek,
    };
    return deck_mark_ready(ds);
}

fn deck_probe_head_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    if ds.phase == DeckPhase.ProbeId3Skip {
        guard file_offset == ds.id3_skip_off + ds.meta_buf.len else {
            return deck_mark_failed(ds);
        }
        let take = min(DECK_SOURCE_META_CAP - ds.meta_buf.len, data.len);
        ds.meta_buf.append(data[..take]);
        loop {
            guard ds.meta_buf.len >= 3 && ds.meta_buf[0] == 'I' && ds.meta_buf[1] == 'D' && ds.meta_buf[2] == '3' else {
                break;
            }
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
                ds.meta_buf.resize(rem, 0);
                ds.id3_skip_off = next_off;
                continue;
            }
            ds.meta_buf.clear();
            ds.id3_skip_off = next_off;
            return deck_set_need(ds, next_off, min(12, ds.file_size - next_off), DECK_SOURCE_PROBE_WIN);
        }
        var min_head = min(12, ds.file_size - ds.id3_skip_off);
        if ds.meta_buf.len >= 4 && ds.meta_buf[0] == 'F' && ds.meta_buf[1] == 'R' && ds.meta_buf[2] == 'M' && ds.meta_buf[3] == '8' {
            min_head = min(16, ds.file_size - ds.id3_skip_off);
        } else if ds.id3_skip_off == 0 && ds.meta_buf.len > 0 && ds.meta_buf.len < ASF_HEADER_MIN_SIZE
            && pipeline_is_asf_guid_prefix(ds.meta_buf[..]) {
            min_head = min(ASF_HEADER_MIN_SIZE, ds.file_size);
        }
        if ds.meta_buf.len < min_head {
            let rem_off = ds.id3_skip_off + ds.meta_buf.len;
            return deck_set_need(ds, rem_off, min_head - ds.meta_buf.len, min(DECK_SOURCE_PROBE_WIN, ds.file_size - rem_off));
        }

        var head: u8[..16] = [];
        let head_n = min(16, ds.meta_buf.len);
        if head_n > 0 {
            head.append(ds.meta_buf[..head_n]);
        }
        if ds.id3_skip_off == 0 && head.len >= 12
            && ((head[0] == 'R' && head[1] == 'I' && head[2] == 'F' && head[3] == 'F')
                || (head[0] == 'R' && head[1] == 'F' && head[2] == '6' && head[3] == '4'))
            && head[8] == 'W' && head[9] == 'A' && head[10] == 'V' && head[11] == 'E' {
            ds.wav_is_rf64 = head[2] == '6' && head[3] == '4';
            ds.io_buf.clear();
            let copy_n = min(DECK_SOURCE_IO_CAP, ds.meta_buf.len);
            ds.io_buf.append(ds.meta_buf[..copy_n]);
            ds.io_win_start = 0;
            ds.io_cursor = 12;
            ds.wav_scan_pos = 12;
            ds.meta_buf.clear();
            ds.phase = DeckPhase.ProbeWavWalk;
            return deck_probe_wav_chunk(ds, dec);
        }

        if head.len >= 12 && head[0] == 'F' && head[1] == 'O' && head[2] == 'R' && head[3] == 'M'
            && head[8] == 'A' && head[9] == 'I' && head[10] == 'F' && (head[11] == 'F' || head[11] == 'C') {
            ds.backend = DeckBackendKind.Aiff;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_aiff_from_meta(ds, dec);
        }

        if head.len >= 4 && head[0] == 'f' && head[1] == 'L' && head[2] == 'a' && head[3] == 'C' {
            ds.io_buf.clear();
            let copy_n = min(DECK_SOURCE_IO_CAP, ds.meta_buf.len);
            ds.io_buf.append(ds.meta_buf[..copy_n]);
            ds.io_win_start = ds.id3_skip_off;
            ds.io_cursor = 4;
            ds.flac_scan_pos = ds.id3_skip_off + 4;
            ds.meta_buf.clear();
            ds.phase = DeckPhase.ProbeFlacWalk;
            return deck_probe_flac_step(ds, dec, ds.io_win_start + ds.io_buf.len, "");
        }

        if (head.len >= 4 && head[0] == 'D' && head[1] == 'S' && head[2] == 'D' && head[3] == ' ')
            || (head.len >= 16 && head[0] == 'F' && head[1] == 'R' && head[2] == 'M' && head[3] == '8'
                && head[12] == 'D' && head[13] == 'S' && head[14] == 'D' && head[15] == ' ') {
                ds.backend = DeckBackendKind.Dsd;
                ds.phase = DeckPhase.ProbeHead;
                return deck_init_dsd_from_meta(ds, dec);
            }

        if head.len >= 4 && head[0] == 'w' && head[1] == 'v' && head[2] == 'p' && head[3] == 'k' {
            ds.backend = DeckBackendKind.WavPack;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_wavpack_from_meta(ds, dec);
        }

        if head.len >= 4 && head[0] == 'M' && head[1] == 'A' && head[2] == 'C' && head[3] == ' ' {
            ds.backend = DeckBackendKind.Ape;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_ape_from_meta(ds, dec);
        }

        if head.len >= 4 && ((head[0] == 'M' && head[1] == 'P' && head[2] == 'C' && head[3] == 'K')
            || (head[0] == 'M' && head[1] == 'P' && head[2] == '+' && (head[3] == 0x07 || head[3] == 0x17))) {
            ds.backend = DeckBackendKind.Mpc;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_mpc_from_meta(ds, dec);
        }

        if ds.id3_skip_off == 0 && ds.meta_buf.len >= 8 && pipeline_has_mp4_magic(ds.meta_buf[..]) {
            ds.io_buf.clear();
            let copy_n = min(DECK_SOURCE_IO_CAP, ds.meta_buf.len);
            ds.io_buf.append(ds.meta_buf[..copy_n]);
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

        if ds.id3_skip_off == 0 && asf_probe(ds.meta_buf[..]) {
            ds.backend = DeckBackendKind.Asf;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_asf_from_meta(ds, dec);
        }

        if head.len >= 4 && head[0] == 'O' && head[1] == 'g' && head[2] == 'g' && head[3] == 'S' {
            ds.backend = DeckBackendKind.Ogg;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_ogg_from_meta(ds, dec);
        }

        if head.len >= 6 && head[0] == kometa_codec::AC3_SYNC_HI && head[1] == kometa_codec::AC3_SYNC_LO
            && (head[5] >> 3) <= 16 {
            ds.backend = DeckBackendKind.Ac3;
            ds.phase = DeckPhase.ProbeHead;
            return deck_init_ac3_from_meta(ds, dec);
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

        // MP3/AAC/AC-3 following trailing garbage past ID3v2
        if ds.id3_skip_off > 0 {
            let mp3_off, _mh, found_mp3 = kometa_codec::mp3_find_sync(ds.meta_buf[..], 0);
            let aac_off, _ah, found_aac = kometa_codec::aac_find_adts_sync(ds.meta_buf[..], 0);
            let ac3_off, _dh, found_ac3 = kometa_codec::ac3_find_sync(ds.meta_buf[..], 0);
            if found_ac3 && (!found_mp3 || ac3_off < mp3_off) && (!found_aac || ac3_off < aac_off) {
                ds.backend = DeckBackendKind.Ac3;
                ds.phase = DeckPhase.ProbeHead;
                return deck_init_ac3_from_meta(ds, dec);
            }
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

    // Continuation reads during ProbeHead
    guard file_offset == ds.id3_skip_off + ds.meta_buf.len else { return deck_mark_failed(ds); }
    let take = min(DECK_SOURCE_META_CAP - ds.meta_buf.len, data.len);
    guard take > 0 else { return deck_mark_failed(ds); }
    ds.meta_buf.append(data[..take]);
    match ds.backend {
        Aiff => { return deck_init_aiff_from_meta(ds, dec); },
        Dsd => { return deck_init_dsd_from_meta(ds, dec); },
        Ac3 => { return deck_init_ac3_from_meta(ds, dec); },
        WavPack => { return deck_init_wavpack_from_meta(ds, dec); },
        Ape => { return deck_init_ape_from_meta(ds, dec); },
        Mpc => { return deck_init_mpc_from_meta(ds, dec); },
        Asf => { return deck_init_asf_from_meta(ds, dec); },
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
    ds.io_buf.resize(keep, 0);
    ds.io_win_start += actual;
    ds.io_cursor = if ds.io_cursor >= actual { ds.io_cursor - actual } else { 0 };
}

fn deck_trim_pcm_skip<D>(dec: D&, out_pcm: f32[:], res: kometa_codec::DecodeResult&) {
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

fn deck_drain_ima4_tail<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    if dec.format == kometa_codec::AudioFormat.Aiff && dec.aiff_ref().ima4_pkt_pos < dec.aiff_ref().ima4_pkt_len {
        var fres = if dec.raw_mode {
            dec.decode_raw_packet(ds.io_buf[0..0], out_pcm)
        } else {
            let drain_end = min(dec.src_pos, ds.io_buf.len);
            if dec.src_pos > drain_end {
                dec.src_pos = drain_end;
            }
            dec.decode_chunk(ds.io_buf[..drain_end], out_pcm)
        };
        if fres.err == kometa_codec::CodecError.OutputBufferTooSmall {
            return fres, DeckSourceStatus.Ready;
        }
        guard fres.err.ok() else { return fres, deck_mark_failed(ds); }
        deck_trim_pcm_skip(dec, out_pcm, fres);
        ds.current_frame += fres.frames_written as! u64;
        if fres.frames_written > 0 {
            return fres, DeckSourceStatus.PcmFrame;
        }
    }
    return deck_mark_eos(ds);
}

fn deck_step_pcm_stream<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:], ba: i64) -> kometa_codec::DecodeResult, DeckSourceStatus {
    guard ba > 0 else { return deck_err_res(ds); }
    loop {
        let cur_file_pos = ds.io_win_start + dec.src_pos;
        if cur_file_pos >= ds.audio_data_end {
            return deck_drain_ima4_tail(ds, dec, out_pcm);
        }

        let valid_end_in_file = min(ds.io_win_start + ds.io_buf.len, ds.audio_data_end);
        let rem_in_buf = valid_end_in_file - cur_file_pos;
        let wav_adpcm_eof = valid_end_in_file >= ds.audio_data_end
            && dec.format == kometa_codec::AudioFormat.Wav
            && (ds.wav_hdr.encoding == kometa_codec::WavSampleEncoding.MsAdpcm || ds.wav_hdr.encoding == kometa_codec::WavSampleEncoding.ImaAdpcm)
            && rem_in_buf >= (if ds.wav_hdr.encoding == kometa_codec::WavSampleEncoding.MsAdpcm { 7 * (ds.wav_hdr.info.channels as i64) } else { 4 * (ds.wav_hdr.info.channels as i64) });
        if rem_in_buf < ba && !wav_adpcm_eof {
            if valid_end_in_file >= ds.audio_data_end {
                return deck_drain_ima4_tail(ds, dec, out_pcm);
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
        var res = dec.decode_chunk(ds.io_buf[..slice_end], out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return deck_drain_ima4_tail(ds, dec, out_pcm);
        }
        deck_trim_pcm_skip(dec, out_pcm, res);
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_step_dsd<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        let valid_end_in_file = min(ds.io_win_start + ds.io_buf.len, ds.audio_data_end);
        let slice_end = max(dec.src_pos, valid_end_in_file - ds.io_win_start);
        let res = dec.decode_chunk(ds.io_buf[..slice_end], out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            return res, DeckSourceStatus.Ready;
        }
        if res.err == kometa_codec::CodecError.NeedMoreInput {
            let win_end = ds.io_win_start + ds.io_buf.len;
            if win_end >= ds.audio_data_end {
                return deck_mark_eos(ds);
            }
            if dec.src_pos > 0 {
                deck_shift_io_prefix(ds, dec.src_pos);
                dec.src_pos = 0;
            }
            guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
            let cur_end = ds.io_win_start + ds.io_buf.len;
            let st = deck_set_need(ds, cur_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - cur_end));
            return kometa_codec::DecodeResult { .. }, st;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return deck_mark_eos(ds);
        }
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_step_flac<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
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

fn deck_step_mp3<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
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

fn deck_step_sliding_chunk<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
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
        if res.frames_written == 0 {
            return deck_mark_eos(ds);
        }
        ds.current_frame += res.frames_written as! u64;
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_step_ac3<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if ds.io_buf.len - dec.src_pos < kometa_codec::AC3_MIN_HEADER_BYTES {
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

        if ds.pending_seek {
            let io_len = ds.io_buf.len;
            var scan: i64 = dec.src_pos;
            var synced = false;
            while scan < io_len {
                let s_off, s_hdr, ok_s = kometa_codec::ac3_find_sync(ds.io_buf[..], scan);
                if !ok_s {
                    break;
                }
                if s_hdr.stream_type == kometa_codec::Ac3StreamType.Dependent {
                    scan = s_off + s_hdr.frame_bytes;
                    continue;
                }
                if s_off > 0 {
                    deck_shift_io_prefix(ds, s_off);
                }
                dec.src_pos = 0;
                dec.data_start_pos = 0;
                ds.pending_seek = false;
                synced = true;
                break;
            }
            if !synced {
                let win_end = ds.io_win_start + ds.io_buf.len;
                if win_end >= ds.file_size {
                    return deck_mark_eos(ds);
                }
                if ds.io_buf.len > 5 {
                    deck_shift_io_prefix(ds, ds.io_buf.len - 5);
                }
                dec.src_pos = 0;
                dec.data_start_pos = 0;
                let st = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - win_end));
                return kometa_codec::DecodeResult { .. }, st;
            }
        }

        let cur_abs = ds.io_win_start + dec.src_pos;
        let rem_file = ds.file_size - cur_abs;
        let rem_slice = ds.io_buf[dec.src_pos..];
        if rem_file <= 128 && rem_slice.len >= 3 && rem_slice[0] == 'T' && rem_slice[1] == 'A' && rem_slice[2] == 'G' {
            return deck_mark_eos(ds);
        }

        // Ensure complete multi-substream E-AC-3 access units stay buffered across window edges.
        let win_end = ds.io_win_start + ds.io_buf.len;
        if dec.format == kometa_codec::AudioFormat.Eac3 && win_end < ds.file_size && rem_slice.len < 16384 {
            let drop = dec.cursor_offset();
            if drop > 0 && dec.rebase_input(drop) {
                deck_shift_io_prefix(ds, drop);
            }
            if ds.io_buf.len < DECK_SOURCE_IO_CAP {
                let st = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - win_end));
                return kometa_codec::DecodeResult { .. }, st;
            }
        }

        return deck_step_sliding_chunk(ds, dec, out_pcm);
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

fn deck_step_mp4_fragment<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if !ds.mp4_has_sample && ds.io_buf.len == 0 {
            let win_end = ds.io_win_start;
            if win_end >= ds.file_size {
                return deck_drain_ima4_tail(ds, dec, out_pcm);
            }
            let st = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - win_end));
            return kometa_codec::DecodeResult { .. }, st;
        }
        let saved_cur = ds.mp4_cur;
        var sample = ds.mp4_cur_sample;
        if !ds.mp4_has_sample {
            var st = Mp4Status.Ok;
            sample, st = ds.mp4_cur.next(ds.io_buf[..]);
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
                return deck_drain_ima4_tail(ds, dec, out_pcm);
            }
            guard st.ok() else { return deck_err_res(ds); }
        }

        var pkt = sample.slice(ds.io_buf[..]);
        if ds.mp4_has_sample && ds.mp4_pkt_off > 0 {
            pkt = pkt[ds.mp4_pkt_off..];
        }
        if pkt.len == 0 {
            ds.mp4_has_sample = false;
            ds.mp4_pkt_off = 0;
            continue;
        }
        var res = dec.decode_raw_packet(pkt, out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            if !ds.mp4_has_sample {
                ds.mp4_cur = saved_cur;
            }
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        if pipeline_is_raw_block_stream(dec.format) && res.bytes_consumed < pkt.len && (res.bytes_consumed > 0 || res.frames_written > 0) {
            ds.mp4_cur_sample = sample;
            ds.mp4_has_sample = true;
            ds.mp4_pkt_off += res.bytes_consumed;
            deck_trim_pcm_skip(dec, out_pcm, res);
            ds.current_frame += res.frames_written as! u64;
            if res.frames_written == 0 {
                continue;
            }
            return res, DeckSourceStatus.PcmFrame;
        }
        ds.mp4_has_sample = false;
        ds.mp4_pkt_off = 0;
        deck_trim_pcm_skip(dec, out_pcm, res);
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_step_mp4<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    if ds.mp4_cur.kind == Mp4CursorKind.Fragment {
        return deck_step_mp4_fragment(ds, dec, out_pcm);
    }
    let out_ch = max(1, dec.stream_info.channels as i64);
    let is_pcm = pipeline_is_raw_block_stream(dec.format);
    let pcm_cap = min(out_pcm.len / out_ch, 1024);
    var acc_frames: i64 = 0;
    var acc_bytes:  i64 = 0;
    loop {
        let saved_cur = ds.mp4_cur;
        var sample = ds.mp4_cur_sample;
        if !ds.mp4_has_sample {
            var st = Mp4Status.Ok;
            sample, st = mp4_next_sample_in_file(ds.mp4_cur, ds.meta_buf[..], ds.file_size);
            if st == Mp4Status.End {
                if acc_frames > 0 {
                    ds.mp4_cur = saved_cur;
                    return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None }, DeckSourceStatus.PcmFrame;
                }
                return deck_drain_ima4_tail(ds, dec, out_pcm);
            }
            guard st.ok() else {
                if acc_frames > 0 {
                    ds.mp4_cur = saved_cur;
                    return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None }, DeckSourceStatus.PcmFrame;
                }
                return deck_err_res(ds);
            }
        }

        let s_len = sample.data.len();
        guard s_len >= 0 && s_len <= DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
        if s_len == 0 {
            ds.mp4_has_sample = false;
            ds.mp4_pkt_off = 0;
            continue;
        }

        let win_end = ds.io_win_start + ds.io_buf.len;
        if sample.data.start < ds.io_win_start || sample.data.end > win_end {
            if !ds.mp4_has_sample {
                ds.mp4_cur = saved_cur;
            }
            if acc_frames > 0 {
                return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None }, DeckSourceStatus.PcmFrame;
            }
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

        let local_s = (sample.data.start - ds.io_win_start) + (if ds.mp4_has_sample { ds.mp4_pkt_off } else { 0 });
        let local_e = sample.data.end - ds.io_win_start;
        if local_s >= local_e {
            ds.mp4_has_sample = false;
            ds.mp4_pkt_off = 0;
            continue;
        }
        let pkt = ds.io_buf[local_s..local_e];
        let rem_out = out_pcm[(acc_frames * out_ch)..];
        var res = dec.decode_raw_packet(pkt, rem_out);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            if !ds.mp4_has_sample {
                ds.mp4_cur = saved_cur;
            }
            if acc_frames > 0 {
                return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None }, DeckSourceStatus.PcmFrame;
            }
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else {
            if acc_frames > 0 {
                ds.mp4_cur = saved_cur;
                return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None }, DeckSourceStatus.PcmFrame;
            }
            return res, deck_mark_failed(ds);
        }
        if is_pcm && res.bytes_consumed < pkt.len && (res.bytes_consumed > 0 || res.frames_written > 0) {
            ds.mp4_cur_sample = sample;
            ds.mp4_has_sample = true;
            ds.mp4_pkt_off += res.bytes_consumed;
            deck_trim_pcm_skip(dec, rem_out, res);
            ds.current_frame += res.frames_written as! u64;
            acc_frames += res.frames_written;
            acc_bytes += res.bytes_consumed;
            if acc_frames == 0 {
                continue;
            }
            return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None }, DeckSourceStatus.PcmFrame;
        }
        ds.mp4_has_sample = false;
        ds.mp4_pkt_off = 0;
        deck_trim_pcm_skip(dec, rem_out, res);
        ds.current_frame += res.frames_written as! u64;
        acc_frames += res.frames_written;
        acc_bytes += res.bytes_consumed;
        if acc_frames == 0 {
            continue;
        }
        if !is_pcm || acc_frames >= pcm_cap {
            return kometa_codec::DecodeResult { bytes_consumed: acc_bytes, frames_written: acc_frames, err: kometa_codec::CodecError.None }, DeckSourceStatus.PcmFrame;
        }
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

fn deck_webm_flush_eof<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    if dec.format == kometa_codec::AudioFormat.Wma && ds.webm_wma_flush {
        ds.webm_wma_flush = false;
        var fres = dec.decode_raw_packet(ds.io_buf[0..0], out_pcm);
        if fres.err == kometa_codec::CodecError.OutputBufferTooSmall {
            ds.webm_wma_flush = true;
            return fres, DeckSourceStatus.Ready;
        }
        guard fres.err.ok() else { return fres, deck_mark_failed(ds); }
        deck_trim_pcm_skip(dec, out_pcm, fres);
        ds.current_frame += fres.frames_written as! u64;
        if fres.frames_written > 0 {
            return fres, DeckSourceStatus.PcmFrame;
        }
    }
    return deck_drain_ima4_tail(ds, dec, out_pcm);
}

fn deck_step_webm<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    let is_block_stream = pipeline_is_raw_block_stream(dec.format);
    loop {
        let saved_cur = ds.webm_cur;
        var sample = ds.webm_cur_sample;
        if !ds.webm_has_sample {
            if ds.io_buf.len == 0 {
                if ds.io_win_start >= ds.file_size {
                    return deck_webm_flush_eof(ds, dec, out_pcm);
                }
                let nst = deck_set_need(ds, ds.io_win_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.io_win_start));
                return kometa_codec::DecodeResult { .. }, nst;
            }

            var st = WebmStatus.Ok;
            sample, st = ds.webm_cur.next_incremental(ds.io_buf[..]);
            if st == WebmStatus.End {
                return deck_webm_flush_eof(ds, dec, out_pcm);
            }
            if st == WebmStatus.NeedMore {
                let win_end = ds.io_win_start + ds.io_buf.len;
                if win_end >= ds.file_size {
                    return deck_webm_flush_eof(ds, dec, out_pcm);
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
                            return deck_webm_flush_eof(ds, dec, out_pcm);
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
        }

        let is_cont = ds.webm_has_sample;
        var pkt = sample.slice(ds.io_buf[..]);
        if is_cont && ds.webm_pkt_off > 0 {
            pkt = pkt[ds.webm_pkt_off..];
        }
        let apply_strip = ds.webm_pkt_off == 0 && ds.webm_info.audio.has_header_stripping();
        let strip_off: i64 = if apply_strip { ds.webm_info.audio.header_strip_len } else { 0 };
        let input_len = pkt.len + strip_off;
        var res = pipeline_webm_decode_sample(ds.webm_info.audio, dec, pkt, out_pcm, apply_strip);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            if !is_cont {
                ds.webm_cur = saved_cur;
            }
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        if dec.format == kometa_codec::AudioFormat.Wma {
            ds.webm_wma_flush = true;
        }

        let wma_more = dec.format == kometa_codec::AudioFormat.Wma && res.bytes_consumed == 0 && res.frames_written > 0;
        let sr_u64: u64 = dec.stream_info.sample_rate;
        let pre_discard_frames = res.frames_written;
        if !wma_more && sample.discard_padding_ns > 0 && res.frames_written > 0 && sr_u64 > 0 && (!is_block_stream || res.bytes_consumed >= input_len) {
            let pad_ns: u64 = sample.discard_padding_ns as! u64;
            let drop_i: i64 = ((pad_ns * sr_u64) / 1_000_000_000) as! i64;
            if drop_i > 0 {
                res.frames_written = if drop_i < res.frames_written { res.frames_written - drop_i } else { 0 };
            }
        }

        var partial = wma_more;
        if wma_more {
            ds.webm_cur_sample = sample;
            ds.webm_has_sample = true;
        } else if is_block_stream && res.bytes_consumed < input_len && (res.bytes_consumed > 0 || res.frames_written > 0) {
            partial = true;
            ds.webm_cur_sample = sample;
            ds.webm_has_sample = true;
            let pkt_adv = if res.bytes_consumed > strip_off { res.bytes_consumed - strip_off } else { 0 };
            ds.webm_pkt_off += pkt_adv;
        } else {
            ds.webm_has_sample = false;
            ds.webm_pkt_off = 0;
        }

        if ds.pending_seek {
            var blk_dur_ns = sample.duration_ns;
            if partial || blk_dur_ns == 0 {
                if pre_discard_frames > 0 && sr_u64 > 0 {
                    blk_dur_ns = ((pre_discard_frames as! u64) * 1_000_000_000) / sr_u64;
                }
            }
            if partial && sr_u64 > 0 && res.frames_written > 0 {
                ds.webm_cur_sample.time_ns += blk_dur_ns;
            }
            if sample.time_ns + blk_dur_ns <= ds.webm_target_ns {
                if !partial && !ds.webm_cur.in_block && ds.webm_cur.scan_pos > 16384 {
                    deck_webm_shift_window(ds, ds.webm_cur.scan_pos);
                }
                continue;
            }
            if sample.time_ns < ds.webm_target_ns && sr_u64 > 0 && res.frames_written > 0 {
                let skip_ns = ds.webm_target_ns - sample.time_ns;
                let skip_f: i64 = ((skip_ns * sr_u64) / 1_000_000_000) as! i64;
                pipeline_trim_front_frames(dec, out_pcm, res, skip_f);
            }
            ds.pending_seek = false;
        }

        if !partial && !ds.webm_cur.in_block && ds.webm_cur.scan_pos > 16384 {
            deck_webm_shift_window(ds, ds.webm_cur.scan_pos);
        }
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written == 0 {
            continue;
        }
        return res, DeckSourceStatus.PcmFrame;
    }
}

fn deck_asf_shift_cursor(ds: DeckSource&, drop: i64) {
    guard drop > 0 && drop <= ds.io_buf.len else { return; }
    deck_shift_io_prefix(ds, drop);
    ds.asf_cur.data_packets_offset = max(0, ds.asf_cur.data_packets_offset - drop);
    if ds.asf_cur.data_end >= 0 {
        ds.asf_cur.data_end = max(0, ds.asf_cur.data_end - drop);
    }
    ds.asf_cur.pkt_pos = max(0, ds.asf_cur.pkt_pos - drop);
    if ds.asf_cur.in_packet {
        ds.asf_cur.pkt_end -= drop;
        ds.asf_cur.pkt_data_end -= drop;
        ds.asf_cur.payload_pos -= drop;
    }
    if ds.asf_cur.in_compressed {
        ds.asf_cur.comp_pos -= drop;
        ds.asf_cur.comp_end -= drop;
    }
}

fn deck_asf_flush_eof<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    if dec.format == kometa_codec::AudioFormat.Wma && ds.asf_need_eof_flush {
        ds.asf_need_eof_flush = false;
        var fres = dec.decode_raw_packet(ds.io_buf[0..0], out_pcm);
        if fres.err == kometa_codec::CodecError.OutputBufferTooSmall {
            ds.asf_need_eof_flush = true;
            return fres, DeckSourceStatus.Ready;
        }
        guard fres.err.ok() else { return fres, deck_mark_failed(ds); }
        deck_trim_pcm_skip(dec, out_pcm, fres);
        ds.current_frame += fres.frames_written as! u64;
        if fres.frames_written > 0 {
            return fres, DeckSourceStatus.PcmFrame;
        }
    }
    return deck_mark_eos(ds);
}

fn deck_step_asf<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    loop {
        if !ds.asf_has_pkt {
            if ds.io_buf.len == 0 && ds.io_win_start >= ds.audio_data_end {
                return deck_asf_flush_eof(ds, dec, out_pcm);
            }
            let pkt_n, st = ds.asf_cur.next_incremental(ds.io_buf[..]);
            if st == AsfStatus.NeedMore {
                let win_end = ds.io_win_start + ds.io_buf.len;
                if win_end >= ds.audio_data_end {
                    return deck_asf_flush_eof(ds, dec, out_pcm);
                }
                if !ds.asf_cur.in_packet && !ds.asf_cur.in_compressed && ds.asf_cur.pkt_pos > 0 {
                    deck_asf_shift_cursor(ds, min(ds.asf_cur.pkt_pos, ds.io_buf.len));
                }
                guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
                let nst = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - win_end));
                return kometa_codec::DecodeResult { .. }, nst;
            }
            if st == AsfStatus.End {
                let win_end = ds.io_win_start + ds.io_buf.len;
                let pkt_limit_done = ds.asf_cur.total_packets > 0 && ds.asf_cur.pkt_idx >= ds.asf_cur.total_packets;
                let live_need_more = win_end < ds.audio_data_end
                    && !pkt_limit_done
                    && (ds.asf_cur.data_end < 0 || ds.asf_cur.total_packets == 0)
                    && ds.asf_cur.pkt_pos >= ds.io_buf.len;
                if live_need_more {
                    ds.asf_cur.done = false;
                    if !ds.asf_cur.in_packet && !ds.asf_cur.in_compressed && ds.asf_cur.pkt_pos > 0 {
                        deck_asf_shift_cursor(ds, min(ds.asf_cur.pkt_pos, ds.io_buf.len));
                    }
                    guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_err_res(ds); }
                    let nst = deck_set_need(ds, win_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - win_end));
                    return kometa_codec::DecodeResult { .. }, nst;
                }
                return deck_asf_flush_eof(ds, dec, out_pcm);
            }
            guard st.ok() else { return deck_err_res(ds); }
            ds.asf_pkt = pkt_n;
            ds.asf_has_pkt = true;
            ds.asf_pkt_off = 0;
        }

        let full_pkt = ds.asf_pkt.slice(ds.asf_cur, ds.io_buf[..]);
        if ds.asf_pkt_off >= full_pkt.len {
            ds.asf_has_pkt = false;
            ds.asf_pkt_off = 0;
            continue;
        }
        let pkt_slice = if ds.asf_pkt_off > 0 { full_pkt[ds.asf_pkt_off..] } else { full_pkt };
        var res = dec.decode_raw_packet(pkt_slice, out_pcm);
        if res.err == kometa_codec::CodecError.OutputBufferTooSmall {
            return res, DeckSourceStatus.Ready;
        }
        guard res.err.ok() else { return res, deck_mark_failed(ds); }
        if dec.format == kometa_codec::AudioFormat.Wma {
            ds.asf_need_eof_flush = true;
        }
        if dec.format == kometa_codec::AudioFormat.Wma && res.bytes_consumed == 0 && res.frames_written > 0 {
            deck_trim_pcm_skip(dec, out_pcm, res);
            ds.current_frame += res.frames_written as! u64;
            if res.frames_written == 0 {
                continue;
            }
            return res, DeckSourceStatus.PcmFrame;
        }
        if res.bytes_consumed > 0 && res.bytes_consumed < pkt_slice.len {
            ds.asf_pkt_off += res.bytes_consumed;
            deck_trim_pcm_skip(dec, out_pcm, res);
            ds.current_frame += res.frames_written as! u64;
            if res.frames_written == 0 {
                continue;
            }
            return res, DeckSourceStatus.PcmFrame;
        }
        ds.asf_has_pkt = false;
        ds.asf_pkt_off = 0;
        deck_trim_pcm_skip(dec, out_pcm, res);
        ds.current_frame += res.frames_written as! u64;
        if res.frames_written > 0 {
            return res, DeckSourceStatus.PcmFrame;
        }
    }
}

// ---- Chunked seek & bisection state machines -------------------------------

fn deck_seek_flac_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }

    if ds.phase == DeckPhase.SeekFlacBisect {
        let sync_off, hdr, consumed, found = kometa_codec::flac_find_sync(dec.flac_ref(), ds.io_buf[..], 0, ds.io_buf.len);
        if !found {
            let have_end = ds.io_win_start + ds.io_buf.len;
            if ds.io_buf.len < DECK_SOURCE_BISECT_WIN && have_end < ds.bisect_hi {
                let want_rem = min(DECK_SOURCE_BISECT_WIN - ds.io_buf.len, ds.bisect_hi - have_end);
                return deck_set_need(ds, have_end, 1, want_rem);
            }
            ds.bisect_hi = ds.bisect_win_off;
        } else {
            let fs = kometa_codec::flac_frame_start_sample(dec.flac_ref(), hdr);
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
    let io_len = ds.io_buf.len;
    var scan:     i64 = 0;
    var best_off: i64 = 0;
    var bst = DeckBisectSampleState { best_sample: ds.bisect_best_sample };
    var found_exact = false;

    while scan < io_len {
        let sync_off, hdr, consumed, ok = kometa_codec::flac_find_sync(dec.flac_ref(), ds.io_buf[..], scan, io_len);
        if !ok {
            break;
        }
        let fs = kometa_codec::flac_frame_start_sample(dec.flac_ref(), hdr);
        if fs <= ds.bisect_target {
            best_off = sync_off;
            bst.best_sample = fs;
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
            ds.bisect_best_sample = bst.best_sample;
        }
        if ds.io_buf.len < DECK_SOURCE_IO_CAP {
            let rem = min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - have_end);
            return deck_set_need(ds, have_end, 1, rem);
        }
    }

    deck_shift_io_prefix(ds, best_off);
    ds.io_cursor = 0;
    let _ = dec.flush_raw_state();
    dec.seek_skip_frames = if ds.bisect_target > bst.best_sample {
        (ds.bisect_target - bst.best_sample) as! i64
    } else {
        0
    };
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

fn deck_seek_ogg_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let target_gran = if ds.bisect_target <= 0xFFFF_FFFF_FFFF_FFFF - ds.ogg_pre_skip {
        ds.bisect_target + ds.ogg_pre_skip
    } else {
        0xFFFF_FFFF_FFFF_FFFF
    };

    if ds.phase == DeckPhase.SeekOggBisect {
        let io_len = ds.io_buf.len;
        var pos:        i64  = 0;
        var found_page: bool = false;
        var p_off:      i64  = 0;
        var p_len:      i64  = 0;
        var p_flags:    u8   = 0;
        var p_st = DeckBisectSampleState {};

        while pos < io_len {
            let o, l, f, g, ok = kometa_codec::ogg_scan_next_page(
                ds.io_buf[..], pos, io_len, ds.ogg_serial, ds.ogg_has_serial, true,
            );
            if !ok {
                break;
            }
            if g != kometa_codec::OGG_PKT_UNSET_GRAN {
                p_off = o;
                p_len = l;
                p_flags = f;
                p_st.page_gran = g;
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
            if p_st.page_gran <= target_gran {
                if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) == 0 {
                    ds.bisect_best_off = ds.bisect_win_off + p_off;
                    ds.bisect_best_sample = p_st.page_gran;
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
    let fin_io_len = ds.io_buf.len;
    var scan:           i64 = 0;
    var best_start_off: i64 = 0;
    var last_clean_off: i64 = 0;
    var ost = DeckBisectSampleState {
        best_sample: ds.bisect_best_sample,
        prev_clean:  ds.bisect_best_sample,
        prev_page:   ds.bisect_best_sample,
    };
    var settled = false;

    while scan < fin_io_len {
        let p_off, p_len, p_flags, p_gran, ok = kometa_codec::ogg_scan_next_page(
            ds.io_buf[..], scan, fin_io_len, ds.ogg_serial, ds.ogg_has_serial, true,
        );
        if !ok {
            break;
        }
        if p_gran == kometa_codec::OGG_PKT_UNSET_GRAN {
            if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) == 0 {
                last_clean_off = p_off;
                ost.prev_clean = ost.prev_page;
            }
            scan = p_off + p_len;
            continue;
        }
        if p_gran <= target_gran {
            if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) == 0 {
                last_clean_off = p_off;
                ost.prev_clean = ost.prev_page;
            }
            best_start_off = p_off + p_len;
            ost.best_sample = p_gran;
            ost.prev_page = p_gran;
            scan = p_off + p_len;
            continue;
        }
        if (p_flags & kometa_codec::OGG_PKT_FLAG_CONT) != 0 {
            best_start_off = last_clean_off;
            ost.best_sample = ost.prev_clean;
        } else {
            best_start_off = p_off;
            ost.best_sample = ost.prev_page;
        }
        settled = true;
        break;
    }

    let have_end = ds.io_win_start + ds.io_buf.len;
    if !settled && have_end < ds.file_size {
        if last_clean_off > 0 {
            deck_shift_io_prefix(ds, last_clean_off);
            ds.bisect_best_sample = ost.prev_clean;
        } else if scan > 0 {
            deck_shift_io_prefix(ds, scan);
            ds.bisect_best_sample = ost.prev_page;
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
    if dec.format == kometa_codec::AudioFormat.OggOpus && ost.best_sample < ds.ogg_pre_skip {
        dec.opus_ref().skip_remaining = (ds.ogg_pre_skip - ost.best_sample) as! i64;
    }
    let landed_pcm: u64 = if ost.best_sample > ds.ogg_pre_skip { ost.best_sample - ds.ogg_pre_skip } else { 0 };
    dec.seek_skip_frames = if ds.bisect_target > landed_pcm {
        (ds.bisect_target - landed_pcm) as! i64
    } else {
        0
    };
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

fn deck_seek_mp3_preroll_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let have_end = ds.io_win_start + ds.io_buf.len;
    let target_end = min(ds.file_size, ds.mp3_seek_target + 4096);
    if have_end < target_end && ds.io_buf.len < DECK_SOURCE_BISECT_WIN {
        return deck_set_need(ds, have_end, 1, target_end - have_end);
    }

    let s0, _h0, ok0 = kometa_codec::mp3_find_sync(ds.io_buf[..], 0);
    guard ok0 else { return deck_mark_failed(ds); }

    let _ = dec.flush_raw_state();
    dec.mp3_ref().last_header = ds.mp3_hdr;
    dec.mp3_ref().xing = ds.mp3_xing;

    var scratch: f32[2304] = [0.0; 2304];
    let io_len = ds.io_buf.len;
    var cur = s0;
    let target_local = max(0, ds.mp3_seek_target - ds.io_win_start);
    while cur < target_local && cur + 4 <= io_len {
        let fh, ferr = kometa_codec::mp3_parse_header(ds.io_buf[cur..]);
        if !ferr.ok() || cur + fh.frame_bytes > io_len {
            break;
        }
        let next_pos = cur + fh.frame_bytes;
        if next_pos <= target_local {
            let _ = dec.mp3_ref().decode_frame(ds.io_buf[cur..next_pos], scratch[..]);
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

fn deck_seek_wavpack_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }

    if ds.phase == DeckPhase.SeekWavPackBisect {
        let sync_off, hdr, ok = kometa_codec::wv_find_sync(ds.io_buf[..], 0);
        if !ok {
            let have_end = ds.io_win_start + ds.io_buf.len;
            if ds.io_buf.len < DECK_SOURCE_BISECT_WIN && have_end < ds.bisect_hi {
                return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_BISECT_WIN - ds.io_buf.len, ds.bisect_hi - have_end));
            }
            ds.bisect_hi = ds.bisect_win_off;
        } else {
            var init_off = sync_off;
            var init_hdr = hdr;
            var found_init = init_hdr.is_initial && init_hdr.block_samples > 0;
            if !found_init {
                let io_len = ds.io_buf.len;
                var scan_off = sync_off + init_hdr.block_bytes;
                while scan_off + kometa_codec::WV_HEADER_BYTES <= io_len {
                    let nhdr, nerr = kometa_codec::wv_parse_block_header(ds.io_buf[scan_off..]);
                    if !nerr.ok() { break; }
                    if nhdr.is_initial && nhdr.block_samples > 0 {
                        init_off = scan_off;
                        init_hdr = nhdr;
                        found_init = true;
                        break;
                    }
                    scan_off += nhdr.block_bytes;
                }
            }
            if !found_init {
                let have_end = ds.io_win_start + ds.io_buf.len;
                if ds.io_buf.len < DECK_SOURCE_BISECT_WIN && have_end < ds.bisect_hi {
                    return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_BISECT_WIN - ds.io_buf.len, ds.bisect_hi - have_end));
                }
                ds.bisect_hi = ds.bisect_win_off;
            } else if init_hdr.block_index <= ds.bisect_target {
                ds.bisect_best_off = ds.bisect_win_off + init_off;
                ds.bisect_best_sample = init_hdr.block_index;
                ds.bisect_lo = ds.bisect_win_off + init_off + init_hdr.block_bytes;
            } else {
                ds.bisect_hi = ds.bisect_win_off + init_off;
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

        ds.phase = DeckPhase.SeekWavPackFinish;
        ds.io_buf.clear();
        ds.io_win_start = ds.bisect_best_off;
        ds.io_cursor = 0;
        return deck_set_need(ds, ds.bisect_best_off, 1, min(DECK_SOURCE_PROBE_WIN, ds.file_size - ds.bisect_best_off));
    }

    // Phase: SeekWavPackFinish
    let fin_io_len = ds.io_buf.len;
    var scan:     i64 = 0;
    var best_off: i64 = 0;
    var wst = DeckBisectSampleState { best_sample: ds.bisect_best_sample };
    var settled = false;
    var hit_tag = false;

    while scan + kometa_codec::WV_HEADER_BYTES <= fin_io_len {
        if kometa_codec::wv_is_trailing_tag(ds.io_buf[scan..]) {
            hit_tag = true;
            break;
        }
        let hdr, herr = kometa_codec::wv_parse_block_header(ds.io_buf[scan..]);
        if !herr.ok() {
            if herr == kometa_codec::CodecError.NeedMoreInput {
                break;
            }
            let next_off, _, found = kometa_codec::wv_find_sync(ds.io_buf[..], scan + 1);
            if !found { break; }
            scan = next_off;
            continue;
        }
        if scan + hdr.block_bytes > fin_io_len {
            break;
        }
        if !hdr.is_initial || hdr.block_samples == 0 {
            scan += hdr.block_bytes;
            continue;
        }
        var fbytes = hdr.block_bytes;
        var cur_off = scan + hdr.block_bytes;
        var cur_final = hdr.is_final;
        var need_more_blk = false;
        while !cur_final {
            if cur_off + kometa_codec::WV_HEADER_BYTES > fin_io_len {
                need_more_blk = true;
                break;
            }
            let chdr, cherr = kometa_codec::wv_parse_block_header(ds.io_buf[cur_off..]);
            if !cherr.ok() || cur_off + chdr.block_bytes > fin_io_len {
                need_more_blk = true;
                break;
            }
            fbytes += chdr.block_bytes;
            cur_off += chdr.block_bytes;
            cur_final = chdr.is_final;
        }
        if need_more_blk {
            break;
        }
        let fend = hdr.block_index + hdr.block_samples;
        if fend > ds.bisect_target {
            best_off = scan;
            wst.best_sample = hdr.block_index;
            settled = true;
            break;
        }
        best_off = scan + fbytes;
        wst.best_sample = fend;
        scan += fbytes;
    }

    let have_end = ds.io_win_start + ds.io_buf.len;
    if !settled && !hit_tag && have_end < ds.file_size {
        if scan > 0 {
            deck_shift_io_prefix(ds, scan);
            ds.bisect_best_off = ds.io_win_start;
            ds.bisect_best_sample = wst.best_sample;
        }
        guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_mark_failed(ds); }
        let rem = min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - have_end);
        return deck_set_need(ds, have_end, 1, rem);
    }

    if !settled && (hit_tag || ds.io_win_start + best_off >= ds.file_size) {
        let _ = dec.flush_raw_state();
        dec.src_pos = 0;
        dec.data_start_pos = 0;
        ds.current_frame = ds.bisect_target;
        ds.io_buf.clear();
        ds.io_win_start = ds.file_size;
        ds.phase = DeckPhase.Eos;
        ds.need_req = ReadNeed { .. };
        return DeckSourceStatus.Ready;
    }

    deck_shift_io_prefix(ds, best_off);
    ds.io_cursor = 0;
    let _ = dec.flush_raw_state();
    dec.src_pos = 0;
    dec.data_start_pos = 0;
    dec.seek_skip_frames = if ds.bisect_target > wst.best_sample {
        (ds.bisect_target - wst.best_sample) as! i64
    } else {
        0
    };
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

fn deck_seek_mpc_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let have_end = ds.io_win_start + ds.io_buf.len;
    let at_eof = have_end >= ds.file_size;

    if dec.mpc_ref().header.version == kometa_codec::MpcVersion.Sv8 {
        let end_off = if at_eof { kometa_codec::mpc_strip_trailing_tags(ds.io_buf[..], ds.io_cursor) } else { ds.io_buf.len };
        while ds.io_cursor < end_off {
            let ck, cerr = kometa_codec::mpc_read_sv8_chunk(ds.io_buf[..], ds.io_cursor, end_off);
            if cerr == kometa_codec::CodecError.NeedMoreInput {
                break;
            }
            guard cerr.ok() else { return deck_mark_failed(ds); }
            if ck.tag0 == 'S' && ck.tag1 == 'E' {
                let _ = dec.flush_raw_state();
                dec.mpc_ref().eos = true;
                dec.mpc_ref().emitted_samples = ds.track_info.total_frames;
                dec.src_pos = 0;
                ds.current_frame = ds.bisect_target;
                ds.io_buf.clear();
                ds.io_win_start = ds.file_size;
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            if ck.tag0 == 'A' && ck.tag1 == 'P' {
                if ds.mpc_seek_cur_ap == ds.mpc_seek_target_ap {
                    let fpp = dec.mpc_ref().header.frames_per_packet;
                    let pkt_samples: u64 = (fpp * kometa_codec::MPC_FRAME_SAMPLES) as! u64;
                    let landed_raw = ds.mpc_seek_cur_ap * pkt_samples;
                    let landed = if landed_raw > dec.mpc_ref().header.beg_silence { landed_raw - dec.mpc_ref().header.beg_silence } else { 0 };
                    let _ = dec.flush_raw_state();
                    dec.mpc_ref().header.data_offset = 0;
                    dec.mpc_ref().skip_samples = if dec.mpc_ref().header.beg_silence > landed_raw { dec.mpc_ref().header.beg_silence - landed_raw } else { 0 };
                    dec.mpc_ref().emitted_samples = landed;
                    deck_shift_io_prefix(ds, ck.chunk_off);
                    ds.io_cursor = 0;
                    dec.mpc_ref().byte_pos = 0;
                    dec.mpc_ref().ap_chunk_off = ck.payload_off - ck.chunk_off;
                    dec.mpc_ref().ap_chunk_end = ck.chunk_end - ck.chunk_off;
                    dec.mpc_ref().ap_bit_pos = 0;
                    dec.mpc_ref().ap_frame_rem = fpp;
                    dec.src_pos = 0;
                    dec.data_start_pos = 0;
                    dec.seek_skip_frames = if ds.bisect_target > landed { (ds.bisect_target - landed) as! i64 } else { 0 };
                    ds.current_frame = ds.bisect_target;
                    return deck_mark_ready(ds);
                }
                ds.mpc_seek_cur_ap += 1;
            }
            ds.io_cursor = ck.chunk_end;
        }
        if at_eof {
            let _ = dec.flush_raw_state();
            dec.mpc_ref().eos = true;
            dec.src_pos = 0;
            ds.current_frame = ds.bisect_target;
            ds.io_buf.clear();
            ds.io_win_start = ds.file_size;
            ds.phase = DeckPhase.Eos;
            ds.need_req = ReadNeed { .. };
            return DeckSourceStatus.Ready;
        }
        if ds.io_cursor > 0 {
            deck_shift_io_prefix(ds, ds.io_cursor);
        }
        guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_mark_failed(ds); }
        return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - have_end));
    }

    // Musepack SV7 frame bit-length scan
    let end_off = if at_eof { kometa_codec::mpc_strip_trailing_tags(ds.io_buf[..], 0) } else { ds.io_buf.len };
    let total_bits = end_off * 8;
    while ds.mpc_seek_cur_ap < ds.mpc_seek_target_ap {
        let br_tmp, ok_s = kometa_codec::sv7_seek_abs_bit(0, ds.mpc_seek_bit_off, ds.io_buf[..], end_off);
        if !ok_s { break; }
        var br = br_tmp;
        let fl_u, ok_f = br.read_u32(ds.io_buf[..], end_off, 20);
        if !ok_f { break; }
        let next_bit = ds.mpc_seek_bit_off + 20 + fl_u;
        if next_bit > total_bits { break; }
        ds.mpc_seek_bit_off = next_bit;
        ds.mpc_seek_cur_ap += 1;
    }

    if ds.mpc_seek_cur_ap < ds.mpc_seek_target_ap {
        if at_eof {
            let _ = dec.flush_raw_state();
            dec.mpc_ref().eos = true;
            dec.src_pos = 0;
            ds.current_frame = ds.bisect_target;
            ds.io_buf.clear();
            ds.io_win_start = ds.file_size;
            ds.phase = DeckPhase.Eos;
            ds.need_req = ReadNeed { .. };
            return DeckSourceStatus.Ready;
        }
        let drop = (ds.mpc_seek_bit_off >> 5) * 4;
        if drop > 0 {
            deck_shift_io_prefix(ds, drop);
            ds.mpc_seek_bit_off -= drop * 8;
        }
        guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_mark_failed(ds); }
        return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.file_size - have_end));
    }

    let drop = (ds.mpc_seek_bit_off >> 5) * 4;
    if drop > 0 {
        deck_shift_io_prefix(ds, drop);
        ds.mpc_seek_bit_off -= drop * 8;
    }
    let landed = ds.mpc_seek_target_ap * (kometa_codec::MPC_FRAME_SAMPLES as u64);
    let _ = dec.flush_raw_state();
    dec.mpc_ref().header.data_offset = 0;
    dec.mpc_ref().byte_pos = ds.mpc_seek_bit_off >> 3;
    dec.mpc_ref().sv7_bit_pos = ds.mpc_seek_bit_off;
    dec.mpc_ref().sv7_frame_idx = ds.mpc_seek_target_ap;
    dec.mpc_ref().emitted_samples = landed;
    dec.src_pos = 0;
    dec.data_start_pos = 0;
    dec.seek_skip_frames = if ds.bisect_target > landed { (ds.bisect_target - landed) as! i64 } else { 0 };
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

fn deck_seek_asf_step<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
    guard deck_append_io_window(ds, file_offset, data) else { return deck_mark_failed(ds); }
    let have_end = ds.io_win_start + ds.io_buf.len;

    if ds.asf_seek_phase == 0 {
        let ck = asf_save_cursor(ds.asf_cur);
        let first_pkt, first_st = ds.asf_cur.next_incremental(ds.io_buf[..]);
        asf_restore_cursor(ds.asf_cur, ck);
        if first_st == AsfStatus.NeedMore && have_end < ds.audio_data_end {
            guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_mark_failed(ds); }
            return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - have_end));
        }
        if first_st == AsfStatus.Ok && first_pkt.pts_ms > ds.asf_seek_target_ms && ds.asf_seek_pkt_idx > 0 {
            let prev_pkt = if ds.asf_seek_pkt_idx > 4 { ds.asf_seek_pkt_idx - 4 } else { 0 };
            let pkt_sz_i64: i64 = ds.asf_info.file_props.max_packet_size;
            let win_off = ds.audio_data_start + ((prev_pkt as i64) * pkt_sz_i64);
            ds.asf_seek_pkt_idx = prev_pkt;
            ds.io_buf.clear();
            ds.io_win_start = win_off;
            ds.io_cursor = 0;
            deck_open_asf_cursor_at(ds, win_off, prev_pkt);
            return deck_set_need(ds, win_off, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - win_off));
        }
        ds.asf_seek_phase = 1;
    }

    var best_ckpt = asf_save_cursor(ds.asf_cur);
    var best_st = DeckBisectSampleState {};

    loop {
        let prev_ckpt = asf_save_cursor(ds.asf_cur);
        let pkt, st = ds.asf_cur.next_incremental(ds.io_buf[..]);
        if st == AsfStatus.End {
            let pkt_limit_done = ds.asf_cur.total_packets > 0 && ds.asf_cur.pkt_idx >= ds.asf_cur.total_packets;
            let live_need_more = have_end < ds.audio_data_end
                && !pkt_limit_done
                && (ds.asf_cur.data_end < 0 || ds.asf_cur.total_packets == 0)
                && ds.asf_cur.pkt_pos >= ds.io_buf.len;
            if live_need_more {
                if best_st.found && !best_ckpt.reasm_active {
                    asf_restore_cursor(ds.asf_cur, best_ckpt);
                    if best_ckpt.pkt_pos > 0 {
                        deck_asf_shift_cursor(ds, best_ckpt.pkt_pos);
                    }
                } else if !best_st.found && !ds.asf_cur.in_packet && !ds.asf_cur.in_compressed && ds.asf_cur.pkt_pos > 0 {
                    ds.asf_cur.done = false;
                    deck_asf_shift_cursor(ds, ds.asf_cur.pkt_pos);
                } else {
                    ds.asf_cur.done = false;
                }
                if ds.io_buf.len < DECK_SOURCE_IO_CAP {
                    return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - have_end));
                }
            }
            if best_st.found {
                asf_restore_cursor(ds.asf_cur, best_ckpt);
            }
            break;
        }
        if st == AsfStatus.NeedMore {
            if have_end < ds.audio_data_end {
                if best_st.found && !best_ckpt.reasm_active {
                    asf_restore_cursor(ds.asf_cur, best_ckpt);
                    if best_ckpt.pkt_pos > 0 {
                        deck_asf_shift_cursor(ds, best_ckpt.pkt_pos);
                        return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - have_end));
                    }
                    if ds.io_buf.len < DECK_SOURCE_IO_CAP {
                        return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - have_end));
                    }
                    break;
                }
                if !best_st.found && !ds.asf_cur.in_packet && !ds.asf_cur.in_compressed && ds.asf_cur.pkt_pos > 0 {
                    deck_asf_shift_cursor(ds, ds.asf_cur.pkt_pos);
                }
                guard ds.io_buf.len < DECK_SOURCE_IO_CAP else { return deck_mark_failed(ds); }
                return deck_set_need(ds, have_end, 1, min(DECK_SOURCE_IO_CAP - ds.io_buf.len, ds.audio_data_end - have_end));
            }
            if best_st.found {
                asf_restore_cursor(ds.asf_cur, best_ckpt);
                break;
            }
            let _ = dec.flush_raw_state();
            ds.asf_has_pkt = false;
            ds.asf_pkt_off = 0;
            ds.asf_need_eof_flush = false;
            ds.current_frame = ds.bisect_target;
            ds.io_buf.clear();
            ds.io_win_start = ds.audio_data_end;
            ds.phase = DeckPhase.Eos;
            ds.need_req = ReadNeed { .. };
            return DeckSourceStatus.Ready;
        }
        guard st.ok() else { return deck_mark_failed(ds); }
        if pkt.pts_ms <= ds.asf_seek_target_ms {
            if !best_st.found || pkt.pts_ms >= best_st.best_sample {
                best_ckpt = prev_ckpt;
                best_st.best_sample = pkt.pts_ms;
                best_st.found = true;
            }
        } else {
            if best_st.found {
                asf_restore_cursor(ds.asf_cur, best_ckpt);
            } else {
                asf_restore_cursor(ds.asf_cur, prev_ckpt);
            }
            break;
        }
    }

    let _ = dec.flush_raw_state();
    ds.asf_has_pkt = false;
    ds.asf_pkt_off = 0;
    ds.asf_need_eof_flush = false;
    ds.pending_seek = false;
    if dec.format != kometa_codec::AudioFormat.Wma && best_st.found && ds.track_info.sample_rate > 0 {
        let landed_f = deck_ms_to_frames(best_st.best_sample, ds.track_info.sample_rate);
        dec.seek_skip_frames = if ds.bisect_target > landed_f { (ds.bisect_target - landed_f) as! i64 } else { 0 };
    }
    ds.current_frame = ds.bisect_target;
    return deck_mark_ready(ds);
}

// ---- Public Sans-IO driver entrypoints -------------------------------------

// Supplies a byte chunk starting at `file_offset` fulfilling `ds.need()`.
//
// Example:
//   let st = ds.feed_read(dec, nd.offset, chunk[..read_len]);
fn feed_read<D>(ds: DeckSource&, dec: D&, file_offset: i64, data: const u8[:]) -> DeckSourceStatus {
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
        SeekAsfWindow => { return deck_seek_asf_step(ds, dec, file_offset, data); },
        SeekWavPackBisect => { return deck_seek_wavpack_step(ds, dec, file_offset, data); },
        SeekWavPackFinish => { return deck_seek_wavpack_step(ds, dec, file_offset, data); },
        SeekMpcScan => { return deck_seek_mpc_step(ds, dec, file_offset, data); },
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
fn step<D>(ds: DeckSource&, dec: D&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, DeckSourceStatus {
    if ds.phase == DeckPhase.Eos {
        return kometa_codec::DecodeResult { .. }, DeckSourceStatus.Eos;
    }
    guard ds.ready && ds.phase == DeckPhase.Streaming else {
        return kometa_codec::DecodeResult { err: kometa_codec::CodecError.InvalidHeader }, DeckSourceStatus.Error;
    }
    match ds.backend {
        Wav => { return deck_step_pcm_stream(ds, dec, out_pcm, ds.wav_hdr.block_align); },
        Aiff => { return deck_step_pcm_stream(ds, dec, out_pcm, dec.aiff_ref().header.block_align); },
        Dsd => { return deck_step_dsd(ds, dec, out_pcm); },
        Flac => { return deck_step_flac(ds, dec, out_pcm); },
        Mp3 => { return deck_step_mp3(ds, dec, out_pcm); },
        Ogg => { return deck_step_sliding_chunk(ds, dec, out_pcm); },
        AacAdts => { return deck_step_sliding_chunk(ds, dec, out_pcm); },
        Ac3 => { return deck_step_ac3(ds, dec, out_pcm); },
        WavPack => { return deck_step_sliding_chunk(ds, dec, out_pcm); },
        Ape => { return deck_step_sliding_chunk(ds, dec, out_pcm); },
        Mpc => { return deck_step_sliding_chunk(ds, dec, out_pcm); },
        Mp4 => { return deck_step_mp4(ds, dec, out_pcm); },
        Webm => { return deck_step_webm(ds, dec, out_pcm); },
        Asf => { return deck_step_asf(ds, dec, out_pcm); },
        None => { return deck_err_res(ds); },
    }
}

// Initiates a seek to 0-based output frame `target_frame`.
// Returns `Ready`, `NeedRead` (pump `need()` -> `feed_read`), or `Error`.
//
// Example:
//   let sst = ds.seek_to_frame(dec, 48000);
fn seek_to_frame<D>(ds: DeckSource&, dec: D&, target_frame: u64) -> DeckSourceStatus {
    guard ds.ready && dec.ready else { return deck_mark_failed(ds); }
    var target = target_frame;
    if ds.track_info.total_frames > 0 && target > ds.track_info.total_frames {
        target = ds.track_info.total_frames;
    }

    match ds.backend {
        Wav => {
            let landed, byte_off, err = dec.wav_ref().seek_to_frame(target);
            guard err.ok() else { return deck_mark_failed(ds); }
            let file_off = min(ds.audio_data_end, ds.audio_data_start + byte_off);
            dec.wav_ref().bytes_read = (file_off - ds.audio_data_start) as! u64;
            dec.src_pos = 0;
            dec.seek_skip_frames = 0;
            ds.current_frame = landed;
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

        Aiff => {
            let landed, byte_off, err = dec.aiff_ref().seek_to_frame(target);
            guard err.ok() else { return deck_mark_failed(ds); }
            let file_off = min(ds.audio_data_end, ds.audio_data_start + byte_off);
            dec.aiff_ref().bytes_read = (file_off - ds.audio_data_start) as! u64;
            dec.src_pos = 0;
            dec.seek_skip_frames = if target > landed { (target - landed) as! i64 } else { 0 };
            ds.current_frame = target;
            ds.io_buf.clear();
            ds.io_win_start = file_off;
            ds.io_cursor = 0;
            if file_off >= ds.audio_data_end {
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            ds.phase = DeckPhase.Streaming;
            return deck_set_need(ds, file_off, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - file_off));
        },

        Dsd => {
            let actual, byte_off, err = dec.dsd_ref().seek_to_frame(target);
            guard err.ok() else { return deck_mark_failed(ds); }
            let file_off = min(ds.audio_data_end, ds.audio_data_start + byte_off);
            dec.src_pos = 0;
            dec.seek_skip_frames = 0;
            ds.current_frame = actual;
            ds.io_buf.clear();
            ds.io_win_start = file_off;
            ds.io_cursor = 0;
            if (ds.track_info.total_frames > 0 && actual >= ds.track_info.total_frames) || file_off >= ds.audio_data_end {
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            ds.phase = DeckPhase.Streaming;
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
            var fst = DeckBisectSampleState {};

            if dec.flac_ref().seektable_len > 0 && ds.file_size > ds.audio_data_start {
                let max_rel_off: u64 = (ds.file_size - ds.audio_data_start) as! u64;
                var sp_lo: i64 = 0;
                var sp_hi: i64 = dec.flac_ref().seektable_len;
                while sp_lo + 1 < sp_hi {
                    let mid_sp = sp_lo + ((sp_hi - sp_lo) >> 1);
                    if dec.flac_ref().seektable[mid_sp].sample_number <= target {
                        sp_lo = mid_sp;
                    } else {
                        sp_hi = mid_sp;
                    }
                }
                let sp = dec.flac_ref().seektable[sp_lo];
                if sp.sample_number <= target && sp.stream_offset < max_rel_off {
                    let sp_abs = ds.audio_data_start + (sp.stream_offset as! i64);
                    lo = sp_abs;
                    best_off = sp_abs;
                    fst.best_sample = sp.sample_number;
                }
                if sp_lo + 1 < dec.flac_ref().seektable_len {
                    let sp_next = dec.flac_ref().seektable[sp_lo + 1];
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
            ds.bisect_best_sample = fst.best_sample;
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
                    dec.opus_ref().skip_remaining = dec.opus_ref().head.pre_skip;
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
                dec.mp3_ref().last_header = ds.mp3_hdr;
                dec.mp3_ref().xing = ds.mp3_xing;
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
                let pre: u64 = dec.opus_ref().head.pre_skip;
                dec.opus_ref().skip_remaining = if landed_f < pre { (pre - landed_f) as! i64 } else { 0 };
            }
            dec.seek_skip_frames = if target > landed_f { (target - landed_f) as! i64 } else { 0 };
            ds.mp4_has_sample = false;
            ds.mp4_pkt_off = 0;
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
            let preroll_ns: u64 = if ds.webm_info.audio.codec == WebmAudioCodec.Opus {
                ds.webm_info.audio.seek_pre_roll_ns
            } else {
                0
            };
            let seek_ns: u64 = if target_ns > preroll_ns { target_ns - preroll_ns } else { 0 };
            let seek_ticks = seek_ns / scale_ns;

            var jump_off = ds.audio_data_start;
            if ds.webm_cues_in_meta.len() > 0 {
                let cues_slice = ds.webm_cues_in_meta.slice(ds.meta_buf[..]);
                let coff, ok_c = webm_find_cue_cluster_offset_in_file(
                    cues_slice, ds.webm_info.audio.track_number, ds.webm_info.segment_data_start, seek_ticks, ds.file_size,
                );
                if ok_c {
                    jump_off = coff;
                }
            }
            let _ = dec.flush_raw_state();
            dec.seek_skip_frames = 0;
            ds.webm_cur_sample = WebmSample { .. };
            ds.webm_has_sample = false;
            ds.webm_pkt_off = 0;
            ds.webm_wma_flush = false;
            if ds.webm_info.audio.codec == WebmAudioCodec.Opus && seek_ns == 0 {
                let delay_s = pipeline_webm_opus_delay_samples(ds.webm_info.audio);
                dec.opus_ref().skip_remaining = if delay_s > 0 { delay_s } else { dec.opus_ref().head.pre_skip };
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

        Ac3 => {
            guard ds.ac3_au_bytes > 0 && ds.ac3_spf > 0 && ds.track_info.sample_rate > 0 else {
                return deck_mark_failed(ds);
            }
            let _ = dec.flush_raw_state();
            dec.src_pos = 0;
            dec.data_start_pos = 0;
            ds.io_buf.clear();
            ds.io_cursor = 0;
            if target == 0 {
                ds.current_frame = 0;
                ds.io_win_start = ds.audio_data_start;
                ds.pending_seek = false;
                ds.phase = DeckPhase.Streaming;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - ds.audio_data_start));
            }
            let spf_u64: u64 = ds.ac3_spf as! u64;
            let au_idx = target / spf_u64;
            let skip_f = (target % spf_u64) as! i64;
            let file_off = ds.audio_data_start + ((au_idx as i64) * ds.ac3_au_bytes);
            if file_off >= ds.audio_data_end {
                ds.current_frame = ds.track_info.total_frames;
                ds.io_win_start = ds.audio_data_end;
                ds.pending_seek = false;
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            dec.seek_skip_frames = skip_f;
            ds.current_frame = target;
            ds.io_win_start = file_off;
            ds.pending_seek = true;
            ds.phase = DeckPhase.Streaming;
            return deck_set_need(ds, file_off, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - file_off));
        },

        WavPack => {
            if target == 0 {
                let _ = dec.flush_raw_state();
                dec.src_pos = 0;
                dec.data_start_pos = 0;
                ds.current_frame = 0;
                ds.io_buf.clear();
                ds.io_win_start = ds.audio_data_start;
                ds.io_cursor = 0;
                ds.phase = DeckPhase.Streaming;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.audio_data_start));
            }
            if ds.track_info.total_frames > 0 && target >= ds.track_info.total_frames {
                let _ = dec.flush_raw_state();
                dec.src_pos = 0;
                dec.data_start_pos = 0;
                ds.current_frame = ds.track_info.total_frames;
                ds.io_buf.clear();
                ds.io_win_start = ds.file_size;
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            ds.bisect_lo = ds.audio_data_start;
            ds.bisect_hi = ds.file_size;
            ds.bisect_best_off = ds.audio_data_start;
            ds.bisect_best_sample = 0;
            ds.bisect_target = target;
            ds.io_buf.clear();
            ds.io_cursor = 0;
            if ds.bisect_hi - ds.bisect_lo > DECK_SOURCE_BISECT_STOP {
                let mid = ds.bisect_lo + ((ds.bisect_hi - ds.bisect_lo) >> 1);
                ds.bisect_win_off = mid;
                ds.io_win_start = mid;
                ds.phase = DeckPhase.SeekWavPackBisect;
                return deck_set_need(ds, mid, 1, min(DECK_SOURCE_BISECT_WIN, ds.bisect_hi - mid));
            }
            ds.phase = DeckPhase.SeekWavPackFinish;
            ds.io_win_start = ds.audio_data_start;
            return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_PROBE_WIN, ds.file_size - ds.audio_data_start));
        },

        Ape => {
            guard ds.track_info.seekable && dec.ape_ref().header.blocks_per_frame > 0 else {
                return deck_mark_failed(ds);
            }
            if target >= dec.ape_ref().header.total_samples {
                let _ = dec.flush_raw_state();
                dec.ape_ref().cur_ape_frame = dec.ape_ref().header.total_ape_frames;
                dec.src_pos = 0;
                dec.data_start_pos = 0;
                ds.current_frame = dec.ape_ref().header.total_samples;
                ds.io_buf.clear();
                ds.io_win_start = ds.file_size;
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            let bpf: u64 = dec.ape_ref().header.blocks_per_frame;
            let frame_u64 = target / bpf;
            let skip_u64 = target % bpf;
            guard frame_u64 < dec.ape_ref().header.total_ape_frames else { return deck_mark_failed(ds); }
            let frame_idx: u32 = frame_u64 as! u32;
            guard frame_idx < dec.ape_ref().seektable_cached else { return deck_mark_failed(ds); }
            let ape_off = dec.ape_ref().seektable[frame_idx];
            let base_pos = dec.ape_ref().header.audio_data_off;
            guard ape_off >= base_pos else { return deck_mark_failed(ds); }
            let rel = ape_off - base_pos;
            let aligned_ape_off = base_pos + (rel - (rel & 3));
            let file_off = ds.id3_skip_off + aligned_ape_off;
            guard file_off <= ds.file_size else { return deck_mark_failed(ds); }
            let _ = dec.flush_raw_state();
            dec.ape_ref().cur_ape_frame = frame_idx;
            dec.ape_ref().stream_pos = aligned_ape_off;
            dec.src_pos = 0;
            dec.data_start_pos = 0;
            dec.seek_skip_frames = skip_u64 as! i64;
            ds.current_frame = target;
            ds.io_buf.clear();
            ds.io_win_start = file_off;
            ds.io_cursor = 0;
            ds.phase = DeckPhase.Streaming;
            return deck_set_need(ds, file_off, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - file_off));
        },

        Mpc => {
            if target == 0 {
                let _ = dec.flush_raw_state();
                dec.mpc_ref().header.data_offset = 0;
                dec.mpc_ref().byte_pos = 0;
                dec.mpc_ref().sv7_bit_pos = 8;
                dec.mpc_ref().sv7_frame_idx = 0;
                dec.src_pos = 0;
                dec.data_start_pos = 0;
                ds.current_frame = 0;
                ds.io_buf.clear();
                ds.io_win_start = ds.audio_data_start;
                ds.io_cursor = 0;
                ds.phase = DeckPhase.Streaming;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.audio_data_start));
            }
            if ds.track_info.total_frames > 0 && target >= ds.track_info.total_frames {
                let _ = dec.flush_raw_state();
                dec.mpc_ref().eos = true;
                dec.mpc_ref().emitted_samples = ds.track_info.total_frames;
                dec.src_pos = 0;
                dec.data_start_pos = 0;
                ds.current_frame = ds.track_info.total_frames;
                ds.io_buf.clear();
                ds.io_win_start = ds.file_size;
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            ds.bisect_target = target;
            ds.io_buf.clear();
            ds.io_cursor = 0;
            if dec.mpc_ref().header.version == kometa_codec::MpcVersion.Sv8 {
                let fpp = dec.mpc_ref().header.frames_per_packet;
                let pkt_samples: u64 = (fpp * kometa_codec::MPC_FRAME_SAMPLES) as! u64;
                let raw_target = target + dec.mpc_ref().header.beg_silence;
                let target_ap = raw_target / pkt_samples;
                var scan_off = ds.audio_data_start;
                var mpc_st_idx: i64 = -1;
                if dec.mpc_ref().seek_table_len > 0 {
                    let shift: u64 = dec.mpc_ref().seek_pwr;
                    let st_idx = min((target_ap >> shift) as! i64, dec.mpc_ref().seek_table_len - 1);
                    let cand_abs = ds.id3_skip_off + (dec.mpc_ref().seek_table_off[st_idx] as! i64);
                    if cand_abs >= ds.audio_data_start && cand_abs < ds.file_size {
                        scan_off = cand_abs;
                        mpc_st_idx = st_idx;
                    }
                }
                let cur_ap: u64 = if mpc_st_idx >= 0 {
                    (mpc_st_idx as u64) << (dec.mpc_ref().seek_pwr as u64)
                } else {
                    0
                };
                ds.mpc_seek_cur_ap = cur_ap;
                ds.mpc_seek_target_ap = target_ap;
                ds.io_win_start = scan_off;
                ds.phase = DeckPhase.SeekMpcScan;
                return deck_set_need(ds, scan_off, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - scan_off));
            }
            if dec.mpc_ref().header.version == kometa_codec::MpcVersion.Sv7 {
                let target_fidx = target / (kometa_codec::MPC_FRAME_SAMPLES as u64);
                guard dec.mpc_ref().header.frame_count == 0 || target_fidx < dec.mpc_ref().header.frame_count else {
                    return deck_mark_failed(ds);
                }
                ds.mpc_seek_cur_ap = 0;
                ds.mpc_seek_target_ap = target_fidx;
                ds.mpc_seek_bit_off = 8;
                ds.io_win_start = ds.audio_data_start;
                ds.phase = DeckPhase.SeekMpcScan;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.file_size - ds.audio_data_start));
            }
            return deck_mark_failed(ds);
        },

        Asf => {
            let sr = ds.track_info.sample_rate;
            guard sr > 0 && ds.track_info.seekable else { return deck_mark_failed(ds); }
            let target_ms = deck_u64_frames_to_ms(target, sr);
            if target == 0 {
                let _ = dec.flush_raw_state();
                ds.asf_has_pkt = false;
                ds.asf_pkt_off = 0;
                ds.asf_need_eof_flush = false;
                ds.pending_seek = false;
                ds.current_frame = 0;
                ds.io_buf.clear();
                ds.io_win_start = ds.audio_data_start;
                ds.io_cursor = 0;
                deck_open_asf_cursor_at(ds, ds.audio_data_start, 0);
                ds.phase = DeckPhase.Streaming;
                return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - ds.audio_data_start));
            }
            if ds.asf_info.duration_ms > 0 && target_ms >= ds.asf_info.duration_ms {
                let _ = dec.flush_raw_state();
                ds.asf_has_pkt = false;
                ds.asf_pkt_off = 0;
                ds.asf_need_eof_flush = false;
                ds.pending_seek = false;
                ds.current_frame = ds.track_info.total_frames;
                ds.io_buf.clear();
                ds.io_win_start = ds.audio_data_end;
                ds.io_cursor = 0;
                ds.phase = DeckPhase.Eos;
                ds.need_req = ReadNeed { .. };
                return DeckSourceStatus.Ready;
            }
            let _, est_pkt, ok_off = asf_seek_byte_offset(ds.meta_buf[..], ds.asf_info, target_ms);
            guard ok_off else { return deck_mark_failed(ds); }

            ds.bisect_target = target;
            ds.asf_seek_target_ms = target_ms;
            ds.io_buf.clear();
            ds.io_cursor = 0;
            if ds.asf_info.file_props.min_packet_size == ds.asf_info.file_props.max_packet_size
                && ds.asf_info.file_props.max_packet_size > 0 {
                let start_pkt = if est_pkt > 2 { est_pkt - 2 } else { 0 };
                let pkt_sz_i64: i64 = ds.asf_info.file_props.max_packet_size;
                let win_off = min(ds.audio_data_end, ds.audio_data_start + ((start_pkt as i64) * pkt_sz_i64));
                ds.asf_seek_pkt_idx = start_pkt;
                ds.asf_seek_phase = 0;
                ds.io_win_start = win_off;
                deck_open_asf_cursor_at(ds, win_off, start_pkt);
                ds.phase = DeckPhase.SeekAsfWindow;
                return deck_set_need(ds, win_off, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - win_off));
            }
            ds.asf_seek_pkt_idx = 0;
            ds.asf_seek_phase = 1;
            ds.io_win_start = ds.audio_data_start;
            deck_open_asf_cursor_at(ds, ds.audio_data_start, 0);
            ds.phase = DeckPhase.SeekAsfWindow;
            return deck_set_need(ds, ds.audio_data_start, 1, min(DECK_SOURCE_IO_CAP, ds.audio_data_end - ds.audio_data_start));
        },

        None => { return deck_mark_failed(ds); },
    }
}

// Seeks `ds` and `dec` to timestamp `target_ms` milliseconds.
//
// Example:
//   let sst = ds.seek_to_ms(dec, 5000);
//   if sst == kometa::DeckSourceStatus.NeedRead { ... }
fn seek_to_ms<D>(ds: DeckSource&, dec: D&, target_ms: u64) -> DeckSourceStatus {
    guard ds.ready && ds.track_info.sample_rate > 0 else { return deck_mark_failed(ds); }
    let target_frame = deck_ms_to_frames(target_ms, ds.track_info.sample_rate);
    return ds.seek_to_frame(dec, target_frame);
}

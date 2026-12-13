// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose ISO/IEC 11172-3 (MPEG-1) & ISO/IEC 13818-3 (MPEG-2/2.5) Layer III (MP3) decoder.
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, UFCS method API.
namespace kometa_codec;

import std;
import .types;
import .bitreader;
import .mp3_tables;
import .mp3_synth;

const MP3_MAX_FRAME_SAMPLES:   i64 = 1152;
const MP3_MAX_CHANNELS:        i64 = 2;
const MP3_RESERVOIR_CAP:       i64 = 2048;
const MP3_MAX_MAIN_DATA_BEGIN: i64 = 511;

const MP3_XING_FLAG_FRAMES:  u32 = 0x01;
const MP3_XING_FLAG_BYTES:   u32 = 0x02;
const MP3_XING_FLAG_TOC:     u32 = 0x04;
const MP3_XING_FLAG_QUALITY: u32 = 0x08;

// MPEG audio standard version parsed from the 4-byte frame header.
enum Mp3Version {
    Mpeg1,
    Mpeg2,
    Mpeg25,
}

// MPEG channel layout mode parsed from the 4-byte frame header.
enum Mp3ChannelMode {
    Stereo,
    JointStereo,
    DualChannel,
    Mono,
}

// Parsed 4-byte MPEG Layer III frame header.
struct Mp3Header {
    version:           Mp3Version     = Mp3Version.Mpeg1,
    channel_mode:      Mp3ChannelMode = Mp3ChannelMode.Stereo,
    sr_idx:            i64            = 0,
    sample_rate:       u32            = 0,
    bitrate_kbps:      u16            = 0,
    channels:          u8             = 0,
    mode_ext:          u8             = 0,
    has_crc:           bool           = false,
    padding:           bool           = false,
    num_granules:      i64            = 0,
    side_info_bytes:   i64            = 0,
    frame_bytes:       i64            = 0,
    samples_per_frame: i64            = 0,
}

// Per-granule, per-channel Layer III side information.
struct Mp3GranuleInfo {
    part2_3_length:     i64   = 0,
    big_values:         i64   = 0,
    global_gain:        i32   = 0,
    scalefac_compress:  u16   = 0,
    window_switching:   bool  = false,
    block_type:         u8    = 0,
    mixed_block:        bool  = false,
    table_select:       u8[3] = [0; 3],
    subblock_gain:      u8[3] = [0; 3],
    region0_count:      i64   = 0,
    region1_count:      i64   = 0,
    preflag:            bool  = false,
    scalefac_scale:     u8    = 0,
    count1table_select: u8    = 0,
    intensity_scale:    u8    = 0,
}

// Parsed frame side information (up to 2 granules x 2 channels).
struct Mp3SideInfo {
    main_data_begin: i64               = 0,
    scfsi:           u8[8]             = [0; 8],
    granules:        Mp3GranuleInfo[4] = [Mp3GranuleInfo { .. }; 4],
}

// Parsed Xing / Info VBR/CBR seek metadata header.
struct Mp3XingInfo {
    valid:        bool    = false,
    is_info:      bool    = false,
    has_frames:   bool    = false,
    has_bytes:    bool    = false,
    has_toc:      bool    = false,
    total_frames: u32     = 0,
    total_bytes:  u32     = 0,
    toc:          u8[100] = [0; 100],
    header_bytes: i64     = 0,
}

// Stateful zero-allocation MP3 Layer III streaming decoder (~22 KiB inline state).
// Pass by reference (`Mp3Decoder&`) and call `dec.decode_frame(frame, out_pcm)`.
struct Mp3Decoder {
    last_header:   Mp3Header   = Mp3Header { .. },
    xing:          Mp3XingInfo = Mp3XingInfo { .. },
    reservoir:     u8[2048]    = [0; 2048],
    reservoir_len: i64         = 0,
    overlap:       f32[1152]   = [0.0; 1152],
    synth_v:       f32[2048]   = [0.0; 2048],
    synth_v_pos:   i64[2]      = [0; 2],
    sf_long:       u8[46]      = [0; 46],
    sf_short:      u8[78]      = [0; 78],
    sf_ill_long:   u8[23]      = [0; 23],
    sf_ill_short:  u8[39]      = [0; 39],
    frames_seen:   u64         = 0,
}

// Converts a parsed `Mp3Header` into the unified `AudioStreamInfo` descriptor.
fn to_audio_info(hdr: const Mp3Header&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.Mp3,
        sample_rate:     hdr.sample_rate,
        channels:        hdr.channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Resets all streaming decoder state (bit reservoir, overlap-add history, and synthesis FIFO).
fn reset(dec: Mp3Decoder&) {
    dec.xing = Mp3XingInfo { .. };
    dec.reservoir_len = 0;
    dec.frames_seen = 0;
    dec.synth_v_pos[0] = 0;
    dec.synth_v_pos[1] = 0;
    for i in 1152 {
        dec.overlap[i] = 0.0;
    }
    for i in 2048 {
        dec.synth_v[i] = 0.0;
    }
    for i in 46 {
        dec.sf_long[i] = 0;
    }
    for i in 78 {
        dec.sf_short[i] = 0;
    }
}

// Parses and validates a 4-byte MPEG-1 / MPEG-2 / MPEG-2.5 Layer III frame header.
//
// Example:
//   mp3_parse_header([0xFF, 0xFB, 0x90, 0x00]) -> 44100 Hz, 128 kbps, 417 bytes, 1152 samples
fn mp3_parse_header(src: const u8[:]) -> Mp3Header, CodecError {
    var hdr = Mp3Header {};
    guard src.len >= 4 else { return hdr, CodecError.NeedMoreInput; }

    let b0 = src[0];
    let b1 = src[1];
    let b2 = src[2];
    let b3 = src[3];

    guard b0 == 0xFF && (b1 & 0xE0) == 0xE0 else { return hdr, CodecError.InvalidMagic; }

    let ver_bits = (b1 >> 3) & 3;
    let layer_bits = (b1 >> 1) & 3;
    guard ver_bits != 1 else { return hdr, CodecError.InvalidHeader; }
    guard layer_bits == 1 else { return hdr, CodecError.UnsupportedFormat; }

    var ver_idx: i64 = 0;
    if ver_bits == 3 {
        hdr.version = Mp3Version.Mpeg1;
        ver_idx = 0;
    } else if ver_bits == 2 {
        hdr.version = Mp3Version.Mpeg2;
        ver_idx = 1;
    } else {
        hdr.version = Mp3Version.Mpeg25;
        ver_idx = 2;
    }

    let br_idx:  i64 = (b2 >> 4) & 0x0F;
    let sr_code: i64 = (b2 >> 2) & 0x03;
    guard br_idx != 0 && br_idx != 15 else { return hdr, CodecError.InvalidHeader; }
    guard sr_code != 3 else { return hdr, CodecError.UnsupportedSampleRate; }

    let sr_idx = ver_idx * 3 + sr_code;
    let sr = MP3_SAMPLE_RATES[sr_idx];
    let br = if ver_idx == 0 { MP3_BITRATES_V1[br_idx] } else { MP3_BITRATES_V2[br_idx] };
    guard br > 0 && sr > 0 else { return hdr, CodecError.InvalidHeader; }

    let pad_bit: i64 = (b2 >> 1) & 1;
    let ch_mode = (b3 >> 6) & 3;
    let mode_ext = (b3 >> 4) & 3;

    hdr.sr_idx = sr_idx;
    hdr.sample_rate = sr;
    hdr.bitrate_kbps = br;
    hdr.has_crc = (b1 & 1) == 0;
    hdr.padding = pad_bit != 0;
    hdr.mode_ext = mode_ext;

    if ch_mode == 0 {
        hdr.channel_mode = Mp3ChannelMode.Stereo;
        hdr.channels = 2;
    } else if ch_mode == 1 {
        hdr.channel_mode = Mp3ChannelMode.JointStereo;
        hdr.channels = 2;
    } else if ch_mode == 2 {
        hdr.channel_mode = Mp3ChannelMode.DualChannel;
        hdr.channels = 2;
    } else {
        hdr.channel_mode = Mp3ChannelMode.Mono;
        hdr.channels = 1;
    }

    let br_i64: i64 = br;
    let sr_i64: i64 = sr;
    if ver_idx == 0 {
        hdr.num_granules = 2;
        hdr.samples_per_frame = 1152;
        hdr.side_info_bytes = if hdr.channels == 1 { 17 } else { 32 };
        hdr.frame_bytes = (144000 * br_i64) / sr_i64 + pad_bit;
    } else {
        hdr.num_granules = 1;
        hdr.samples_per_frame = 576;
        hdr.side_info_bytes = if hdr.channels == 1 { 9 } else { 17 };
        hdr.frame_bytes = (72000 * br_i64) / sr_i64 + pad_bit;
    }

    let min_bytes = 4 + (if hdr.has_crc { 2 } else { 0 }) + hdr.side_info_bytes;
    guard hdr.frame_bytes >= min_bytes else { return hdr, CodecError.InvalidHeader; }
    return hdr, CodecError.None;
}

// Scans forward from `start_off` (skipping a leading ID3v2 tag if present) to locate the next Layer III frame.
//
// Example:
//   mp3_find_sync(stream, 0) -> (offset, hdr, true)
fn mp3_find_sync(src: const u8[:], start_off: i64) -> i64, Mp3Header, bool {
    var hdr = Mp3Header {};
    guard start_off >= 0 && start_off < src.len else { return 0, hdr, false; }
    var pos = start_off;

    // Skip leading ID3v2 tag if present at `start_off`.
    if pos + 10 <= src.len && src[pos] == 'I' && src[pos + 1] == 'D' && src[pos + 2] == '3' {
        let s0: i64 = src[pos + 6] & 0x7F;
        let s1: i64 = src[pos + 7] & 0x7F;
        let s2: i64 = src[pos + 8] & 0x7F;
        let s3: i64 = src[pos + 9] & 0x7F;
        let tag_body = (s0 << 21) | (s1 << 14) | (s2 << 7) | s3;
        let footer: i64 = if (src[pos + 5] & 0x10) != 0 { 10 } else { 0 };
        let next_pos = pos + 10 + tag_body + footer;
        if next_pos <= src.len {
            pos = next_pos;
        }
    }

    while pos + 4 <= src.len {
        if src[pos] == 0xFF && (src[pos + 1] & 0xE0) == 0xE0 {
            let parsed, err = mp3_parse_header(src[pos..]);
            if err.ok() {
                let next_frame = pos + parsed.frame_bytes;
                if next_frame + 4 <= src.len {
                    let next_hdr, next_err = mp3_parse_header(src[next_frame..]);
                    if next_err.ok() && next_hdr.sample_rate == parsed.sample_rate &&
                       next_hdr.version == parsed.version {
                        return pos, parsed, true;
                    }
                } else if next_frame <= src.len {
                    return pos, parsed, true;
                }
            }
        }
        pos += 1;
    }
    return 0, hdr, false;
}

// Returns true if the frame payload carries a Xing, Info, or VBRI VBR metadata header instead of audio.
fn mp3_is_vbr_info_frame(frame_src: const u8[:], hdr: const Mp3Header&) -> bool {
    let xing_off = 4 + (if hdr.has_crc { 2 } else { 0 }) + hdr.side_info_bytes;
    if xing_off + 4 <= frame_src.len {
        let a = frame_src[xing_off];
        let b = frame_src[xing_off + 1];
        let c = frame_src[xing_off + 2];
        let d = frame_src[xing_off + 3];
        if (a == 'X' && b == 'i' && c == 'n' && d == 'g') ||
           (a == 'I' && b == 'n' && c == 'f' && d == 'o') {
            return true;
        }
    }
    if 40 <= frame_src.len &&
       frame_src[36] == 'V' && frame_src[37] == 'B' && frame_src[38] == 'R' && frame_src[39] == 'I' {
        return true;
    }
    return false;
}

// Parses a Xing or Info metadata frame header (including total frame/byte counts and 100-byte TOC).
//
// Example:
//   let xing, ok = mp3_parse_xing_header(frame[..hdr.frame_bytes], hdr);
fn mp3_parse_xing_header(frame_src: const u8[:], hdr: const Mp3Header&) -> Mp3XingInfo, bool {
    var info = Mp3XingInfo { .. };
    let xing_off = 4 + (if hdr.has_crc { 2 } else { 0 }) + hdr.side_info_bytes;
    guard hdr.frame_bytes > 0 && frame_src.len >= hdr.frame_bytes && xing_off + 8 <= hdr.frame_bytes else {
        return info, false;
    }
    let a = frame_src[xing_off];
    let b = frame_src[xing_off + 1];
    let c = frame_src[xing_off + 2];
    let d = frame_src[xing_off + 3];
    let is_xing = a == 'X' && b == 'i' && c == 'n' && d == 'g';
    let is_info = a == 'I' && b == 'n' && c == 'f' && d == 'o';
    guard is_xing || is_info else {
        return info, false;
    }

    let flags = codec_read_be_u32(frame_src, xing_off + 4);
    var pos = xing_off + 8;

    if (flags & MP3_XING_FLAG_FRAMES) != 0 {
        guard pos + 4 <= hdr.frame_bytes else { return Mp3XingInfo { .. }, false; }
        info.total_frames = codec_read_be_u32(frame_src, pos);
        info.has_frames = true;
        pos += 4;
    }
    if (flags & MP3_XING_FLAG_BYTES) != 0 {
        guard pos + 4 <= hdr.frame_bytes else { return Mp3XingInfo { .. }, false; }
        info.total_bytes = codec_read_be_u32(frame_src, pos);
        info.has_bytes = true;
        pos += 4;
    }
    if (flags & MP3_XING_FLAG_TOC) != 0 {
        guard pos + 100 <= hdr.frame_bytes else { return Mp3XingInfo { .. }, false; }
        for i in 100 {
            info.toc[i] = frame_src[pos + i];
        }
        info.has_toc = true;
    }

    info.valid = true;
    info.is_info = is_info;
    info.header_bytes = hdr.frame_bytes;
    return info, true;
}

// Seeks inside `stream_src` (slice starting at the first MP3 frame sync, after any ID3v2 tag)
// to the frame matching `target_frame` using Xing/Info TOC interpolation or CBR bitrate estimation.
// Resets MP3 synthesis/reservoir history cleanly and returns `(byte_offset, frame_sample, err)`.
//
// Example:
//   let byte_off, sample, err = mp3_dec.seek_to_frame(mp3_bytes[sync_off..], 2304);
fn seek_to_frame(dec: Mp3Decoder&, stream_src: const u8[:], target_frame: u64) -> i64, u64, CodecError {
    let h0, herr = mp3_parse_header(stream_src);
    guard herr.ok() else { return 0, 0, herr; }
    guard stream_src.len >= h0.frame_bytes else { return 0, 0, CodecError.NeedMoreInput; }

    var xing = dec.xing;
    if !xing.valid {
        let parsed_xing, xok = mp3_parse_xing_header(stream_src[..h0.frame_bytes], h0);
        if xok {
            xing = parsed_xing;
        }
    }

    let audio_start: i64 = if xing.valid { xing.header_bytes } else { 0 };
    let spf:         u64 = h0.samples_per_frame as! u64;
    var target = target_frame;
    if xing.valid && xing.has_frames {
        let total_samples: u64 = xing.total_frames * spf;
        if target > total_samples {
            target = total_samples;
        }
    }

    if target == 0 {
        dec.reset();
        dec.xing = xing;
        dec.last_header = h0;
        return audio_start, 0, CodecError.None;
    }

    if xing.valid && xing.has_frames {
        let total_samples: u64 = xing.total_frames * spf;
        if total_samples > 0 && target >= total_samples {
            dec.reset();
            dec.xing = xing;
            dec.last_header = h0;
            return stream_src.len, total_samples, CodecError.None;
        }
    }

    var est_off: i64 = audio_start;
    var used_toc = false;
    if xing.valid && xing.has_toc && xing.has_frames && xing.total_frames > 0 {
        used_toc = true;
        let total_samples: u64 = xing.total_frames * spf;
        let tb_i64:        i64 = xing.total_bytes;
        let total_bytes: i64 = if xing.has_bytes && tb_i64 > 0 && tb_i64 <= stream_src.len {
            tb_i64
        } else {
            stream_src.len
        };
        let target_f: f64 = target;
        let total_f:  f64 = total_samples;
        let pct = clamp((target_f * 100.0) / total_f, 0.0, 99.9999);
        let idx:  i64 = pct as! i64;
        let frac: f64 = pct - idx;
        let fa:   f64 = xing.toc[idx];
        let fb:   f64 = if idx < 99 { xing.toc[idx + 1] } else { 256.0 };
        let fx:   f64 = fa + frac * (fb - fa);
        est_off = ((fx * total_bytes) / 256.0) as! i64;
        est_off = clamp(est_off, audio_start, stream_src.len);
    } else {
        let br_u64:    u64 = h0.bitrate_kbps;
        let sr_u64:    u64 = h0.sample_rate;
        let mul_br:    u64 = br_u64 * 125;
        let max_delta: u64 = (stream_src.len - audio_start) as! u64;
        if mul_br > 0 && target > 0xFFFF_FFFF_FFFF_FFFF / mul_br {
            dec.reset();
            dec.xing = xing;
            dec.last_header = h0;
            return stream_src.len, target, CodecError.None;
        }
        let est_delta: u64 = (target * mul_br) / sr_u64;
        if est_delta >= max_delta {
            dec.reset();
            dec.xing = xing;
            dec.last_header = h0;
            return stream_src.len, target, CodecError.None;
        }
        est_off = audio_start + (est_delta as! i64);
    }

    if est_off >= stream_src.len {
        dec.reset();
        dec.xing = xing;
        dec.last_header = h0;
        return stream_src.len, target, CodecError.None;
    }

    var search_from = est_off;
    if !used_toc && search_from > audio_start {
        let back = search_from - h0.frame_bytes;
        search_from = if back > audio_start { back } else { audio_start };
    }

    var sync_off, sync_hdr, ok = mp3_find_sync(stream_src, search_from);
    if !ok && search_from > audio_start {
        let back2 = if search_from > audio_start + h0.frame_bytes * 2 {
            search_from - h0.frame_bytes * 2
        } else {
            audio_start
        };
        sync_off, sync_hdr, ok = mp3_find_sync(stream_src, back2);
    }
    guard ok else { return 0, 0, CodecError.InvalidHeader; }

    // Advance while the found frame ends at or before `est_off` in CBR mode.
    if !used_toc {
        while sync_off + sync_hdr.frame_bytes <= est_off {
            let next_off = sync_off + sync_hdr.frame_bytes;
            if next_off + 4 > stream_src.len {
                break;
            }
            let nh, nerr = mp3_parse_header(stream_src[next_off..]);
            if !nerr.ok() || nh.sample_rate != sync_hdr.sample_rate || nh.version != sync_hdr.version {
                break;
            }
            sync_off = next_off;
            sync_hdr = nh;
        }
    }

    dec.reset();
    dec.xing = xing;
    dec.last_header = sync_hdr;
    mp3_warm_reservoir(dec, stream_src, audio_start, sync_off);
    return sync_off, target, CodecError.None;
}

// Populates `dec.reservoir` with up to `MP3_MAX_MAIN_DATA_BEGIN` lookback bytes from
// valid contiguous MP3 frames immediately preceding `sync_off`.
fn mp3_warm_reservoir(dec: Mp3Decoder&, stream_src: const u8[:], audio_start: i64, sync_off: i64) {
    guard sync_off > audio_start && sync_off <= stream_src.len else { return; }
    var scan = sync_off - 2048;
    if scan < audio_start {
        scan = audio_start;
    }

    var f_off, _h0, ok = mp3_find_sync(stream_src, scan);
    guard ok && f_off < sync_off else { return; }

    while f_off + 4 <= sync_off {
        let fh, herr = mp3_parse_header(stream_src[f_off..]);
        if !herr.ok() {
            dec.reservoir_len = 0;
            if f_off + 1 >= sync_off {
                break;
            }
            let nf, _nh, nok = mp3_find_sync(stream_src, f_off + 1);
            if !nok || nf >= sync_off {
                break;
            }
            f_off = nf;
            continue;
        }
        let f_end = f_off + fh.frame_bytes;
        if f_end > sync_off {
            break;
        }
        let side_off = 4 + (if fh.has_crc { 2 } else { 0 });
        let main_off = side_off + fh.side_info_bytes;
        let main_len = fh.frame_bytes - main_off;
        if main_len > 0 && main_len <= MP3_RESERVOIR_CAP - MP3_MAX_MAIN_DATA_BEGIN {
            if dec.reservoir_len + main_len > MP3_RESERVOIR_CAP {
                mp3_reservoir_keep_tail(dec, dec.reservoir_len);
            }
            if dec.reservoir_len + main_len <= MP3_RESERVOIR_CAP {
                for i in main_len {
                    dec.reservoir[dec.reservoir_len + i] = stream_src[f_off + main_off + i];
                }
                dec.reservoir_len += main_len;
                mp3_reservoir_keep_tail(dec, dec.reservoir_len);
            }
        }
        f_off = f_end;
    }

    if f_off != sync_off {
        dec.reservoir_len = 0;
    }
}

// Parses MPEG-1 or MPEG-2/2.5 Layer III side information bytes into `si`.
fn mp3_parse_side_info(side_src: const u8[:], hdr: const Mp3Header&, si: Mp3SideInfo&) -> CodecError {
    var br = BitReader {};
    let is_mpeg1 = hdr.version == Mp3Version.Mpeg1;
    let nch: i64 = hdr.channels;

    if is_mpeg1 {
        let mdb, ok0 = br.read_u32(side_src, 9);
        guard ok0 else { return CodecError.CorruptedBitstream; }
        si.main_data_begin = mdb;
        let _, ok1 = br.read_u32(side_src, if nch == 1 { 5 } else { 3 });
        guard ok1 else { return CodecError.CorruptedBitstream; }
        for ch in nch {
            for band in 4 {
                let bit, ok2 = br.read_u32(side_src, 1);
                guard ok2 else { return CodecError.CorruptedBitstream; }
                si.scfsi[ch * 4 + band] = bit as! u8;
            }
        }
    } else {
        let mdb, ok0 = br.read_u32(side_src, 8);
        guard ok0 else { return CodecError.CorruptedBitstream; }
        si.main_data_begin = mdb;
        let _, ok1 = br.read_u32(side_src, if nch == 1 { 1 } else { 2 });
        guard ok1 else { return CodecError.CorruptedBitstream; }
        for i in 8 {
            si.scfsi[i] = 0;
        }
    }

    for gr in hdr.num_granules {
        for ch in nch {
            let g_idx = gr * 2 + ch;
            var info = Mp3GranuleInfo {};

            let p23, ok_p = br.read_u32(side_src, 12);
            let bv, ok_bv = br.read_u32(side_src, 9);
            let gg, ok_gg = br.read_u32(side_src, 8);
            let sfc, ok_s = br.read_u32(side_src, if is_mpeg1 { 4 } else { 9 });
            let ws, ok_ws = br.read_u32(side_src, 1);
            guard ok_p && ok_bv && ok_gg && ok_s && ok_ws else { return CodecError.CorruptedBitstream; }
            guard bv <= 288 else { return CodecError.CorruptedBitstream; }

            info.part2_3_length = p23;
            info.big_values = bv;
            info.global_gain = gg as! i32;
            info.scalefac_compress = sfc as! u16;
            info.window_switching = ws != 0;

            if info.window_switching {
                let bt, ok_bt = br.read_u32(side_src, 2);
                let mx, ok_mx = br.read_u32(side_src, 1);
                let t0, ok_t0 = br.read_u32(side_src, 5);
                let t1, ok_t1 = br.read_u32(side_src, 5);
                let g0, ok_g0 = br.read_u32(side_src, 3);
                let g1, ok_g1 = br.read_u32(side_src, 3);
                let g2, ok_g2 = br.read_u32(side_src, 3);
                guard ok_bt && ok_mx && ok_t0 && ok_t1 && ok_g0 && ok_g1 && ok_g2 else {
                    return CodecError.CorruptedBitstream;
                }
                guard bt != 0 else { return CodecError.CorruptedBitstream; }

                info.block_type = bt as! u8;
                info.mixed_block = mx != 0;
                info.table_select[0] = t0 as! u8;
                info.table_select[1] = t1 as! u8;
                info.table_select[2] = 0;
                info.subblock_gain[0] = g0 as! u8;
                info.subblock_gain[1] = g1 as! u8;
                info.subblock_gain[2] = g2 as! u8;
                info.region0_count = if bt == 2 && !info.mixed_block { 8 } else { 7 };
                info.region1_count = 36;
            } else {
                let t0, ok_t0 = br.read_u32(side_src, 5);
                let t1, ok_t1 = br.read_u32(side_src, 5);
                let t2, ok_t2 = br.read_u32(side_src, 5);
                let r0, ok_r0 = br.read_u32(side_src, 4);
                let r1, ok_r1 = br.read_u32(side_src, 3);
                guard ok_t0 && ok_t1 && ok_t2 && ok_r0 && ok_r1 else {
                    return CodecError.CorruptedBitstream;
                }
                info.block_type = 0;
                info.mixed_block = false;
                info.table_select[0] = t0 as! u8;
                info.table_select[1] = t1 as! u8;
                info.table_select[2] = t2 as! u8;
                info.region0_count = r0;
                info.region1_count = r1;
            }

            if is_mpeg1 {
                let pf, ok_pf = br.read_u32(side_src, 1);
                guard ok_pf else { return CodecError.CorruptedBitstream; }
                info.preflag = pf != 0;
            } else {
                info.preflag = false;
            }

            let sc, ok_sc = br.read_u32(side_src, 1);
            let c1, ok_c1 = br.read_u32(side_src, 1);
            guard ok_sc && ok_c1 else { return CodecError.CorruptedBitstream; }
            info.scalefac_scale = sc as! u8;
            info.count1table_select = c1 as! u8;

            si.granules[g_idx] = info;
        }
    }
    return CodecError.None;
}

// Returns the exact current bit position inside `src` for `br`.
inline fn mp3_bit_pos(br: const BitReader&) -> i64 {
    return br.byte_pos * 8 - br.bit_count;
}

// Repositions `br` to an exact bit offset `target_bit` inside `src`.
fn mp3_seek_bit(br: BitReader&, src: const u8[:], target_bit: i64) {
    let clamped = clamp(target_bit, 0, src.len * 8);
    br.byte_pos = clamped >> 3;
    br.bit_buf = 0;
    br.bit_count = 0;
    let rem = (clamped & 7) as! i32;
    if rem > 0 {
        br.refill(src);
        if br.bit_count >= rem {
            br.consume(rem);
        }
    }
}

// Reads MPEG-1 scalefactors for one granule+channel into `dec.sf_long` / `dec.sf_short`.
fn mp3_read_scalefactors_v1(
    br:   BitReader&,
    src:  const u8[:],
    hdr:  const Mp3Header&,
    si:   const Mp3SideInfo&,
    gr:   i64,
    ch:   i64,
    info: const Mp3GranuleInfo&,
    dec:  Mp3Decoder&,
) -> CodecError {
    let sfc:   i64 = info.scalefac_compress & 15;
    let slen1: i32 = MP3_SLEN1[sfc];
    let slen2: i32 = MP3_SLEN2[sfc];
    let long_off = ch * 23;
    let short_off = ch * 39;

    if info.block_type == 2 {
        if info.mixed_block {
            let long_cnt = mp3_mixed_long_sfb_count(hdr.sr_idx);
            for sfb in long_cnt {
                let v, ok = br.read_u32(src, slen1);
                guard ok else { return CodecError.CorruptedBitstream; }
                dec.sf_long[long_off + sfb] = v as! u8;
            }
            let sfb_start = mp3_mixed_short_sfb_start(hdr.sr_idx);
            for sfb in sfb_start..12 {
                let nbits = if sfb < 6 { slen1 } else { slen2 };
                for win in 3 {
                    let v, ok = br.read_u32(src, nbits);
                    guard ok else { return CodecError.CorruptedBitstream; }
                    dec.sf_short[short_off + win * 13 + sfb] = v as! u8;
                }
            }
        } else {
            for sfb in 12 {
                let nbits = if sfb < 6 { slen1 } else { slen2 };
                for win in 3 {
                    let v, ok = br.read_u32(src, nbits);
                    guard ok else { return CodecError.CorruptedBitstream; }
                    dec.sf_short[short_off + win * 13 + sfb] = v as! u8;
                }
            }
        }
        for win in 3 {
            dec.sf_short[short_off + win * 13 + 12] = 0;
        }
        return CodecError.None;
    }

    // Long block (normal/start/stop): respect `scfsi` on granule 1.
    let scfsi_off = ch * 4;
    if gr == 0 || si.scfsi[scfsi_off + 0] == 0 {
        for sfb in 0..6 {
            let v, ok = br.read_u32(src, slen1);
            guard ok else { return CodecError.CorruptedBitstream; }
            dec.sf_long[long_off + sfb] = v as! u8;
        }
    }
    if gr == 0 || si.scfsi[scfsi_off + 1] == 0 {
        for sfb in 6..11 {
            let v, ok = br.read_u32(src, slen1);
            guard ok else { return CodecError.CorruptedBitstream; }
            dec.sf_long[long_off + sfb] = v as! u8;
        }
    }
    if gr == 0 || si.scfsi[scfsi_off + 2] == 0 {
        for sfb in 11..16 {
            let v, ok = br.read_u32(src, slen2);
            guard ok else { return CodecError.CorruptedBitstream; }
            dec.sf_long[long_off + sfb] = v as! u8;
        }
    }
    if gr == 0 || si.scfsi[scfsi_off + 3] == 0 {
        for sfb in 16..21 {
            let v, ok = br.read_u32(src, slen2);
            guard ok else { return CodecError.CorruptedBitstream; }
            dec.sf_long[long_off + sfb] = v as! u8;
        }
    }
    dec.sf_long[long_off + 21] = 0;
    return CodecError.None;
}

// Reads MPEG-2 / MPEG-2.5 scalefactors and populates `preflag`, `intensity_scale`, and illegal IS markers.
fn mp3_read_scalefactors_v2(
    br:   BitReader&,
    src:  const u8[:],
    hdr:  const Mp3Header&,
    ch:   i64,
    info: Mp3GranuleInfo&,
    dec:  Mp3Decoder&,
) -> CodecError {
    let is_stereo = hdr.channel_mode == Mp3ChannelMode.JointStereo && (hdr.mode_ext & 1) != 0;
    let is_ch1 = is_stereo && ch == 1;

    var slen:      i32[4];
    var table_set: i64 = 0;
    let raw_sfc: i32 = info.scalefac_compress;

    if !is_ch1 {
        if raw_sfc < 400 {
            slen[0] = (raw_sfc >> 4) / 5;
            slen[1] = (raw_sfc >> 4) % 5;
            slen[2] = (raw_sfc & 15) >> 2;
            slen[3] = raw_sfc & 3;
            table_set = 0;
            info.preflag = false;
        } else if raw_sfc < 500 {
            let s = raw_sfc - 400;
            slen[0] = (s >> 2) / 5;
            slen[1] = (s >> 2) % 5;
            slen[2] = s & 3;
            slen[3] = 0;
            table_set = 1;
            info.preflag = false;
        } else {
            let s = raw_sfc - 500;
            slen[0] = s / 3;
            slen[1] = s % 3;
            slen[2] = 0;
            slen[3] = 0;
            table_set = 2;
            info.preflag = true;
        }
    } else {
        info.intensity_scale = (raw_sfc & 1) as! u8;
        let sfc = raw_sfc >> 1;
        if sfc < 180 {
            slen[0] = sfc / 36;
            slen[1] = (sfc % 36) / 6;
            slen[2] = (sfc % 36) % 6;
            slen[3] = 0;
            table_set = 3;
        } else if sfc < 244 {
            let s = sfc - 180;
            slen[0] = (s & 63) >> 4;
            slen[1] = (s & 15) >> 2;
            slen[2] = s & 3;
            slen[3] = 0;
            table_set = 4;
        } else {
            let s = sfc - 244;
            slen[0] = s / 3;
            slen[1] = s % 3;
            slen[2] = 0;
            slen[3] = 0;
            table_set = 5;
        }
        info.preflag = false;
    }

    var block_cat: i64 = 0;
    if info.block_type == 2 {
        block_cat = if info.mixed_block { 2 } else { 1 };
    }
    let nr_off = block_cat * 24 + table_set * 4;

    var flat_sf:  u8[40];
    var flat_ill: u8[40];
    var flat_len: i64 = 0;

    for part in 4 {
        let count: i64 = MP3_MPEG2_NR_SFB[nr_off + part];
        let nbits = slen[part];
        let ill: u8 = if nbits > 0 { ((1 << (nbits as! u32)) - 1) as! u8 } else { 255 };
        for _ in count {
            guard flat_len < 40 else { break; }
            if nbits > 0 {
                let v, ok = br.read_u32(src, nbits);
                guard ok else { return CodecError.CorruptedBitstream; }
                flat_sf[flat_len] = v as! u8;
            } else {
                flat_sf[flat_len] = 0;
            }
            flat_ill[flat_len] = ill;
            flat_len += 1;
        }
    }

    let long_off = ch * 23;
    let short_off = ch * 39;

    if block_cat == 0 {
        for sfb in 21 {
            dec.sf_long[long_off + sfb] = flat_sf[sfb];
            if is_ch1 {
                dec.sf_ill_long[sfb] = flat_ill[sfb];
            }
        }
        dec.sf_long[long_off + 21] = 0;
        if is_ch1 {
            dec.sf_ill_long[21] = 255;
        }
    } else if block_cat == 1 {
        var idx: i64 = 0;
        for sfb in 12 {
            for win in 3 {
                dec.sf_short[short_off + win * 13 + sfb] = flat_sf[idx];
                if is_ch1 {
                    dec.sf_ill_short[win * 13 + sfb] = flat_ill[idx];
                }
                idx += 1;
            }
        }
        for win in 3 {
            dec.sf_short[short_off + win * 13 + 12] = 0;
            if is_ch1 {
                dec.sf_ill_short[win * 13 + 12] = 255;
            }
        }
    } else {
        // Mixed block: first `long_cnt` long bands, then short bands starting at `sfb_start`.
        let long_cnt = mp3_mixed_long_sfb_count(hdr.sr_idx);
        let sfb_start = mp3_mixed_short_sfb_start(hdr.sr_idx);
        var idx: i64 = 0;
        for sfb in long_cnt {
            dec.sf_long[long_off + sfb] = flat_sf[idx];
            if is_ch1 {
                dec.sf_ill_long[sfb] = flat_ill[idx];
            }
            idx += 1;
        }
        for sfb in sfb_start..12 {
            for win in 3 {
                dec.sf_short[short_off + win * 13 + sfb] = flat_sf[idx];
                if is_ch1 {
                    dec.sf_ill_short[win * 13 + sfb] = flat_ill[idx];
                }
                idx += 1;
            }
        }
        for win in 3 {
            dec.sf_short[short_off + win * 13 + 12] = 0;
            if is_ch1 {
                dec.sf_ill_short[win * 13 + 12] = 255;
            }
        }
    }
    return CodecError.None;
}

// Decodes one contiguous `big_values` region `[start_line, end_line)` using Huffman `table`
// with register-cached MSB bit-buffer state (zero per-pair function calls).
fn mp3_decode_huffman_region(
    src:        const u8[:],
    table:      i64,
    start_line: i64,
    end_line:   i64,
    end_bit:    i64,
    is_buf:     i32[:],
    bit_buf_io: u64&,
    bit_cnt_io: i32&,
    pos_io:     i64&,
) -> i64 {
    var line = start_line;
    if table == 0 {
        while line + 1 < end_line {
            is_buf[line] = 0;
            is_buf[line + 1] = 0;
            line += 2;
        }
        return line;
    }
    guard table > 0 && table < 32 else { return line; }
    let root_w:   i32 = MP3_HUFF_ROOT_BITS[table];
    let root_off: i64 = MP3_HUFF_ROOT_OFF[table];
    let linbits:  i32 = MP3_HUFF_LINBITS[table];
    guard root_w > 0 else { return line; }

    let src_len = src.len;
    let root_sh: u64 = (64 - root_w) as! u64;
    let lin_sh:  u64 = (64 - linbits) as! u64;
    var buf = bit_buf_io;
    var cnt = bit_cnt_io;
    var pos = pos_io;

    while line + 1 < end_line {
        if pos * 8 - cnt >= end_bit {
            break;
        }
        // Bulk 32-bit MSB refill when fewer than 32 bits remain in the cache.
        if cnt < 32 {
            while cnt <= 32 && pos + 4 <= src_len {
                let b0: u64 = src[pos];
                let b1: u64 = src[pos + 1];
                let b2: u64 = src[pos + 2];
                let b3: u64 = src[pos + 3];
                let w:  u64 = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
                buf |= w << ((32 - cnt) as! u64);
                cnt += 32;
                pos += 4;
            }
            while cnt <= 56 && pos < src_len {
                let b: u64 = src[pos];
                buf |= b << ((56 - cnt) as! u64);
                cnt += 8;
                pos += 1;
            }
        }

        // Fast level-1 LUT lookup (hits >95% of MP3 big_values pairs).
        let peek0: i64 = (buf >> root_sh) as! i64;
        let idx0 = root_off + peek0;
        guard idx0 >= 0 && idx0 < 3498 else { break; }
        var entry = MP3_HUFF_LUT[idx0];
        var x: i32 = 0;
        var y: i32 = 0;

        if (entry & 0x80000000) == 0 {
            let clen: i32 = ((entry >> 8) & 0xFF) as! i32;
            if pos * 8 - cnt + clen > end_bit {
                break;
            }
            buf <<= (clen as! u64);
            cnt -= clen;
            x = ((entry >> 4) & 0x0F) as! i32;
            y = (entry & 0x0F) as! i32;
        } else {
            // Multi-level fallback (max 3 extra levels).
            if pos * 8 - cnt + root_w > end_bit {
                break;
            }
            buf <<= (root_w as! u64);
            cnt -= root_w;
            var cur_w:   i32 = ((entry >> 24) & 0x7F) as! i32;
            var cur_off: i64 = entry & 0x00FFFFFF;
            var found = false;
            for _ in 3 {
                if cnt < cur_w {
                    while cnt <= 56 && pos < src_len {
                        let b: u64 = src[pos];
                        buf |= b << ((56 - cnt) as! u64);
                        cnt += 8;
                        pos += 1;
                    }
                }
                let pk: i64 = (buf >> ((64 - cur_w) as! u64)) as! i64;
                let idx = cur_off + pk;
                guard idx >= 0 && idx < 3498 else { break; }
                entry = MP3_HUFF_LUT[idx];
                if (entry & 0x80000000) == 0 {
                    let clen: i32 = ((entry >> 8) & 0xFF) as! i32;
                    if pos * 8 - cnt + clen > end_bit {
                        break;
                    }
                    buf <<= (clen as! u64);
                    cnt -= clen;
                    x = ((entry >> 4) & 0x0F) as! i32;
                    y = (entry & 0x0F) as! i32;
                    found = true;
                    break;
                }
                if pos * 8 - cnt + cur_w > end_bit {
                    break;
                }
                buf <<= (cur_w as! u64);
                cnt -= cur_w;
                cur_w = ((entry >> 24) & 0x7F) as! i32;
                cur_off = entry & 0x00FFFFFF;
            }
            if !found {
                break;
            }
        }

        // Inline linbits + sign extraction for x and y.
        if x != 0 {
            if x == 15 && linbits > 0 {
                if cnt < linbits {
                    while cnt <= 56 && pos < src_len {
                        let b: u64 = src[pos];
                        buf |= b << ((56 - cnt) as! u64);
                        cnt += 8;
                        pos += 1;
                    }
                }
                if cnt < linbits || pos * 8 - cnt + linbits > end_bit {
                    break;
                }
                x += (buf >> lin_sh) as! i32;
                buf <<= (linbits as! u64);
                cnt -= linbits;
            }
            if cnt < 1 {
                while cnt <= 56 && pos < src_len {
                    let b: u64 = src[pos];
                    buf |= b << ((56 - cnt) as! u64);
                    cnt += 8;
                    pos += 1;
                }
            }
            if cnt < 1 || pos * 8 - cnt + 1 > end_bit {
                break;
            }
            if (buf >> 63) != 0 {
                x = -x;
            }
            buf <<= 1;
            cnt -= 1;
        }

        if y != 0 {
            if y == 15 && linbits > 0 {
                if cnt < linbits {
                    while cnt <= 56 && pos < src_len {
                        let b: u64 = src[pos];
                        buf |= b << ((56 - cnt) as! u64);
                        cnt += 8;
                        pos += 1;
                    }
                }
                if cnt < linbits || pos * 8 - cnt + linbits > end_bit {
                    break;
                }
                y += (buf >> lin_sh) as! i32;
                buf <<= (linbits as! u64);
                cnt -= linbits;
            }
            if cnt < 1 {
                while cnt <= 56 && pos < src_len {
                    let b: u64 = src[pos];
                    buf |= b << ((56 - cnt) as! u64);
                    cnt += 8;
                    pos += 1;
                }
            }
            if cnt < 1 || pos * 8 - cnt + 1 > end_bit {
                break;
            }
            if (buf >> 63) != 0 {
                y = -y;
            }
            buf <<= 1;
            cnt -= 1;
        }

        is_buf[line] = x;
        is_buf[line + 1] = y;
        line += 2;
    }

    bit_buf_io = buf;
    bit_cnt_io = cnt;
    pos_io = pos;
    return line;
}

// Decodes all 576 Huffman spectral integers (`big_values` + `count1`) for one granule+channel.
// Returns `rzero` (first index at or beyond which all remaining spectral lines are zero).
fn mp3_decode_huffman_granule(
    br:      BitReader&,
    src:     const u8[:],
    hdr:     const Mp3Header&,
    info:    const Mp3GranuleInfo&,
    end_bit: i64,
    is_buf:  i32[:],
) -> i64 {
    guard is_buf.len >= MP3_GRANULE_SAMPLES else { return 0; }

    let sr = clamp(hdr.sr_idx, 0, 8);
    let big_end = clamp(info.big_values * 2, 0, MP3_GRANULE_SAMPLES);

    // Compute exact big_values region boundaries (`region1_start`, `region2_start`).
    var r1_start: i64 = 0;
    var r2_start: i64 = big_end;
    if !info.window_switching {
        let b1 = clamp(info.region0_count + 1, 0, 22);
        let b2 = clamp(info.region0_count + info.region1_count + 2, 0, 22);
        r1_start = MP3_SFB_LONG[sr * 23 + b1];
        r2_start = MP3_SFB_LONG[sr * 23 + b2];
    } else if info.block_type == 2 && !info.mixed_block {
        r1_start = 3 * MP3_SFB_SHORT[sr * 14 + 3];
        r2_start = MP3_GRANULE_SAMPLES;
    } else if info.block_type == 2 && info.mixed_block {
        if sr < 3 {
            r1_start = 36;
        } else if sr == 8 {
            r1_start = 64;
        } else {
            let sw: i64 = MP3_SFB_SHORT[sr * 14 + 4] - MP3_SFB_SHORT[sr * 14 + 3];
            r1_start = 36 + 2 * sw;
        }
        r2_start = MP3_GRANULE_SAMPLES;
    } else {
        r1_start = MP3_SFB_LONG[sr * 23 + 8];
        r2_start = MP3_GRANULE_SAMPLES;
    }
    r1_start = clamp(r1_start, 0, big_end);
    r2_start = clamp(r2_start, r1_start, big_end);

    var buf = br.bit_buf;
    var cnt = br.bit_count;
    var pos = br.byte_pos;

    // Decode big_values across the 3 regions with hoisted table parameters.
    var line = mp3_decode_huffman_region(src, info.table_select[0], 0, r1_start, end_bit, is_buf, buf, cnt, pos);
    if line == r1_start && r1_start < r2_start {
        line = mp3_decode_huffman_region(src, info.table_select[1], line, r2_start, end_bit, is_buf, buf, cnt, pos);
    }
    if line == r2_start && r2_start < big_end {
        line = mp3_decode_huffman_region(src, info.table_select[2], line, big_end, end_bit, is_buf, buf, cnt, pos);
    }

    // Decode count1 quadruples (`-1, 0, +1`) until `end_bit` or `576` lines with register-cached bit buffer.
    let src_len = src.len;
    let c1_table = info.count1table_select;
    while line + 3 < MP3_GRANULE_SAMPLES && pos * 8 - cnt < end_bit {
        if cnt < 12 {
            while cnt <= 32 && pos + 4 <= src_len {
                let b0: u64 = src[pos];
                let b1: u64 = src[pos + 1];
                let b2: u64 = src[pos + 2];
                let b3: u64 = src[pos + 3];
                let w:  u64 = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
                buf |= w << ((32 - cnt) as! u64);
                cnt += 32;
                pos += 4;
            }
            while cnt <= 56 && pos < src_len {
                let b: u64 = src[pos];
                buf |= b << ((56 - cnt) as! u64);
                cnt += 8;
                pos += 1;
            }
        }

        var quad: i32 = 0;
        var clen: i32 = 4;
        if c1_table == 0 {
            let peek: i64 = (buf >> 58) as! i64;
            let entry = MP3_COUNT1A_LUT[peek];
            clen = entry >> 4;
            quad = entry & 0x0F;
        } else {
            let peek = (buf >> 60) as! u32;
            quad = ((~peek) & 0x0F) as! i32;
            clen = 4;
        }

        if pos * 8 - cnt + clen > end_bit {
            break;
        }
        buf <<= (clen as! u64);
        cnt -= clen;

        var aborted = false;
        for s in 4 {
            if ((quad >> (3 - s)) & 1) != 0 {
                if cnt < 1 || pos * 8 - cnt >= end_bit {
                    line += s;
                    aborted = true;
                    break;
                }
                is_buf[line + s] = if (buf >> 63) != 0 { -1 } else { 1 };
                buf <<= 1;
                cnt -= 1;
            } else {
                is_buf[line + s] = 0;
            }
        }
        if aborted {
            break;
        }
        line += 4;
    }

    br.bit_buf = buf;
    br.bit_count = cnt;
    br.byte_pos = pos;
    return line;
}

// Appends `main_data` into `dec.reservoir`, keeping up to `MP3_MAX_MAIN_DATA_BEGIN` tail bytes.
fn mp3_reservoir_keep_tail(dec: Mp3Decoder&, total_len: i64) {
    let keep = min(total_len, MP3_MAX_MAIN_DATA_BEGIN);
    let drop = total_len - keep;
    if drop > 0 {
        for i in keep {
            dec.reservoir[i] = dec.reservoir[drop + i];
        }
    }
    dec.reservoir_len = keep;
}

// Decodes one complete MPEG-1 / MPEG-2 / MPEG-2.5 Layer III frame from `frame_src` into interleaved `out_pcm`.
// Skips Xing/Info/VBRI metadata frames cleanly (`frames_written == 0`).
// On mid-stream live-radio join where the bit reservoir lacks `main_data_begin` history, buffers this frame's
// main data and emits silence without failing so the following frame decodes immediately.
//
// Example:
//   let res = dec.decode_frame(stream[off..], pcm_buf);
//   if res.err.ok() { ... }
fn decode_frame(dec: Mp3Decoder&, frame_src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    let hdr, hdr_err = mp3_parse_header(frame_src);
    if !hdr_err.ok() {
        return DecodeResult { err: hdr_err };
    }
    if frame_src.len < hdr.frame_bytes {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }

    dec.last_header = hdr;
    dec.frames_seen += 1;

    // Skip Xing / Info / VBRI metadata frames without touching the bit reservoir or synthesis FIFO.
    if mp3_is_vbr_info_frame(frame_src[..hdr.frame_bytes], hdr) {
        return DecodeResult {
            bytes_consumed: hdr.frame_bytes,
            frames_written: 0,
            err:            CodecError.None,
        };
    }

    let nch: i64 = hdr.channels;
    let out_samples = hdr.samples_per_frame * nch;
    guard nch >= 1 && nch <= 2 && hdr.samples_per_frame >= 0 && out_samples >= 0 else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    if out_pcm.len < out_samples {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let side_off = 4 + (if hdr.has_crc { 2 } else { 0 });
    let main_off = side_off + hdr.side_info_bytes;
    let main_len = hdr.frame_bytes - main_off;
    guard side_off >= 4 && main_off >= side_off && main_len >= 0 && main_off + main_len <= frame_src.len && main_len <= MP3_RESERVOIR_CAP - MP3_MAX_MAIN_DATA_BEGIN else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }

    var si = Mp3SideInfo {};
    let si_err = mp3_parse_side_info(frame_src[side_off..main_off], hdr, si);
    if !si_err.ok() {
        return DecodeResult { err: si_err };
    }

    // If we joined mid-stream and don't have enough reservoir history yet, buffer this frame and emit silence.
    guard dec.reservoir_len >= 0 && dec.reservoir_len <= MP3_RESERVOIR_CAP else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }
    if si.main_data_begin > dec.reservoir_len {
        let total = dec.reservoir_len + main_len;
        if total <= MP3_RESERVOIR_CAP && total <= dec.reservoir.len {
            let dst = dec.reservoir[dec.reservoir_len..total];
            let src = frame_src[main_off..main_off + main_len];
            guard dst.len >= main_len && src.len >= main_len else {
                return DecodeResult { err: CodecError.CorruptedBitstream };
            }
            for i in main_len {
                dst[i] = src[i];
            }
            mp3_reservoir_keep_tail(dec, total);
        } else {
            let take = min(main_len, MP3_MAX_MAIN_DATA_BEGIN);
            let src_start = main_off + (main_len - take);
            guard take >= 0 && take <= dec.reservoir.len && src_start >= 0 && src_start + take <= frame_src.len else {
                return DecodeResult { err: CodecError.CorruptedBitstream };
            }
            let dst = dec.reservoir[..take];
            let src = frame_src[src_start..src_start + take];
            for i in take {
                dst[i] = src[i];
            }
            dec.reservoir_len = take;
        }
        guard out_samples <= out_pcm.len else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        for i in out_samples {
            out_pcm[i] = 0.0;
        }
        return DecodeResult {
            bytes_consumed: hdr.frame_bytes,
            frames_written: hdr.samples_per_frame,
            err:            CodecError.None,
        };
    }

    // Compact reservoir to the exact `main_data_begin` lookback bytes + append current frame's main_data.
    let mdb = si.main_data_begin;
    guard mdb >= 0 && mdb <= MP3_MAX_MAIN_DATA_BEGIN && dec.reservoir_len >= mdb else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }
    let shift = dec.reservoir_len - mdb;
    if shift > 0 {
        for i in mdb {
            dec.reservoir[i] = dec.reservoir[shift + i];
        }
    }
    let m_dst = dec.reservoir[mdb..mdb + main_len];
    let m_src = frame_src[main_off..main_off + main_len];
    for i in main_len {
        m_dst[i] = m_src[i];
    }
    let work_len = mdb + main_len;

    let is_mpeg1 = hdr.version == Mp3Version.Mpeg1;
    let is_stereo = hdr.channel_mode == Mp3ChannelMode.JointStereo && (hdr.mode_ext & 1) != 0;
    let ms_stereo = hdr.channel_mode == Mp3ChannelMode.JointStereo && (hdr.mode_ext & 2) != 0;

    var br = BitReader {};
    var is_buf: i32[576];
    var xr0:    f32[576];
    var xr1:    f32[576];
    var sb_buf: f32[576];

    for gr in hdr.num_granules {
        var rzero_ch: i64[2];
        for ch in nch {
            let g_idx = gr * 2 + ch;
            var info = si.granules[g_idx];
            let start_bit = mp3_bit_pos(br);
            let end_bit = min(start_bit + info.part2_3_length, work_len * 8);

            if info.part2_3_length > 0 {
                if is_mpeg1 {
                    let sf_err = mp3_read_scalefactors_v1(br, dec.reservoir[..work_len], hdr, si, gr, ch, info, dec);
                    if !sf_err.ok() {
                        mp3_reservoir_keep_tail(dec, work_len);
                        return DecodeResult { err: sf_err };
                    }
                } else {
                    let sf_err = mp3_read_scalefactors_v2(br, dec.reservoir[..work_len], hdr, ch, info, dec);
                    if !sf_err.ok() {
                        mp3_reservoir_keep_tail(dec, work_len);
                        return DecodeResult { err: sf_err };
                    }
                    si.granules[g_idx] = info;
                }

                rzero_ch[ch] = mp3_decode_huffman_granule(br, dec.reservoir[..work_len], hdr, info, end_bit, is_buf[..]);
            } else {
                rzero_ch[ch] = 0;
            }
            mp3_seek_bit(br, dec.reservoir[..work_len], end_bit);

            var gspec = Mp3GranuleSpec {
                sr_idx:         hdr.sr_idx,
                global_gain:    info.global_gain,
                block_type:     info.block_type,
                mixed_block:    info.mixed_block,
                preflag:        info.preflag,
                scalefac_scale: info.scalefac_scale,
            };
            gspec.subblock_gain[0] = info.subblock_gain[0];
            gspec.subblock_gain[1] = info.subblock_gain[1];
            gspec.subblock_gain[2] = info.subblock_gain[2];

            let sf_l = dec.sf_long[ch * 23..ch * 23 + 23];
            let sf_s = dec.sf_short[ch * 39..ch * 39 + 39];
            if ch == 0 {
                mp3_requantize_granule(gspec, sf_l, sf_s, is_buf[..], rzero_ch[0], xr0[..]);
            } else {
                mp3_requantize_granule(gspec, sf_l, sf_s, is_buf[..], rzero_ch[1], xr1[..]);
            }
        }

        // Joint stereo processing (MS + MPEG-1/MPEG-2 Intensity Stereo) before reordering.
        if nch == 2 && (ms_stereo || is_stereo) {
            let info0 = si.granules[gr * 2];
            let info1 = si.granules[gr * 2 + 1];
            let sspec = Mp3StereoSpec {
                sr_idx:          hdr.sr_idx,
                is_mpeg1:        is_mpeg1,
                ms_stereo:       ms_stereo,
                is_stereo:       is_stereo,
                intensity_scale: info1.intensity_scale,
                block_type:      info0.block_type,
                mixed_block:     info0.mixed_block,
                rzero_ch1:       rzero_ch[1],
            };
            mp3_stereo_process(
                sspec,
                dec.sf_long[23..46],
                dec.sf_short[39..78],
                dec.sf_ill_long[..],
                dec.sf_ill_short[..],
                xr0[..],
                xr1[..],
            );
        }

        // Per-channel reorder -> antialias -> hybrid IMDCT -> 32-subband polyphase synthesis.
        let gr_out_base = gr * MP3_GRANULE_SAMPLES * nch;
        for ch in nch {
            let info = si.granules[gr * 2 + ch];
            if ch == 0 {
                if info.block_type == 2 {
                    mp3_reorder_short(hdr.sr_idx, info.mixed_block, xr0[..]);
                    if info.mixed_block {
                        mp3_antialias(xr0[..], 2);
                    }
                } else {
                    mp3_antialias(xr0[..], 32);
                }
                mp3_hybrid_imdct(info.block_type, info.mixed_block, xr0[..], dec.overlap[0..576], sb_buf[..]);
                mp3_synth_polyphase(sb_buf[..], dec.synth_v[0..1024], dec.synth_v_pos[0], out_pcm[gr_out_base..], 0, nch);
            } else {
                if info.block_type == 2 {
                    mp3_reorder_short(hdr.sr_idx, info.mixed_block, xr1[..]);
                    if info.mixed_block {
                        mp3_antialias(xr1[..], 2);
                    }
                } else {
                    mp3_antialias(xr1[..], 32);
                }
                mp3_hybrid_imdct(info.block_type, info.mixed_block, xr1[..], dec.overlap[576..1152], sb_buf[..]);
                mp3_synth_polyphase(sb_buf[..], dec.synth_v[1024..2048], dec.synth_v_pos[1], out_pcm[gr_out_base..], 1, nch);
            }
        }
    }

    mp3_reservoir_keep_tail(dec, work_len);

    return DecodeResult {
        bytes_consumed: hdr.frame_bytes,
        frames_written: hdr.samples_per_frame,
        err:            CodecError.None,
    };
}

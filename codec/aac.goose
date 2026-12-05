// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose ISO/IEC 13818-7 & 14496-3 AAC-LC decoder (ADTS & raw AudioSpecificConfig).
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, UFCS method API.
namespace kometa_codec;

import std;
import .types;
import .bitreader;
import .aac_tables;

const AAC_FRAME_SAMPLES: i64 = 1024;
const AAC_SHORT_SAMPLES: i64 = 128;
const AAC_MAX_CHANNELS:  i64 = 2;
const AAC_MAX_SWB_LONG:  i64 = 51;
const AAC_MAX_SWB_SHORT: i64 = 15;
const AAC_MAX_GROUPS:    i64 = 8;
const AAC_MAX_TNS_FILTS: i64 = 8;
const AAC_MAX_TNS_ORDER: i64 = 20;
const AAC_MAX_SFB_SLOTS: i64 = 416; // 8 groups * 52 slots

// MPEG-4 Audio Object Type & ADTS constants.
const AAC_AOT_LC:            u8  = 2;
const AAC_ADTS_MIN_HDR:      i64 = 7;
const AAC_ADTS_CRC_HDR:      i64 = 9;
const AAC_ADTS_SYNC_B1_MASK: u8  = 0xF6;
const AAC_ADTS_SYNC_B1_VAL:  u8  = 0xF0;

// Syntax element IDs (ISO/IEC 14496-3 Table 4.10).
const AAC_ID_SCE: u32 = 0;
const AAC_ID_CPE: u32 = 1;
const AAC_ID_CCE: u32 = 2;
const AAC_ID_LFE: u32 = 3;
const AAC_ID_DSE: u32 = 4;
const AAC_ID_PCE: u32 = 5;
const AAC_ID_FIL: u32 = 6;
const AAC_ID_END: u32 = 7;

// Transform window sequence identifiers.
const AAC_WIN_ONLY_LONG:   u8 = 0;
const AAC_WIN_LONG_START:  u8 = 1;
const AAC_WIN_EIGHT_SHORT: u8 = 2;
const AAC_WIN_LONG_STOP:   u8 = 3;

// Huffman / special scalefactor band codebooks.
const AAC_HCB_ZERO:       u8 = 0;
const AAC_HCB_ESC:        u8 = 11;
const AAC_HCB_RESERVED:   u8 = 12;
const AAC_HCB_NOISE:      u8 = 13;
const AAC_HCB_INTENSITY2: u8 = 14;
const AAC_HCB_INTENSITY:  u8 = 15;

// Parsed 7/9-byte ADTS frame header.
struct AacAdtsHeader {
    is_mpeg2:          bool = false,
    protection_absent: bool = true,
    profile:           u8   = 1,
    sr_idx:            i64  = 0,
    sample_rate:       u32  = 0,
    channel_config:    u8   = 0,
    channels:          u8   = 0,
    frame_bytes:       i64  = 0,
    header_bytes:      i64  = 0,
    num_raw_blocks:    i64  = 1,
    samples_per_frame: i64  = 1024,
}

// Parsed MPEG-4 `AudioSpecificConfig` (for raw MP4/M4A/fMP4 access units).
struct AacAudioConfig {
    object_type:    u8  = 2,
    sr_idx:         i64 = 0,
    sample_rate:    u32 = 0,
    channel_config: u8  = 0,
    channels:       u8  = 0,
    frame_length:   i64 = 1024,
}

// Pulse coding descriptor within an individual channel stream.
struct AacPulseData {
    present:   bool  = false,
    num_pulse: i64   = 0,
    start_sfb: i64   = 0,
    offset:    u8[4] = [0; 4],
    amp:       u8[4] = [0; 4],
}

// Temporal Noise Shaping (TNS) filter set for one channel.
struct AacTnsData {
    present:       bool    = false,
    filt_count:    i64     = 0,
    n_filt:        u8[8]   = [0; 8],
    coef_res:      u8[8]   = [0; 8],
    filt_len:      u8[8]   = [0; 8],
    filt_order:    u8[8]   = [0; 8],
    filt_dir:      u8[8]   = [0; 8],
    filt_compress: u8[8]   = [0; 8],
    filt_coef:     u8[160] = [0; 160],
}

// Individual channel stream (ICS) metadata and decoded scalefactors.
struct AacIcsState {
    global_gain:       i32          = 0,
    window_seq:        u8           = 0,
    window_shape:      u8           = 0,
    max_sfb:           i64          = 0,
    num_windows:       i64          = 1,
    num_window_groups: i64          = 1,
    num_swb:           i64          = 0,
    tns_max_bands:     i64          = 0,
    group_len:         u8[8]        = [1, 0, 0, 0, 0, 0, 0, 0],
    sfb_cb:            u8[416]      = [0; 416],
    sf:                i16[416]     = [0; 416],
    pulse:             AacPulseData = AacPulseData { .. },
    tns:               AacTnsData   = AacTnsData { .. },
}

// Stateful zero-allocation AAC-LC decoder (plain `struct` for clean embedding in `AudioDecoder`).
// Pass by reference (`AacDecoder&`) and call `init_raw_asc`, `decode_adts_frame`, or `decode_raw_block`.
struct AacDecoder {
    last_header:    AacAdtsHeader = AacAdtsHeader { .. },
    sample_rate:    u32           = 0,
    sr_idx:         i64           = 0,
    channels:       u8            = 0,
    is_adts:        bool          = false,
    initialized:    bool          = false,
    frames_seen:    u64           = 0,
    prev_win_shape: u8[2]         = [0; 2],
    pns_rng:        u32           = 0x13579BDF,
    overlap:        f32[2048]     = [0.0; 2048],
    ics0:           AacIcsState   = AacIcsState { .. },
    ics1:           AacIcsState   = AacIcsState { .. },
    ms_used:        u8[416]       = [0; 416],
    quant0:         i32[1024]     = [0; 1024],
    quant1:         i32[1024]     = [0; 1024],
    spec0:          f32[1024]     = [0.0; 1024],
    spec1:          f32[1024]     = [0.0; 1024],
    time_buf:       f32[2048]     = [0.0; 2048],
    work_re:        f32[512]      = [0.0; 512],
    work_im:        f32[512]      = [0.0; 512],
}

// Resets overlap-add history, window shapes, and initialization state.
fn reset(dec: AacDecoder&) {
    dec.last_header = AacAdtsHeader { .. };
    dec.sample_rate = 0;
    dec.sr_idx = 0;
    dec.channels = 0;
    dec.is_adts = false;
    dec.initialized = false;
    dec.frames_seen = 0;
    dec.prev_win_shape[0] = 0;
    dec.prev_win_shape[1] = 0;
    dec.pns_rng = 0x13579BDF;
    for i in 2048 {
        dec.overlap[i] = 0.0;
    }
}

// Converts decoder state to the unified `AudioStreamInfo` descriptor.
fn to_audio_info(dec: const AacDecoder&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.AacAdts,
        sample_rate:     dec.sample_rate,
        channels:        dec.channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Converts a parsed `AacAdtsHeader` to the unified `AudioStreamInfo` descriptor.
fn to_audio_info(hdr: const AacAdtsHeader&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.AacAdts,
        sample_rate:     hdr.sample_rate,
        channels:        hdr.channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Maps an explicit MPEG-4 sampling frequency (Hz) to the standard SFB table index (0..12, ISO 14496-3 Table 4.85).
fn aac_sr_to_index(sample_rate: u32) -> i64 {
    if sample_rate >= 92017 { return 0; }
    if sample_rate >= 75132 { return 1; }
    if sample_rate >= 55426 { return 2; }
    if sample_rate >= 46009 { return 3; }
    if sample_rate >= 37566 { return 4; }
    if sample_rate >= 27713 { return 5; }
    if sample_rate >= 23004 { return 6; }
    if sample_rate >= 18783 { return 7; }
    if sample_rate >= 13856 { return 8; }
    if sample_rate >= 11502 { return 9; }
    if sample_rate >= 9391 { return 10; }
    return 11;
}

// Parses and validates a 7/9-byte AAC ADTS frame header.
//
// Example:
//   let hdr, err = kometa_codec::aac_parse_adts_header(frame);
fn aac_parse_adts_header(src: const u8[:]) -> AacAdtsHeader, CodecError {
    var hdr = AacAdtsHeader {};
    guard src.len >= AAC_ADTS_MIN_HDR else { return hdr, CodecError.NeedMoreInput; }

    let b0 = src[0];
    let b1 = src[1];
    let b2 = src[2];
    let b3 = src[3];
    let b4 = src[4];
    let b5 = src[5];
    let b6 = src[6];

    guard b0 == 0xFF && (b1 & AAC_ADTS_SYNC_B1_MASK) == AAC_ADTS_SYNC_B1_VAL else {
        return hdr, CodecError.InvalidMagic;
    }

    let profile: u8 = (b2 >> 6) & 0x03;
    guard profile == 1 else { return hdr, CodecError.UnsupportedFormat; }

    let sr_idx: i64 = (b2 >> 2) & 0x0F;
    guard sr_idx >= 0 && sr_idx < 13 else { return hdr, CodecError.UnsupportedSampleRate; }

    let ch_cfg: u8 = ((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03);
    guard ch_cfg <= 2 else { return hdr, CodecError.UnsupportedChannelLayout; }

    let prot_absent = (b1 & 0x01) != 0;
    let num_rdb: i64 = b6 & 0x03;
    let num_blocks = num_rdb + 1;
    let header_bytes: i64 = if prot_absent {
        AAC_ADTS_MIN_HDR
    } else if num_rdb == 0 {
        AAC_ADTS_CRC_HDR
    } else {
        AAC_ADTS_MIN_HDR + 2 * num_rdb + 2
    };

    let len_hi:    i64 = b3 & 0x03;
    let len_mid:   i64 = b4;
    let len_lo:    i64 = (b5 >> 5) & 0x07;
    let frame_len: i64 = (len_hi << 11) | (len_mid << 3) | len_lo;
    guard frame_len >= header_bytes else { return hdr, CodecError.InvalidHeader; }

    hdr.is_mpeg2 = (b1 & 0x08) != 0;
    hdr.protection_absent = prot_absent;
    hdr.profile = profile;
    hdr.sr_idx = sr_idx;
    hdr.sample_rate = AAC_SAMPLE_RATES[sr_idx];
    hdr.channel_config = ch_cfg;
    hdr.channels = ch_cfg;
    hdr.frame_bytes = frame_len;
    hdr.header_bytes = header_bytes;
    hdr.num_raw_blocks = num_blocks;
    hdr.samples_per_frame = num_blocks * AAC_FRAME_SAMPLES;
    return hdr, CodecError.None;
}

// Scans forward from `start_off` (skipping a leading ID3v2 tag if present) for a validated ADTS frame.
//
// Example:
//   let off, hdr, ok = kometa_codec::aac_find_adts_sync(stream, 0);
fn aac_find_adts_sync(src: const u8[:], start_off: i64) -> i64, AacAdtsHeader, bool {
    var hdr = AacAdtsHeader {};
    guard start_off >= 0 && start_off < src.len else { return 0, hdr, false; }
    var pos = start_off;

    if pos + 10 <= src.len && src[pos] == 'I' && src[pos + 1] == 'D' && src[pos + 2] == '3' {
        let s0: i64 = src[pos + 6] & 0x7F;
        let s1: i64 = src[pos + 7] & 0x7F;
        let s2: i64 = src[pos + 8] & 0x7F;
        let s3: i64 = src[pos + 9] & 0x7F;
        let body = (s0 << 21) | (s1 << 14) | (s2 << 7) | s3;
        let footer: i64 = if (src[pos + 5] & 0x10) != 0 { 10 } else { 0 };
        let next_pos = pos + 10 + body + footer;
        if next_pos <= src.len {
            pos = next_pos;
        }
    }

    while pos + AAC_ADTS_MIN_HDR <= src.len {
        if src[pos] == 0xFF && (src[pos + 1] & AAC_ADTS_SYNC_B1_MASK) == AAC_ADTS_SYNC_B1_VAL {
            let parsed, err = aac_parse_adts_header(src[pos..]);
            if err.ok() {
                let next_frame = pos + parsed.frame_bytes;
                if next_frame + AAC_ADTS_MIN_HDR <= src.len {
                    let next_hdr, next_err = aac_parse_adts_header(src[next_frame..]);
                    if next_err.ok() && next_hdr.sample_rate == parsed.sample_rate &&
                       next_hdr.profile == parsed.profile {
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

// Parses a `program_config_element()` from `br`, returning `(sr_idx, total_channels, err)`.
fn aac_parse_pce(br: BitReader&, src: const u8[:]) -> i64, u8, CodecError {
    let _tag, ok0 = br.read_u32(src, 4);
    let _obj, ok1 = br.read_u32(src, 2);
    let sr_idx, ok2 = br.read_u32(src, 4);
    let n_front, ok3 = br.read_u32(src, 4);
    let n_side, ok4 = br.read_u32(src, 4);
    let n_back, ok5 = br.read_u32(src, 4);
    let n_lfe, ok6 = br.read_u32(src, 2);
    let n_assoc, ok7 = br.read_u32(src, 3);
    let n_cc, ok8 = br.read_u32(src, 4);
    guard ok0 && ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8 else {
        return 0, 0, CodecError.CorruptedBitstream;
    }
    guard sr_idx < 13 else { return 0, 0, CodecError.UnsupportedSampleRate; }

    let mono_mix, ok_mm = br.read_u32(src, 1);
    guard ok_mm else { return 0, 0, CodecError.CorruptedBitstream; }
    if mono_mix != 0 {
        let _, ok_m = br.read_u32(src, 4);
        guard ok_m else { return 0, 0, CodecError.CorruptedBitstream; }
    }
    let stereo_mix, ok_sm = br.read_u32(src, 1);
    guard ok_sm else { return 0, 0, CodecError.CorruptedBitstream; }
    if stereo_mix != 0 {
        let _, ok_s = br.read_u32(src, 4);
        guard ok_s else { return 0, 0, CodecError.CorruptedBitstream; }
    }
    let matrix_mix, ok_mx = br.read_u32(src, 1);
    guard ok_mx else { return 0, 0, CodecError.CorruptedBitstream; }
    if matrix_mix != 0 {
        let _, ok_x = br.read_u32(src, 3);
        guard ok_x else { return 0, 0, CodecError.CorruptedBitstream; }
    }

    var total_ch: u32 = 0;
    let n_fsb = n_front + n_side + n_back;
    for _ in n_fsb {
        let v, ok_v = br.read_u32(src, 5);
        guard ok_v else { return 0, 0, CodecError.CorruptedBitstream; }
        total_ch += if (v & 0x10) != 0 { 2 } else { 1 };
    }
    for _ in n_lfe {
        let _, ok_l = br.read_u32(src, 4);
        guard ok_l else { return 0, 0, CodecError.CorruptedBitstream; }
        total_ch += 1;
    }
    for _ in n_assoc {
        let _, ok_a = br.read_u32(src, 4);
        guard ok_a else { return 0, 0, CodecError.CorruptedBitstream; }
    }
    for _ in n_cc {
        let _, ok_c = br.read_u32(src, 5);
        guard ok_c else { return 0, 0, CodecError.CorruptedBitstream; }
    }

    br.align_byte();
    let comment_bytes, ok_cb = br.read_u32(src, 8);
    guard ok_cb else { return 0, 0, CodecError.CorruptedBitstream; }
    for _ in comment_bytes {
        let _, ok_b = br.read_u32(src, 8);
        guard ok_b else { return 0, 0, CodecError.CorruptedBitstream; }
    }

    let ch_u8: u8 = if total_ch <= 255 { total_ch as! u8 } else { 255 };
    return sr_idx, ch_u8, CodecError.None;
}

// Parses a 2-byte+ MPEG-4 `AudioSpecificConfig` (ISO/IEC 14496-3 Section 1.6.2.1).
//
// Example:
//   let cfg, err = kometa_codec::aac_parse_audio_specific_config([0x12, 0x10]);
fn aac_parse_audio_specific_config(asc: const u8[:]) -> AacAudioConfig, CodecError {
    var cfg = AacAudioConfig {};
    guard asc.len >= 2 else { return cfg, CodecError.NeedMoreInput; }

    var br = BitReader {};
    var aot, ok0 = br.read_u32(asc, 5);
    guard ok0 else { return cfg, CodecError.InvalidHeader; }
    if aot == 31 {
        let ext, ok_ext = br.read_u32(asc, 6);
        guard ok_ext else { return cfg, CodecError.InvalidHeader; }
        aot = 32 + ext;
    }
    guard aot == AAC_AOT_LC else { return cfg, CodecError.UnsupportedFormat; }

    let sf_idx, ok1 = br.read_u32(asc, 4);
    guard ok1 else { return cfg, CodecError.InvalidHeader; }

    var sample_rate: u32 = 0;
    var sr_idx:      i64 = 0;
    if sf_idx == 15 {
        let sr_raw, ok_sr = br.read_u32(asc, 24);
        guard ok_sr else { return cfg, CodecError.InvalidHeader; }
        guard sr_raw >= 7350 && sr_raw <= 96000 else { return cfg, CodecError.UnsupportedSampleRate; }
        sample_rate = sr_raw;
        sr_idx = aac_sr_to_index(sr_raw);
    } else {
        guard sf_idx < 13 else { return cfg, CodecError.UnsupportedSampleRate; }
        sr_idx = sf_idx;
        sample_rate = AAC_SAMPLE_RATES[sr_idx];
    }

    let ch_cfg, ok2 = br.read_u32(asc, 4);
    guard ok2 else { return cfg, CodecError.InvalidHeader; }
    guard ch_cfg <= 2 else { return cfg, CodecError.UnsupportedChannelLayout; }

    // GASpecificConfig (ISO 14496-3 Section 4.4.1.1).
    let frame_len_flag, ok3 = br.read_u32(asc, 1);
    let depends_core, ok4 = br.read_u32(asc, 1);
    guard ok3 && ok4 else { return cfg, CodecError.InvalidHeader; }
    guard frame_len_flag == 0 else { return cfg, CodecError.UnsupportedBlockSize; }

    if depends_core != 0 {
        let _, ok_cd = br.read_u32(asc, 14);
        guard ok_cd else { return cfg, CodecError.InvalidHeader; }
    }
    let ext_flag, ok5 = br.read_u32(asc, 1);
    guard ok5 else { return cfg, CodecError.InvalidHeader; }
    let _ = ext_flag;

    var channels: u8 = ch_cfg as! u8;
    if ch_cfg == 0 && br.bits_remaining(asc) >= 32 {
        let pce_sr, pce_ch, pce_err = aac_parse_pce(br, asc);
        if !pce_err.ok() {
            return cfg, pce_err;
        }
        guard pce_ch >= 1 && pce_ch <= 2 else { return cfg, CodecError.UnsupportedChannelLayout; }
        channels = pce_ch;
        sr_idx = pce_sr;
        sample_rate = AAC_SAMPLE_RATES[sr_idx];
    }

    cfg.object_type = aot as! u8;
    cfg.sr_idx = sr_idx;
    cfg.sample_rate = sample_rate;
    cfg.channel_config = ch_cfg as! u8;
    cfg.channels = channels;
    cfg.frame_length = AAC_FRAME_SAMPLES;
    return cfg, CodecError.None;
}

// Initializes `dec` from a raw MPEG-4 `AudioSpecificConfig` payload (e.g. MP4 `esds` descriptor).
//
// Example:
//   var dec = kometa_codec::AacDecoder { .. };
//   let err = dec.init_raw_asc([0x12, 0x10]);
fn init_raw_asc(dec: AacDecoder&, asc: const u8[:]) -> CodecError {
    dec.reset();
    let cfg, err = aac_parse_audio_specific_config(asc);
    if !err.ok() {
        return err;
    }
    dec.sample_rate = cfg.sample_rate;
    dec.sr_idx = cfg.sr_idx;
    dec.channels = cfg.channels;
    dec.is_adts = false;
    dec.initialized = true;
    return CodecError.None;
}

// Decodes one Huffman symbol using `AAC_HUFF_LUT` starting at `root_off` (7 bits/stage).
inline fn aac_huff_decode(br: BitReader&, src: const u8[:], root_off: i64) -> u32, bool {
    var off = root_off;
    var w: i32 = 7;
    for _ in 4 {
        if br.bit_count < w {
            br.refill(src);
        }
        let peek = br.peek_u32(w) as i64;
        let idx = off + peek;
        guard idx >= 0 && idx < AAC_HUFF_LUT.len else { return 0, false; }
        let entry = AAC_HUFF_LUT[idx];
        if (entry & 0x80000000) == 0 {
            let clen = ((entry >> 24) & 0x0F) as! i32;
            guard br.bit_count >= clen else { return 0, false; }
            br.consume(clen);
            return entry & 0x00FFFFFF, true;
        }
        guard br.bit_count >= w else { return 0, false; }
        br.consume(w);
        w = ((entry >> 24) & 0x0F) as! i32;
        off = entry & 0x00FFFFFF;
    }
    return 0, false;
}

// Reads an AAC codebook-11 escape magnitude (`1..1` prefix + `0` + `(n + 4)` bits -> `16..8191`).
inline fn aac_read_escape(br: BitReader&, src: const u8[:]) -> i32, bool {
    var n: i32 = 0;
    loop {
        if br.bit_count == 0 {
            br.refill(src);
            guard br.bit_count > 0 else { return 0, false; }
        }
        let inv = ~br.bit_buf;
        if inv != 0 {
            let ones = clz(inv) as! i32;
            if ones < br.bit_count {
                let total = n + ones;
                guard total <= 8 else { return 0, false; }
                br.consume(ones + 1);
                let bits = total + 4;
                let word, ok = br.read_u32(src, bits);
                guard ok else { return 0, false; }
                let val: i32 = (1 << bits) + (word as! i32);
                guard val <= 8191 else { return 0, false; }
                return val, true;
            }
        }
        n += br.bit_count;
        guard n <= 8 else { return 0, false; }
        br.bit_buf = 0;
        br.bit_count = 0;
    }
}

// Parses `ics_info()` (ISO 14496-3 Table 4.6) into `ics`.
fn aac_parse_ics_info(
    br:     BitReader&,
    src:    const u8[:],
    sr_idx: i64,
    ics:    AacIcsState&,
) -> CodecError {
    guard sr_idx >= 0 && sr_idx < 13 else { return CodecError.UnsupportedSampleRate; }
    let res, ok0 = br.read_u32(src, 1);
    let wseq, ok1 = br.read_u32(src, 2);
    let wshp, ok2 = br.read_u32(src, 1);
    guard ok0 && ok1 && ok2 else { return CodecError.CorruptedBitstream; }
    guard res == 0 else { return CodecError.ReservedField; }

    ics.window_seq = wseq as! u8;
    ics.window_shape = wshp as! u8;
    ics.num_window_groups = 1;
    ics.group_len[0] = 1;

    if ics.window_seq == AAC_WIN_EIGHT_SHORT {
        let msfb, ok3 = br.read_u32(src, 4);
        let sfg, ok4 = br.read_u32(src, 7);
        guard ok3 && ok4 else { return CodecError.CorruptedBitstream; }
        ics.num_windows = 8;
        ics.num_swb = AAC_NUM_SWB_SHORT[sr_idx];
        ics.tns_max_bands = AAC_TNS_MAX_BANDS_SHORT[sr_idx];
        ics.max_sfb = msfb;

        var g_idx: i64 = 0;
        for b in 7 {
            let bit = (sfg >> ((6 - b) as! u32)) & 1;
            if bit != 0 {
                ics.group_len[g_idx] += 1;
            } else {
                g_idx += 1;
                guard g_idx < AAC_MAX_GROUPS else { return CodecError.CorruptedBitstream; }
                ics.group_len[g_idx] = 1;
            }
        }
        ics.num_window_groups = g_idx + 1;
    } else {
        let msfb, ok3 = br.read_u32(src, 6);
        let pred, ok4 = br.read_u32(src, 1);
        guard ok3 && ok4 else { return CodecError.CorruptedBitstream; }
        guard pred == 0 else { return CodecError.UnsupportedFormat; }
        ics.num_windows = 1;
        ics.num_swb = AAC_NUM_SWB_LONG[sr_idx];
        ics.tns_max_bands = AAC_TNS_MAX_BANDS_LONG[sr_idx];
        ics.max_sfb = msfb;
    }

    guard ics.max_sfb <= ics.num_swb else { return CodecError.CorruptedBitstream; }
    return CodecError.None;
}

// Parses `section_data()` (ISO 14496-3 Table 4.46) into `ics.sfb_cb`.
fn aac_parse_section_data(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let sect_bits: i32 = if is_short { 3 } else { 5 };
    let esc_val:   u32 = ((1 as u32) << (sect_bits as! u32)) - 1;

    for g in ics.num_window_groups {
        let g_off = g * 52;
        var k: i64 = 0;
        while k < ics.max_sfb {
            let cb, ok_cb = br.read_u32(src, 4);
            guard ok_cb else { return CodecError.CorruptedBitstream; }
            guard cb != AAC_HCB_RESERVED else { return CodecError.InvalidHuffmanCode; }

            var sect_len: i64 = 0;
            loop {
                let incr, ok_i = br.read_u32(src, sect_bits);
                guard ok_i else { return CodecError.CorruptedBitstream; }
                sect_len += incr;
                guard k + sect_len <= ics.max_sfb else { return CodecError.CorruptedBitstream; }
                if incr < esc_val {
                    break;
                }
            }
            let sect_end = k + sect_len;
            let cb_u8 = cb as! u8;
            for sfb in k..sect_end {
                ics.sfb_cb[g_off + sfb] = cb_u8;
            }
            k = sect_end;
        }
    }
    return CodecError.None;
}

// Parses `scale_factor_data()` (ISO 14496-3 Table 4.47) into `ics.sf`.
fn aac_parse_scalefactors(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    var sf_val:      i32  = ics.global_gain;
    var noise_nrg:   i32  = ics.global_gain - 90;
    var is_pos:      i32  = 0;
    var noise_first: bool = true;
    let sf_root: i64 = AAC_HUFF_ROOT_OFF[0];

    for g in ics.num_window_groups {
        let g_off = g * 52;
        for sfb in ics.max_sfb {
            let cb = ics.sfb_cb[g_off + sfb];
            if cb == AAC_HCB_ZERO {
                ics.sf[g_off + sfb] = 0;
            } else if cb == AAC_HCB_INTENSITY || cb == AAC_HCB_INTENSITY2 {
                let sym, ok = aac_huff_decode(br, src, sf_root);
                guard ok else { return CodecError.InvalidHuffmanCode; }
                is_pos += (sym as! i32) - 60;
                ics.sf[g_off + sfb] = clamp(is_pos, -155, 100) as! i16;
            } else if cb == AAC_HCB_NOISE {
                if noise_first {
                    noise_first = false;
                    let raw, ok = br.read_u32(src, 9);
                    guard ok else { return CodecError.CorruptedBitstream; }
                    noise_nrg += (raw as! i32) - 256;
                } else {
                    let sym, ok = aac_huff_decode(br, src, sf_root);
                    guard ok else { return CodecError.InvalidHuffmanCode; }
                    noise_nrg += (sym as! i32) - 60;
                }
                ics.sf[g_off + sfb] = clamp(noise_nrg, -100, 155) as! i16;
            } else {
                let sym, ok = aac_huff_decode(br, src, sf_root);
                guard ok else { return CodecError.InvalidHuffmanCode; }
                sf_val += (sym as! i32) - 60;
                guard sf_val >= 0 && sf_val <= 255 else { return CodecError.CorruptedBitstream; }
                ics.sf[g_off + sfb] = sf_val as! i16;
            }
        }
    }
    return CodecError.None;
}

// Parses `pulse_data()` (ISO 14496-3 Table 4.7).
fn aac_parse_pulse_data(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    let pres, ok0 = br.read_u32(src, 1);
    guard ok0 else { return CodecError.CorruptedBitstream; }
    ics.pulse.present = pres != 0;
    if !ics.pulse.present {
        return CodecError.None;
    }
    guard ics.window_seq != AAC_WIN_EIGHT_SHORT else { return CodecError.CorruptedBitstream; }

    let np_m1, ok1 = br.read_u32(src, 2);
    let ssfb, ok2 = br.read_u32(src, 6);
    guard ok1 && ok2 else { return CodecError.CorruptedBitstream; }
    let np:    i64 = (np_m1 as i64) + 1;
    let sfb_i: i64 = ssfb;
    guard sfb_i < ics.num_swb else { return CodecError.CorruptedBitstream; }

    ics.pulse.num_pulse = np;
    ics.pulse.start_sfb = sfb_i;
    for i in np {
        let off, ok_o = br.read_u32(src, 5);
        let amp, ok_a = br.read_u32(src, 4);
        guard ok_o && ok_a else { return CodecError.CorruptedBitstream; }
        ics.pulse.offset[i] = off as! u8;
        ics.pulse.amp[i] = amp as! u8;
    }
    return CodecError.None;
}

// Parses `tns_data()` (ISO 14496-3 Table 4.48).
fn aac_parse_tns_data(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    let pres, ok0 = br.read_u32(src, 1);
    guard ok0 else { return CodecError.CorruptedBitstream; }
    ics.tns.present = pres != 0;
    ics.tns.filt_count = 0;
    if !ics.tns.present {
        return CodecError.None;
    }

    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let nf_bits:  i32 = if is_short { 1 } else { 2 };
    let len_bits: i32 = if is_short { 4 } else { 6 };
    let ord_bits: i32 = if is_short { 3 } else { 5 };
    let max_ord:  i64 = if is_short { 7 } else { 12 };

    var total_f: i64 = 0;
    for w in ics.num_windows {
        let nf, ok_nf = br.read_u32(src, nf_bits);
        guard ok_nf else { return CodecError.CorruptedBitstream; }
        ics.tns.n_filt[w] = nf as! u8;
        if nf == 0 {
            ics.tns.coef_res[w] = 0;
            continue;
        }
        let cres, ok_cr = br.read_u32(src, 1);
        guard ok_cr else { return CodecError.CorruptedBitstream; }
        ics.tns.coef_res[w] = cres as! u8;

        for _ in nf {
            let flen, ok_fl = br.read_u32(src, len_bits);
            let ford, ok_fo = br.read_u32(src, ord_bits);
            guard ok_fl && ok_fo else { return CodecError.CorruptedBitstream; }
            let ord_i: i64 = ford;
            guard ord_i <= max_ord else { return CodecError.CorruptedBitstream; }
            guard total_f < AAC_MAX_TNS_FILTS else { return CodecError.CorruptedBitstream; }

            ics.tns.filt_len[total_f] = flen as! u8;
            ics.tns.filt_order[total_f] = ford as! u8;
            if ord_i > 0 {
                let dir, ok_d = br.read_u32(src, 1);
                let cmp, ok_c = br.read_u32(src, 1);
                guard ok_d && ok_c else { return CodecError.CorruptedBitstream; }
                ics.tns.filt_dir[total_f] = dir as! u8;
                ics.tns.filt_compress[total_f] = cmp as! u8;
                let cbits: i32 = (if cres != 0 { 4 } else { 3 }) - (cmp as! i32);
                let base = total_f * AAC_MAX_TNS_ORDER;
                for i in ord_i {
                    let cf, ok_cf = br.read_u32(src, cbits);
                    guard ok_cf else { return CodecError.CorruptedBitstream; }
                    ics.tns.filt_coef[base + i] = cf as! u8;
                }
            } else {
                ics.tns.filt_dir[total_f] = 0;
                ics.tns.filt_compress[total_f] = 0;
            }
            total_f += 1;
        }
    }
    ics.tns.filt_count = total_f;
    return CodecError.None;
}

// Zeroes `n` elements of `dst` (`checkfree`).
checkfree fn aac_zero_i32(dst: i32[:], n: i64) {
    guard n >= 0 && dst.len >= n else { return; }
    for i in n {
        dst[i] = 0;
    }
}

// Zeroes `n` elements of `dst` (`checkfree`).
checkfree fn aac_zero_f32(dst: f32[:], n: i64) {
    guard n >= 0 && dst.len >= n else { return; }
    for i in n {
        dst[i] = 0.0;
    }
}

// Decodes `spectral_data()` into quantized integer coefficients `quant[0..1024]`.
fn aac_decode_spectral_data(
    br:     BitReader&,
    src:    const u8[:],
    sr_idx: i64,
    ics:    const AacIcsState&,
    quant:  i32[:],
) -> CodecError {
    guard sr_idx >= 0 && sr_idx < 13 && quant.len >= AAC_FRAME_SAMPLES else {
        return CodecError.CorruptedBitstream;
    }
    aac_zero_i32(quant, AAC_FRAME_SAMPLES);
    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };

    var win_base: i64 = 0;
    for g in ics.num_window_groups {
        let g_off = g * 52;
        let glen: i64 = ics.group_len[g];
        guard win_base + glen <= 8 else { return CodecError.CorruptedBitstream; }

        for sfb in ics.max_sfb {
            let cb = ics.sfb_cb[g_off + sfb];
            if cb == AAC_HCB_ZERO || cb >= AAC_HCB_NOISE {
                continue;
            }
            guard cb >= 1 && cb <= 11 else { return CodecError.InvalidHuffmanCode; }

            let s0: i64 = if is_short {
                AAC_SWB_OFFSET_SHORT[swb_base + sfb]
            } else {
                AAC_SWB_OFFSET_LONG[swb_base + sfb]
            };
            let s1: i64 = if is_short {
                AAC_SWB_OFFSET_SHORT[swb_base + sfb + 1]
            } else {
                AAC_SWB_OFFSET_LONG[swb_base + sfb + 1]
            };
            let root_off: i64 = AAC_HUFF_ROOT_OFF[cb];

            for w in glen {
                let win_off = (win_base + w) * 128;
                if cb <= 2 {
                    // 4-tuple signed {-1, 0, 1}
                    var k = s0;
                    while k + 3 < s1 {
                        let p, ok = aac_huff_decode(br, src, root_off);
                        guard ok else { return CodecError.InvalidHuffmanCode; }
                        quant[win_off + k] = ((p & 3) as! i32) - 1;
                        quant[win_off + k + 1] = (((p >> 2) & 3) as! i32) - 1;
                        quant[win_off + k + 2] = (((p >> 4) & 3) as! i32) - 1;
                        quant[win_off + k + 3] = (((p >> 6) & 3) as! i32) - 1;
                        k += 4;
                    }
                } else if cb <= 4 {
                    // 4-tuple unsigned {0, 1, 2} + sign bits
                    var k = s0;
                    while k + 3 < s1 {
                        let p, ok = aac_huff_decode(br, src, root_off);
                        guard ok else { return CodecError.InvalidHuffmanCode; }
                        var v0 = (p & 3) as! i32;
                        var v1 = ((p >> 2) & 3) as! i32;
                        var v2 = ((p >> 4) & 3) as! i32;
                        var v3 = ((p >> 6) & 3) as! i32;
                        if v0 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v0 = -v0; }
                        }
                        if v1 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v1 = -v1; }
                        }
                        if v2 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v2 = -v2; }
                        }
                        if v3 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v3 = -v3; }
                        }
                        quant[win_off + k] = v0;
                        quant[win_off + k + 1] = v1;
                        quant[win_off + k + 2] = v2;
                        quant[win_off + k + 3] = v3;
                        k += 4;
                    }
                } else if cb <= 6 {
                    // 2-tuple signed {-4..4}
                    var k = s0;
                    while k + 1 < s1 {
                        let p, ok = aac_huff_decode(br, src, root_off);
                        guard ok else { return CodecError.InvalidHuffmanCode; }
                        quant[win_off + k] = ((p & 15) as! i32) - 4;
                        quant[win_off + k + 1] = (((p >> 4) & 15) as! i32) - 4;
                        k += 2;
                    }
                } else if cb <= 10 {
                    // 2-tuple unsigned {0..12} + sign bits
                    var k = s0;
                    while k + 1 < s1 {
                        let p, ok = aac_huff_decode(br, src, root_off);
                        guard ok else { return CodecError.InvalidHuffmanCode; }
                        var v0 = (p & 31) as! i32;
                        var v1 = ((p >> 5) & 31) as! i32;
                        if v0 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v0 = -v0; }
                        }
                        if v1 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v1 = -v1; }
                        }
                        quant[win_off + k] = v0;
                        quant[win_off + k + 1] = v1;
                        k += 2;
                    }
                } else {
                    // Codebook 11: 2-tuple unsigned {0..16} + sign bits + escape sequences
                    var k = s0;
                    while k + 1 < s1 {
                        let p, ok = aac_huff_decode(br, src, root_off);
                        guard ok else { return CodecError.InvalidHuffmanCode; }
                        var v0 = (p & 31) as! i32;
                        var v1 = ((p >> 5) & 31) as! i32;
                        var s0_neg = false;
                        var s1_neg = false;
                        if v0 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            s0_neg = s != 0;
                        }
                        if v1 != 0 {
                            let s, oks = br.read_u32(src, 1);
                            guard oks else { return CodecError.CorruptedBitstream; }
                            s1_neg = s != 0;
                        }
                        if v0 == 16 {
                            let esc, oke = aac_read_escape(br, src);
                            guard oke else { return CodecError.InvalidHuffmanCode; }
                            v0 = esc;
                        }
                        if v1 == 16 {
                            let esc, oke = aac_read_escape(br, src);
                            guard oke else { return CodecError.InvalidHuffmanCode; }
                            v1 = esc;
                        }
                        quant[win_off + k] = if s0_neg { -v0 } else { v0 };
                        quant[win_off + k + 1] = if s1_neg { -v1 } else { v1 };
                        k += 2;
                    }
                }
            }
        }
        win_base += glen;
    }
    return CodecError.None;
}

// Parses one complete `individual_channel_stream()` (header, sections, scalefactors, pulse, TNS, spectral).
fn aac_decode_ics(
    br:            BitReader&,
    src:           const u8[:],
    sr_idx:        i64,
    common_window: bool,
    ics:           AacIcsState&,
    quant:         i32[:],
) -> CodecError {
    let gg, ok0 = br.read_u32(src, 8);
    guard ok0 else { return CodecError.CorruptedBitstream; }
    ics.global_gain = gg as! i32;

    if !common_window {
        let info_err = aac_parse_ics_info(br, src, sr_idx, ics);
        if !info_err.ok() {
            return info_err;
        }
    }

    let sec_err = aac_parse_section_data(br, src, ics);
    if !sec_err.ok() {
        return sec_err;
    }

    let sf_err = aac_parse_scalefactors(br, src, ics);
    if !sf_err.ok() {
        return sf_err;
    }

    let pls_err = aac_parse_pulse_data(br, src, ics);
    if !pls_err.ok() {
        return pls_err;
    }

    let tns_err = aac_parse_tns_data(br, src, ics);
    if !tns_err.ok() {
        return tns_err;
    }

    let gain_ctrl, ok_gc = br.read_u32(src, 1);
    guard ok_gc else { return CodecError.CorruptedBitstream; }
    guard gain_ctrl == 0 else { return CodecError.UnsupportedFormat; }

    return aac_decode_spectral_data(br, src, sr_idx, ics, quant);
}

// Applies pulse offsets to quantized integer spectral bins (long blocks only).
fn aac_apply_pulse(sr_idx: i64, ics: const AacIcsState&, quant: i32[:]) -> CodecError {
    if !ics.pulse.present {
        return CodecError.None;
    }
    guard sr_idx >= 0 && sr_idx < 13 && quant.len >= AAC_FRAME_SAMPLES else {
        return CodecError.CorruptedBitstream;
    }
    var k: i64 = AAC_SWB_OFFSET_LONG[sr_idx * 52 + ics.pulse.start_sfb];
    for i in ics.pulse.num_pulse {
        k += ics.pulse.offset[i];
        guard k >= 0 && k < AAC_FRAME_SAMPLES else { return CodecError.CorruptedBitstream; }
        let amp: i32 = ics.pulse.amp[i];
        if quant[k] > 0 {
            quant[k] += amp;
        } else {
            quant[k] -= amp;
        }
    }
    return CodecError.None;
}

// Resolves the spectral bin range `[s0, s1)` for scale-factor band `sfb` in one window (`checkfree`).
checkfree inline fn aac_swb_band_range(is_short: bool, swb_base: i64, sfb: i64) -> i64, i64, bool {
    let off_idx = swb_base + sfb;
    let idx1 = off_idx + 1;
    if is_short {
        let swb_s = AAC_SWB_OFFSET_SHORT[..];
        guard off_idx >= 0 && off_idx < swb_s.len && idx1 >= 0 && idx1 < swb_s.len else {
            return 0, 0, false;
        }
        let s0: i64 = swb_s[off_idx];
        let s1: i64 = swb_s[idx1];
        guard s0 >= 0 && s0 <= s1 && s1 <= 128 else { return 0, 0, false; }
        return s0, s1, true;
    }
    let swb_l = AAC_SWB_OFFSET_LONG[..];
    guard off_idx >= 0 && off_idx < swb_l.len && idx1 >= 0 && idx1 < swb_l.len else {
        return 0, 0, false;
    }
    let s0: i64 = swb_l[off_idx];
    let s1: i64 = swb_l[idx1];
    guard s0 >= 0 && s0 <= s1 && s1 <= 1024 else { return 0, 0, false; }
    return s0, s1, true;
}

// Requantizes normal spectral bands (`1..11`) and synthesizes uncorrelated PNS bands (`13`).
// Folds `1/32768 = 2^-15 = 2^(0.25 * -60)` into the gain exponent for normalized `[-1.0, 1.0]` output.
checkfree fn aac_requantize_channel(
    sr_idx:  i64,
    ics:     const AacIcsState&,
    quant:   const i32[:],
    spec:    f32[:],
    pns_rng: u32&,
) {
    guard sr_idx >= 0 && sr_idx < 13 else { return; }
    guard quant.len >= AAC_FRAME_SAMPLES && spec.len >= AAC_FRAME_SAMPLES else { return; }
    aac_zero_f32(spec, AAC_FRAME_SAMPLES);

    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_cap:  i64 = if is_short { 16 } else { 52 };
    guard ics.max_sfb >= 0 && ics.max_sfb < swb_cap else { return; }

    var rng = pns_rng;
    var win_base: i64 = 0;
    for g in ics.num_window_groups {
        guard g >= 0 && g < AAC_MAX_GROUPS else { break; }
        let g_off = g * 52;
        let glen: i64 = ics.group_len[g];
        guard glen >= 0 && win_base + glen <= 8 else { break; }

        for sfb in ics.max_sfb {
            let g_sfb = g_off + sfb;
            guard g_sfb >= 0 && g_sfb < AAC_MAX_SFB_SLOTS else { break; }
            let cb = ics.sfb_cb[g_sfb];
            if cb == AAC_HCB_ZERO || cb == AAC_HCB_INTENSITY || cb == AAC_HCB_INTENSITY2 {
                continue;
            }
            let s0, s1, band_ok = aac_swb_band_range(is_short, swb_base, sfb);
            if !band_ok {
                break;
            }
            let bw = s1 - s0;
            let sf_val: i32 = ics.sf[g_sfb];
            if cb == AAC_HCB_NOISE {
                let gain = aac_gain_pow2(sf_val - 60);
                for w in glen {
                    let lo = (win_base + w) * 128 + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= spec.len else { break; }
                    let sp_band = spec[lo..hi];
                    var energy: f32 = 0.0;
                    for k in sp_band.len {
                        rng = rng * 1664525 + 1013904223;
                        let r_f: f32 = rng as! i32;
                        sp_band[k] = r_f;
                        energy += r_f * r_f;
                    }
                    let scale = if energy > 0.0 { gain * aac_rsqrt_f32(energy) } else { 0.0 };
                    for k in sp_band.len {
                        sp_band[k] *= scale;
                    }
                }
            } else {
                let gain = aac_gain_pow2(sf_val - 160);
                for w in glen {
                    let lo = (win_base + w) * 128 + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= quant.len && hi <= spec.len else { break; }
                    let q_band = quant[lo..hi];
                    let sp_band = spec[lo..hi];
                    guard q_band.len >= sp_band.len else { break; }
                    for k in sp_band.len {
                        let q = q_band[k];
                        sp_band[k] = if q != 0 { aac_pow43_signed(q) * gain } else { 0.0 };
                    }
                }
            }
        }
        win_base += glen;
    }
    pns_rng = rng;
}

// Applies M/S stereo butterflies and PNS noise correlation in-place across a CPE pair (`checkfree`).
checkfree fn aac_apply_ms_and_pns_corr(
    sr_idx:          i64,
    ics0:            const AacIcsState&,
    ics1:            const AacIcsState&,
    ms_mask_present: u32,
    ms_used:         const u8[:],
    spec0:           f32[:],
    spec1:           f32[:],
) {
    guard ms_mask_present == 1 || ms_mask_present == 2 else { return; }
    guard sr_idx >= 0 && sr_idx < 13 && ms_used.len >= AAC_MAX_SFB_SLOTS else { return; }
    guard spec0.len >= AAC_FRAME_SAMPLES && spec1.len >= AAC_FRAME_SAMPLES else { return; }

    let is_short = ics0.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_cap:  i64 = if is_short { 16 } else { 52 };
    guard ics0.max_sfb >= 0 && ics0.max_sfb < swb_cap else { return; }

    var win_base: i64 = 0;
    for g in ics0.num_window_groups {
        guard g >= 0 && g < AAC_MAX_GROUPS else { break; }
        let g_off = g * 52;
        let glen: i64 = ics0.group_len[g];
        guard glen >= 0 && win_base + glen <= 8 else { break; }

        for sfb in ics0.max_sfb {
            let g_sfb = g_off + sfb;
            guard g_sfb >= 0 && g_sfb < AAC_MAX_SFB_SLOTS else { break; }
            let active = ms_mask_present == 2 || ms_used[g_sfb] != 0;
            if !active {
                continue;
            }
            let cb0 = ics0.sfb_cb[g_sfb];
            let cb1 = ics1.sfb_cb[g_sfb];
            let s0, s1, band_ok = aac_swb_band_range(is_short, swb_base, sfb);
            if !band_ok {
                break;
            }
            let bw = s1 - s0;

            if cb0 < AAC_HCB_NOISE && cb1 < AAC_HCB_NOISE {
                for w in glen {
                    let lo = (win_base + w) * 128 + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= spec0.len && hi <= spec1.len else { break; }
                    let b0 = spec0[lo..hi];
                    let b1 = spec1[lo..hi];
                    guard b1.len >= b0.len else { break; }
                    for k in b0.len {
                        let m = b0[k];
                        let s = b1[k];
                        b0[k] = m + s;
                        b1[k] = m - s;
                    }
                }
            } else if cb0 == AAC_HCB_NOISE && cb1 == AAC_HCB_NOISE {
                // Correlated PNS: copy normalized ch0 noise vector scaled to ch1's target energy.
                let gain1 = aac_gain_pow2((ics1.sf[g_sfb] as i32) - 60);
                for w in glen {
                    let lo = (win_base + w) * 128 + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= spec0.len && hi <= spec1.len else { break; }
                    let b0 = spec0[lo..hi];
                    let b1 = spec1[lo..hi];
                    guard b0.len >= b1.len else { break; }
                    var energy0: f32 = 0.0;
                    for k in b0.len {
                        let v = b0[k];
                        energy0 += v * v;
                    }
                    let ratio = if energy0 > 0.0 { gain1 * aac_rsqrt_f32(energy0) } else { 0.0 };
                    for k in b1.len {
                        b1[k] = b0[k] * ratio;
                    }
                }
            }
        }
        win_base += glen;
    }
}

// Applies Intensity Stereo scaling from `spec0` into `spec1` (`checkfree`).
checkfree fn aac_apply_intensity_stereo(
    sr_idx:          i64,
    ics1:            const AacIcsState&,
    ms_mask_present: u32,
    ms_used:         const u8[:],
    spec0:           const f32[:],
    spec1:           f32[:],
) {
    guard sr_idx >= 0 && sr_idx < 13 && ms_used.len >= AAC_MAX_SFB_SLOTS else { return; }
    guard spec0.len >= AAC_FRAME_SAMPLES && spec1.len >= AAC_FRAME_SAMPLES else { return; }

    let is_short = ics1.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_cap:  i64 = if is_short { 16 } else { 52 };
    guard ics1.max_sfb >= 0 && ics1.max_sfb < swb_cap else { return; }

    var win_base: i64 = 0;
    for g in ics1.num_window_groups {
        guard g >= 0 && g < AAC_MAX_GROUPS else { break; }
        let g_off = g * 52;
        let glen: i64 = ics1.group_len[g];
        guard glen >= 0 && win_base + glen <= 8 else { break; }

        for sfb in ics1.max_sfb {
            let g_sfb = g_off + sfb;
            guard g_sfb >= 0 && g_sfb < AAC_MAX_SFB_SLOTS else { break; }
            let cb = ics1.sfb_cb[g_sfb];
            if cb != AAC_HCB_INTENSITY && cb != AAC_HCB_INTENSITY2 {
                continue;
            }
            let s0, s1, band_ok = aac_swb_band_range(is_short, swb_base, sfb);
            if !band_ok {
                break;
            }
            let bw = s1 - s0;

            var sign: f32 = if cb == AAC_HCB_INTENSITY { 1.0 } else { -1.0 };
            if ms_mask_present == 2 || (ms_mask_present == 1 && ms_used[g_sfb] != 0) {
                sign = -sign;
            }
            let scale = sign * aac_gain_pow2(-(ics1.sf[g_sfb] as i32));
            for w in glen {
                let lo = (win_base + w) * 128 + s0;
                let hi = lo + bw;
                guard lo >= 0 && hi >= lo && hi <= spec0.len && hi <= spec1.len else { break; }
                let b0 = spec0[lo..hi];
                let b1 = spec1[lo..hi];
                guard b0.len >= b1.len else { break; }
                for k in b1.len {
                    b1[k] = b0[k] * scale;
                }
            }
        }
        win_base += glen;
    }
}

// Looks up one quantized TNS reflection coefficient `k = +sin(signed_idx / iqfac)` without libm.
inline fn aac_tns_reflection_coef(coef_res: u8, coef_compress: u8, raw_idx: u8) -> f32 {
    let idx: i64 = raw_idx;
    if coef_res != 0 {
        if coef_compress != 0 {
            return AAC_TNS_MAP_1_4[idx & 7];
        }
        return AAC_TNS_MAP_0_4[idx & 15];
    }
    if coef_compress != 0 {
        return AAC_TNS_MAP_1_3[idx & 3];
    }
    return AAC_TNS_MAP_0_3[idx & 7];
}

// Applies Temporal Noise Shaping (TNS) all-pole synthesis filters in-place across `spec` (`checkfree`).
checkfree fn aac_apply_tns(sr_idx: i64, ics: const AacIcsState&, spec: f32[:]) {
    if !ics.tns.present {
        return;
    }
    guard sr_idx >= 0 && sr_idx < 13 && spec.len >= AAC_FRAME_SAMPLES else { return; }

    let mmm = min(ics.tns_max_bands, ics.max_sfb);
    if mmm <= 0 {
        return;
    }
    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_lim:  i64 = if is_short { 15 } else { 51 };
    let mmm_c = min(mmm, swb_lim);
    guard mmm_c >= 0 && mmm_c <= swb_lim else { return; }

    var lpc:   f32[20] = [0.0; 20];
    var b:     f32[20] = [0.0; 20];
    var f_idx: i64     = 0;

    let win_len: i64 = if is_short { 128 } else { 1024 };
    for w in ics.num_windows {
        guard w >= 0 && w < AAC_MAX_GROUPS else { break; }
        let nf:   i64 = ics.tns.n_filt[w];
        let cres: u8  = ics.tns.coef_res[w];
        var bottom: i64 = ics.num_swb;
        let win_off = w * 128;
        guard win_off >= 0 && win_off + win_len <= spec.len else { break; }

        for _ in nf {
            guard f_idx >= 0 && f_idx < AAC_MAX_TNS_FILTS else { return; }
            let top = bottom;
            let flen: i64 = ics.tns.filt_len[f_idx];
            bottom = max(0, top - flen);
            let order: i64 = ics.tns.filt_order[f_idx];
            let dir:   u8  = ics.tns.filt_dir[f_idx];
            let cmp:   u8  = ics.tns.filt_compress[f_idx];
            let cbase = f_idx * AAC_MAX_TNS_ORDER;
            f_idx += 1;

            if order <= 0 || order > AAC_MAX_TNS_ORDER {
                continue;
            }
            let s_idx = swb_base + min(bottom, mmm_c);
            let e_idx = swb_base + min(top, mmm_c);
            var start: i64 = 0;
            var end:   i64 = 0;
            if is_short {
                guard s_idx >= 0 && s_idx < AAC_SWB_OFFSET_SHORT.len &&
                      e_idx >= 0 && e_idx < AAC_SWB_OFFSET_SHORT.len else {
                    continue;
                }
                start = AAC_SWB_OFFSET_SHORT[s_idx];
                end = AAC_SWB_OFFSET_SHORT[e_idx];
            } else {
                guard s_idx >= 0 && s_idx < AAC_SWB_OFFSET_LONG.len &&
                      e_idx >= 0 && e_idx < AAC_SWB_OFFSET_LONG.len else {
                    continue;
                }
                start = AAC_SWB_OFFSET_LONG[s_idx];
                end = AAC_SWB_OFFSET_LONG[e_idx];
            }
            let size = end - start;
            if size <= 0 || start < 0 || end > win_len {
                continue;
            }

            // Step-up recursion from reflection coefficients to direct-form AR coefficients.
            guard cbase >= 0 && cbase + order <= 160 else { continue; }
            for m in order {
                let km = aac_tns_reflection_coef(cres, cmp, ics.tns.filt_coef[cbase + m]);
                for i in m {
                    let rev = m - 1 - i;
                    guard rev >= 0 && rev < 20 else { break; }
                    b[i] = lpc[i] + km * lpc[rev];
                }
                for i in m {
                    lpc[i] = b[i];
                }
                lpc[m] = km;
            }

            // AR synthesis filtering in upward (`inc = +1`) or downward (`inc = -1`) spectral direction.
            let win_end = win_off + win_len;
            guard win_off >= 0 && win_off <= win_end && win_end <= spec.len else { continue; }
            let win_spec = spec[win_off..win_end];
            guard win_spec.len >= win_len else { continue; }
            if dir == 0 {
                for m in size {
                    let pos = start + m;
                    guard pos >= 0 && pos < win_spec.len else { break; }
                    var y = win_spec[pos];
                    let lim = min(m, order);
                    guard lim >= 0 && lim <= lpc.len else { break; }
                    for i in lim {
                        let p_idx = pos - 1 - i;
                        guard p_idx >= 0 && p_idx < win_spec.len else { break; }
                        y -= lpc[i] * win_spec[p_idx];
                    }
                    win_spec[pos] = y;
                }
            } else {
                for m in size {
                    let pos = end - 1 - m;
                    guard pos >= 0 && pos < win_spec.len else { break; }
                    var y = win_spec[pos];
                    let lim = min(m, order);
                    guard lim >= 0 && lim <= lpc.len else { break; }
                    for i in lim {
                        let p_idx = pos + 1 + i;
                        guard p_idx >= 0 && p_idx < win_spec.len else { break; }
                        y -= lpc[i] * win_spec[p_idx];
                    }
                    win_spec[pos] = y;
                }
            }
        }
    }
}

// Runs IMDCT, applies the previous/current Sine or KBD window, and overlap-adds into interleaved `out_pcm` (`checkfree`).
checkfree fn aac_window_overlap_channel(
    spec:           const f32[:],
    window_seq:     u8,
    cur_win_shape:  u8,
    prev_win_shape: u8,
    work_re:        f32[:],
    work_im:        f32[:],
    time_buf:       f32[:],
    overlap:        f32[:],
    out_pcm:        f32[:],
    ch:             i64,
    nch:            i64,
) {
    guard spec.len >= AAC_FRAME_SAMPLES && time_buf.len >= 2048 && overlap.len >= 1024 else { return; }
    guard work_re.len >= 512 && work_im.len >= 512 else { return; }
    guard (nch == 1 && ch == 0 && out_pcm.len >= 1024) ||
          (nch == 2 && (ch == 0 || ch == 1) && out_pcm.len >= 2048) else {
        return;
    }

    let swin_prev = if prev_win_shape != 0 { AAC_KBD_128[..] } else { AAC_SINE_128[..] };
    let swin_cur = if cur_win_shape != 0 { AAC_KBD_128[..] } else { AAC_SINE_128[..] };
    guard swin_prev.len >= 128 && swin_cur.len >= 128 else { return; }

    if window_seq == AAC_WIN_EIGHT_SHORT {
        aac_zero_f32(time_buf, 2048);
        var short_buf: f32[256] = [0.0; 256];
        for w in 8 {
            let s_off = w * 128;
            let d_off = 448 + s_off;
            guard s_off + 128 <= spec.len && d_off + 256 <= 2048 else { break; }
            aac_imdct(
                spec[s_off..s_off + 128], 256,
                AAC_TW_RE_256[..], AAC_TW_IM_256[..],
                AAC_TW_RE_256[..0], AAC_TW_IM_256[..0],
                AAC_R4_TW_256[..], 24, AAC_BITREV_256[..],
                work_re, work_im, short_buf[..],
            );
            let w_left = if w == 0 { swin_prev } else { swin_cur };
            guard w_left.len >= 128 else { break; }
            for i in 128 {
                let d0 = d_off + i;
                let d1 = d0 + 128;
                guard d0 >= 0 && d1 < 2048 else { break; }
                time_buf[d0] += short_buf[i] * w_left[i];
                time_buf[d1] += short_buf[128 + i] * swin_cur[127 - i];
            }
        }
    } else {
        aac_imdct(
            spec, 2048,
            AAC_TW_RE_2048[..], AAC_TW_IM_2048[..],
            AAC_FFT_RE_2048[..], AAC_FFT_IM_2048[..],
            AAC_R4_TW_2048[..], 128, AAC_BITREV_2048[..],
            work_re, work_im, time_buf,
        );
        let lwin_prev = if prev_win_shape != 0 { AAC_KBD_1024[..] } else { AAC_SINE_1024[..] };
        let lwin_cur = if cur_win_shape != 0 { AAC_KBD_1024[..] } else { AAC_SINE_1024[..] };
        guard lwin_prev.len >= 1024 && lwin_cur.len >= 1024 else { return; }

        if window_seq != AAC_WIN_LONG_STOP {
            for i in 1024 {
                time_buf[i] *= lwin_prev[i];
            }
        } else {
            for i in 448 {
                time_buf[i] = 0.0;
            }
            for i in 128 {
                time_buf[448 + i] *= swin_prev[i];
            }
        }

        if window_seq != AAC_WIN_LONG_START {
            for i in 1024 {
                time_buf[1024 + i] *= lwin_cur[1023 - i];
            }
        } else {
            for i in 128 {
                time_buf[1472 + i] *= swin_cur[127 - i];
            }
            for i in 448 {
                time_buf[1600 + i] = 0.0;
            }
        }
    }

    if nch == 1 {
        guard out_pcm.len >= 1024 else { return; }
        for i in 1024 {
            out_pcm[i] = overlap[i] + time_buf[i];
        }
    } else if ch == 0 {
        guard out_pcm.len >= 2048 else { return; }
        for i in 1024 {
            out_pcm[i * 2] = overlap[i] + time_buf[i];
        }
    } else {
        guard out_pcm.len >= 2048 else { return; }
        for i in 1024 {
            out_pcm[i * 2 + 1] = overlap[i] + time_buf[i];
        }
    }
    for i in 1024 {
        overlap[i] = time_buf[1024 + i];
    }
}

// Applies pulse offsets for all decoded channels before synthesis (`aac_decode_rdb` transactional guard).
fn aac_apply_frame_pulses(
    sr_idx:   i64,
    used_cpe: bool,
    nch:      i64,
    ics0:     const AacIcsState&,
    ics1:     const AacIcsState&,
    quant0:   i32[:],
    quant1:   i32[:],
) -> CodecError {
    if used_cpe || nch >= 1 {
        let p0 = aac_apply_pulse(sr_idx, ics0, quant0);
        if !p0.ok() { return p0; }
    }
    if used_cpe || nch >= 2 {
        let p1 = aac_apply_pulse(sr_idx, ics1, quant1);
        if !p1.ok() { return p1; }
    }
    return CodecError.None;
}

// Reconstructs and synthesizes one decoded SCE channel `ch` into `out_pcm` after pulses pass.
fn aac_finish_channel(
    dec:     AacDecoder&,
    sr_idx:  i64,
    ch:      i64,
    nch:     i64,
    out_pcm: f32[:],
) {
    let ov_off = ch * 1024;
    if ch == 0 {
        aac_requantize_channel(sr_idx, dec.ics0, dec.quant0[..], dec.spec0[..], dec.pns_rng);
        aac_apply_tns(sr_idx, dec.ics0, dec.spec0[..]);
        aac_window_overlap_channel(
            dec.spec0[..], dec.ics0.window_seq, dec.ics0.window_shape, dec.prev_win_shape[0],
            dec.work_re[..], dec.work_im[..], dec.time_buf[..],
            dec.overlap[ov_off..ov_off + 1024], out_pcm, 0, nch,
        );
        dec.prev_win_shape[0] = dec.ics0.window_shape;
    } else {
        aac_requantize_channel(sr_idx, dec.ics1, dec.quant1[..], dec.spec1[..], dec.pns_rng);
        aac_apply_tns(sr_idx, dec.ics1, dec.spec1[..]);
        aac_window_overlap_channel(
            dec.spec1[..], dec.ics1.window_seq, dec.ics1.window_shape, dec.prev_win_shape[1],
            dec.work_re[..], dec.work_im[..], dec.time_buf[..],
            dec.overlap[ov_off..ov_off + 1024], out_pcm, 1, nch,
        );
        dec.prev_win_shape[1] = dec.ics1.window_shape;
    }
}

// Decodes one `raw_data_block()` using `br` into `out_pcm` (`req_frames` >= 1024 per channel).
// Preserves all cross-frame state on `dec` unless bitstream parsing, channel/size checks, and pulses all pass.
fn aac_decode_rdb(
    dec:             AacDecoder&,
    br:              BitReader&,
    src:             const u8[:],
    out_pcm:         f32[:],
    sr_idx_cfg:      i64,
    channels_cfg:    u8,
    req_frames:      i64,
    reset_on_commit: bool,
) -> CodecError {
    var cur_sr_idx:      i64  = sr_idx_cfg;
    var cur_channels:    u8   = channels_cfg;
    var ch_decoded:      i64  = 0;
    var used_cpe:        bool = false;
    var common_win:      bool = false;
    var ms_mask_present: u32  = 0;

    loop {
        let id, ok_id = br.read_u32(src, 3);
        guard ok_id else { return CodecError.CorruptedBitstream; }
        if id == AAC_ID_END {
            br.align_byte();
            break;
        }

        if id == AAC_ID_SCE {
            guard ch_decoded < AAC_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
            let _tag, ok_t = br.read_u32(src, 4);
            guard ok_t else { return CodecError.CorruptedBitstream; }
            if ch_decoded == 0 {
                let err = aac_decode_ics(br, src, cur_sr_idx, false, dec.ics0, dec.quant0[..]);
                if !err.ok() { return err; }
            } else {
                let err = aac_decode_ics(br, src, cur_sr_idx, false, dec.ics1, dec.quant1[..]);
                if !err.ok() { return err; }
            }
            ch_decoded += 1;
        } else if id == AAC_ID_CPE {
            guard ch_decoded == 0 else { return CodecError.UnsupportedChannelLayout; }
            let _tag, ok_t = br.read_u32(src, 4);
            let cw, ok_cw = br.read_u32(src, 1);
            guard ok_t && ok_cw else { return CodecError.CorruptedBitstream; }
            common_win = cw != 0;
            ms_mask_present = 0;

            if common_win {
                let info_err = aac_parse_ics_info(br, src, cur_sr_idx, dec.ics0);
                if !info_err.ok() { return info_err; }
                // Copy shared ICS geometry/window shape into `ics1`.
                dec.ics1.window_seq = dec.ics0.window_seq;
                dec.ics1.window_shape = dec.ics0.window_shape;
                dec.ics1.max_sfb = dec.ics0.max_sfb;
                dec.ics1.num_windows = dec.ics0.num_windows;
                dec.ics1.num_window_groups = dec.ics0.num_window_groups;
                dec.ics1.num_swb = dec.ics0.num_swb;
                dec.ics1.tns_max_bands = dec.ics0.tns_max_bands;
                for g in AAC_MAX_GROUPS {
                    dec.ics1.group_len[g] = dec.ics0.group_len[g];
                }

                let ms_p, ok_ms = br.read_u32(src, 2);
                guard ok_ms else { return CodecError.CorruptedBitstream; }
                guard ms_p != 3 else { return CodecError.ReservedField; }
                ms_mask_present = ms_p;
                if ms_p == 1 {
                    guard dec.ics0.num_window_groups <= AAC_MAX_GROUPS &&
                          dec.ics0.max_sfb <= 52 else {
                        return CodecError.CorruptedBitstream;
                    }
                    for g in dec.ics0.num_window_groups {
                        let g_off = g * 52;
                        for sfb in dec.ics0.max_sfb {
                            let bit, ok_b = br.read_u32(src, 1);
                            guard ok_b else { return CodecError.CorruptedBitstream; }
                            dec.ms_used[g_off + sfb] = bit as! u8;
                        }
                    }
                }
            }

            let e0 = aac_decode_ics(br, src, cur_sr_idx, common_win, dec.ics0, dec.quant0[..]);
            if !e0.ok() { return e0; }
            let e1 = aac_decode_ics(br, src, cur_sr_idx, common_win, dec.ics1, dec.quant1[..]);
            if !e1.ok() { return e1; }
            used_cpe = true;
            ch_decoded = 2;
        } else if id == AAC_ID_DSE {
            let _tag, ok_t = br.read_u32(src, 4);
            let align_f, ok_a = br.read_u32(src, 1);
            let cnt0, ok_c = br.read_u32(src, 8);
            guard ok_t && ok_a && ok_c else { return CodecError.CorruptedBitstream; }
            var cnt: i64 = cnt0;
            if cnt0 == 255 {
                let esc, ok_e = br.read_u32(src, 8);
                guard ok_e else { return CodecError.CorruptedBitstream; }
                cnt += esc;
            }
            if align_f != 0 {
                br.align_byte();
            }
            for _ in cnt {
                let _, ok_b = br.read_u32(src, 8);
                guard ok_b else { return CodecError.CorruptedBitstream; }
            }
        } else if id == AAC_ID_PCE {
            let pce_sr, pce_ch, pce_err = aac_parse_pce(br, src);
            if !pce_err.ok() { return pce_err; }
            guard pce_ch >= 1 && pce_ch <= 2 else { return CodecError.UnsupportedChannelLayout; }
            if cur_channels == 0 {
                cur_channels = pce_ch;
                cur_sr_idx = pce_sr;
            }
        } else if id == AAC_ID_FIL {
            let cnt0, ok_c = br.read_u32(src, 4);
            guard ok_c else { return CodecError.CorruptedBitstream; }
            var cnt: i64 = cnt0;
            if cnt0 == 15 {
                let esc, ok_e = br.read_u32(src, 8);
                guard ok_e else { return CodecError.CorruptedBitstream; }
                cnt += (esc as i64) - 1;
            }
            for _ in cnt {
                let _, ok_b = br.read_u32(src, 8);
                guard ok_b else { return CodecError.CorruptedBitstream; }
            }
        } else {
            return CodecError.UnsupportedChannelLayout;
        }
    }

    guard ch_decoded >= 1 && ch_decoded <= AAC_MAX_CHANNELS else {
        return CodecError.UnsupportedChannelLayout;
    }
    let nch: i64 = if cur_channels > 0 { cur_channels } else { ch_decoded };
    guard ch_decoded == nch else { return CodecError.UnsupportedChannelLayout; }
    guard out_pcm.len >= req_frames * nch else { return CodecError.OutputBufferTooSmall; }

    let perr = aac_apply_frame_pulses(
        cur_sr_idx, used_cpe, nch, dec.ics0, dec.ics1, dec.quant0[..], dec.quant1[..],
    );
    if !perr.ok() { return perr; }

    // Commit point: all parsing, output capacity, and pulse validations passed.
    if reset_on_commit {
        dec.reset();
    }
    dec.sr_idx = cur_sr_idx;
    dec.sample_rate = AAC_SAMPLE_RATES[cur_sr_idx];
    dec.channels = nch as! u8;

    if used_cpe {
        aac_requantize_channel(dec.sr_idx, dec.ics0, dec.quant0[..], dec.spec0[..], dec.pns_rng);
        aac_requantize_channel(dec.sr_idx, dec.ics1, dec.quant1[..], dec.spec1[..], dec.pns_rng);

        if common_win {
            aac_apply_ms_and_pns_corr(
                dec.sr_idx, dec.ics0, dec.ics1, ms_mask_present, dec.ms_used[..],
                dec.spec0[..], dec.spec1[..],
            );
            aac_apply_intensity_stereo(
                dec.sr_idx, dec.ics1, ms_mask_present, dec.ms_used[..],
                dec.spec0[..], dec.spec1[..],
            );
        }

        aac_apply_tns(dec.sr_idx, dec.ics0, dec.spec0[..]);
        aac_apply_tns(dec.sr_idx, dec.ics1, dec.spec1[..]);

        aac_window_overlap_channel(
            dec.spec0[..], dec.ics0.window_seq, dec.ics0.window_shape, dec.prev_win_shape[0],
            dec.work_re[..], dec.work_im[..], dec.time_buf[..],
            dec.overlap[0..1024], out_pcm, 0, nch,
        );
        aac_window_overlap_channel(
            dec.spec1[..], dec.ics1.window_seq, dec.ics1.window_shape, dec.prev_win_shape[1],
            dec.work_re[..], dec.work_im[..], dec.time_buf[..],
            dec.overlap[1024..2048], out_pcm, 1, nch,
        );
        dec.prev_win_shape[0] = dec.ics0.window_shape;
        dec.prev_win_shape[1] = dec.ics1.window_shape;
    } else {
        for ch in ch_decoded {
            aac_finish_channel(dec, dec.sr_idx, ch, nch, out_pcm);
        }
    }

    dec.frames_seen += 1;
    return CodecError.None;
}

// Decodes one raw AAC-LC `raw_data_block` access unit (e.g. MP4/M4A `mdat` sample) into interleaved `out_pcm`.
// Caller must have initialized `dec` via `dec.init_raw_asc(asc)` first.
//
// Example:
//   let res = dec.decode_raw_block(mp4_sample, pcm_buf);
fn decode_raw_block(dec: AacDecoder&, frame: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard dec.initialized else { return DecodeResult { err: CodecError.InvalidHeader }; }
    guard frame.len >= 1 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
    let dec_ch: i64 = dec.channels;
    if dec_ch > 0 && out_pcm.len < AAC_FRAME_SAMPLES * dec_ch {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    var br = BitReader {};
    let err = aac_decode_rdb(
        dec, br, frame, out_pcm, dec.sr_idx, dec.channels, AAC_FRAME_SAMPLES, false,
    );
    if !err.ok() {
        return DecodeResult { err: err };
    }
    return DecodeResult {
        bytes_consumed: frame.len,
        frames_written: AAC_FRAME_SAMPLES,
        err:            CodecError.None,
    };
}

// Parses and decodes one complete ADTS AAC-LC frame (1..4 raw data blocks) into interleaved `out_pcm`.
// Updates stream configuration automatically only after frame validation succeeds.
//
// Example:
//   let res = dec.decode_adts_frame(adts_bytes[off..], pcm_buf);
fn decode_adts_frame(dec: AacDecoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    let hdr, hdr_err = aac_parse_adts_header(src);
    if !hdr_err.ok() {
        return DecodeResult { err: hdr_err };
    }
    if src.len < hdr.frame_bytes {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }

    let need_reset = !dec.initialized || !dec.is_adts || dec.sample_rate != hdr.sample_rate ||
                     (hdr.channels > 0 && dec.channels != hdr.channels);
    let eff_ch: i64 = if hdr.channels > 0 {
        hdr.channels
    } else if !need_reset {
        dec.channels
    } else {
        0
    };
    let min_req = if eff_ch > 0 { hdr.samples_per_frame * eff_ch } else { hdr.samples_per_frame };
    if out_pcm.len < min_req {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let frame_slice = src[..hdr.frame_bytes];
    if hdr.num_raw_blocks == 1 || hdr.protection_absent {
        var br = BitReader { byte_pos: hdr.header_bytes };
        var total_frames: i64 = 0;
        for b in hdr.num_raw_blocks {
            let cur_sr_idx: i64 = if b == 0 { hdr.sr_idx } else { dec.sr_idx };
            let cur_ch:     u8  = if b == 0 { hdr.channels } else { dec.channels };
            let out_off:    i64 = if cur_ch > 0 { total_frames * cur_ch } else { 0 };
            guard out_off <= out_pcm.len else {
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            let rem_frames = (hdr.num_raw_blocks - b) * AAC_FRAME_SAMPLES;
            let rerr = aac_decode_rdb(
                dec, br, frame_slice, out_pcm[out_off..],
                cur_sr_idx, cur_ch, rem_frames, b == 0 && need_reset,
            );
            if !rerr.ok() {
                return DecodeResult { err: rerr };
            }
            if b == 0 {
                dec.is_adts = true;
                dec.initialized = true;
                dec.last_header = hdr;
            }
            total_frames += AAC_FRAME_SAMPLES;
        }
        return DecodeResult {
            bytes_consumed: hdr.frame_bytes,
            frames_written: total_frames,
            err:            CodecError.None,
        };
    }

    // Multiple RDBs with CRC: validate `raw_data_block_position[1..num_rdb]` up front before mutation.
    let num_rdb = hdr.num_raw_blocks - 1;
    var blk_starts: i64[4] = [0; 4];
    var blk_ends:   i64[4] = [0; 4];
    var scan_start: i64    = hdr.header_bytes;
    for b in hdr.num_raw_blocks {
        var scan_end: i64 = hdr.frame_bytes;
        if b < num_rdb {
            scan_end = codec_read_be_u16(frame_slice, 7 + b * 2);
            guard scan_end >= scan_start && scan_end <= hdr.frame_bytes else {
                return DecodeResult { err: CodecError.InvalidHeader };
            }
        }
        blk_starts[b] = scan_start;
        blk_ends[b] = scan_end;
        scan_start = scan_end;
    }

    var total_frames: i64 = 0;
    for b in hdr.num_raw_blocks {
        let cur_sr_idx: i64 = if b == 0 { hdr.sr_idx } else { dec.sr_idx };
        let cur_ch:     u8  = if b == 0 { hdr.channels } else { dec.channels };
        let out_off:    i64 = if cur_ch > 0 { total_frames * cur_ch } else { 0 };
        guard out_off <= out_pcm.len else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let rem_frames = (hdr.num_raw_blocks - b) * AAC_FRAME_SAMPLES;
        var br = BitReader {};
        let rerr = aac_decode_rdb(
            dec, br, frame_slice[blk_starts[b]..blk_ends[b]], out_pcm[out_off..],
            cur_sr_idx, cur_ch, rem_frames, b == 0 && need_reset,
        );
        if !rerr.ok() {
            return DecodeResult { err: rerr };
        }
        if b == 0 {
            dec.is_adts = true;
            dec.initialized = true;
            dec.last_header = hdr;
        }
        total_frames += AAC_FRAME_SAMPLES;
    }

    return DecodeResult {
        bytes_consumed: hdr.frame_bytes,
        frames_written: total_frames,
        err:            CodecError.None,
    };
}

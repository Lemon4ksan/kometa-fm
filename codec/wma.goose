// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Freestanding pure-Goose WMA v1 (0x160), WMA v2 (0x161), WMA 9 Pro (0x162),
// and WMA Lossless (0x163) decoders using zero heap allocations and zero libm.

namespace kometa_codec;

import std;
import .types;
import .bitreader;
import .wma_tables;

const WMA_FORMAT_V1:       u16 = 0x0160;
const WMA_FORMAT_V2:       u16 = 0x0161;
const WMA_FORMAT_PRO:      u16 = 0x0162;
const WMA_FORMAT_LOSSLESS: u16 = 0x0163;

const WMA_MAX_CHANNELS:         i64 = 8;
const WMA_V1_MAX_CHANNELS:      i64 = 2;
const WMA_V1_MIN_BLOCK_BITS:    i64 = 7;
const WMA_V1_MAX_BLOCK_BITS:    i64 = 11;
const WMA_V1_MAX_FRAME_LEN:     i64 = 2048;
const WMA_V1_MAX_SIZES:         i64 = 5;
const WMA_NOISE_TAB_SIZE:       i64 = 8192;
const WMA_HIGH_BAND_MAX_SIZE:   i64 = 16;
const WMA_NB_LSP_COEFS:         i64 = 10;
const WMA_MAX_SUPERFRAME_BYTES: i64 = 32768;
const WMA_MAX_FRAME_OUT_LEN:    i64 = 4096;
const WMA_PRO_MAX_SUBFRAMES:    i64 = 32;
const WMA_PRO_MAX_BANDS:        i64 = 29;
const WMA_LL_MAX_SAMPLES:       i64 = 4096;
const WMA_OUT_LIMIT_F32:        i64 = 34560;

// Active WMA profile selected by wFormatTag.
enum WmaCodecKind {
    Unknown,
    V1,
    V2,
    Pro,
    Lossless,
}

const WMA_LL_MAX_ORDER:      i64 = 256;
const WMA_LL_MAX_CDLMS:      i64 = 9;
const WMA_LL_MAX_BLOCK_SIZE: i64 = 4096;

// Cascaded adaptive LMS filter state for WMA Lossless (0x163).
struct WmaLlLmsFilter {
    order:          i64                            = 0,
    scaling:        i64                            = 0,
    coefsend:       i64                            = 0,
    bitsend:        i64                            = 0,
    recent:         i64                            = 0,
    coefs:          i16[WMA_LL_MAX_ORDER + 16]     = [0; WMA_LL_MAX_ORDER + 16],
    lms_prevvalues: i32[WMA_LL_MAX_ORDER * 2 + 16] = [0; WMA_LL_MAX_ORDER * 2 + 16],
    lms_updates:    i16[WMA_LL_MAX_ORDER * 2 + 16] = [0; WMA_LL_MAX_ORDER * 2 + 16],
}

// Per-channel state for WMA 9 Pro (0x162).
struct WmaProChanState {
    prev_block_len:      i64                        = 0,
    transmit_coefs:      bool                       = false,
    num_subframes:       i64                        = 0,
    subframe_len:        u16[WMA_PRO_MAX_SUBFRAMES] = [0; WMA_PRO_MAX_SUBFRAMES],
    subframe_offset:     u16[WMA_PRO_MAX_SUBFRAMES] = [0; WMA_PRO_MAX_SUBFRAMES],
    cur_subframe:        i64                        = 0,
    decoded_samples:     i64                        = 0,
    grouped:             bool                       = false,
    quant_step:          i32                        = 0,
    reuse_sf:            bool                       = false,
    scale_factor_step:   i32                        = 1,
    max_scale_factor:    i32                        = 0,
    saved_scale_factors: i32[WMA_PRO_MAX_BANDS * 2] = [0; WMA_PRO_MAX_BANDS * 2],
    scale_factor_idx:    i64                        = 0,
    active_sf_slot:      i64                        = 0,
    table_idx:           i64                        = 0,
    coeffs_off:          i64                        = 0,
    num_vec_coeffs:      i64                        = 0,
}

// Channel group for WMA 9 Pro stereo/multichannel matrix decorrelation.
struct WmaProGrp {
    num_channels:   i64                   = 0,
    transform:      bool                  = false,
    transform_band: u8[WMA_PRO_MAX_BANDS] = [0; WMA_PRO_MAX_BANDS],
    decorr:         f32[64]               = [0.0; 64],
    ch_idx:         u8[WMA_MAX_CHANNELS]  = [0; WMA_MAX_CHANNELS],
}

// Per-channel state for WMA v1/v2 decoding.
struct WmaV1ChanState {
    channel_coded:         bool                        = false,
    exponents_initialized: bool                        = false,
    exponents_bsize:       i64                         = 0,
    max_exponent:          f32                         = 1.0,
    coefs1:                i32[WMA_V1_MAX_FRAME_LEN]   = [0; WMA_V1_MAX_FRAME_LEN],
    exponents:             f32[WMA_V1_MAX_FRAME_LEN]   = [0.0; WMA_V1_MAX_FRAME_LEN],
    coefs:                 f32[WMA_V1_MAX_FRAME_LEN]   = [0.0; WMA_V1_MAX_FRAME_LEN],
    high_band_coded:       u8[WMA_HIGH_BAND_MAX_SIZE]  = [0; WMA_HIGH_BAND_MAX_SIZE],
    high_band_values:      i32[WMA_HIGH_BAND_MAX_SIZE] = [0; WMA_HIGH_BAND_MAX_SIZE],
}

// Stateful freestanding WMA decoder covering 0x160 (v1), 0x161 (v2), 0x162 (Pro), and 0x163 (Lossless).
struct WmaDecoder {
    kind:              WmaCodecKind = WmaCodecKind.Unknown,
    format_tag:        u16          = 0,
    sample_rate:       u32          = 0,
    channels:          u16          = 0,
    avg_bytes_per_sec: u32          = 0,
    block_align:       u16          = 0,
    bits_per_sample:   u16          = 0,
    downmix_stereo:    bool         = false,

    // Common bitstream & IMDCT scratch
    decode_flags:   u16                   = 0,
    frame_len_bits: i64                   = 11,
    frame_len:      i64                   = 2048,
    imdct_cur:      WmaImdctTables        = WmaImdctTables {},
    imdct_re:       f32[WMA_IMDCT_MAX_N4] = [0.0; WMA_IMDCT_MAX_N4],
    imdct_im:       f32[WMA_IMDCT_MAX_N4] = [0.0; WMA_IMDCT_MAX_N4],
    imdct_out:      f32[WMA_IMDCT_MAX_N]  = [0.0; WMA_IMDCT_MAX_N],
    sine_wins:      f32[8192]             = [0.0; 8192],
    sine_wins_mode: u8                    = 0,

    // Bit-reservoir / superframe packet buffer
    last_superframe:     u8[WMA_MAX_SUPERFRAME_BYTES + 16] = [0; WMA_MAX_SUPERFRAME_BYTES + 16],
    last_superframe_len: i64                               = 0,
    last_bitoffset:      i64                               = 0,
    eof_done:            bool                              = false,

    // OLA sample history [ch * 2 * WMA_MAX_FRAME_OUT_LEN + pos]
    frame_out: f32[WMA_MAX_CHANNELS * WMA_MAX_FRAME_OUT_LEN * 2] = [0.0; WMA_MAX_CHANNELS * WMA_MAX_FRAME_OUT_LEN * 2],

    // WMA v1/v2 parameters
    use_exp_vlc:            bool                                = false,
    use_bit_reservoir:      bool                                = false,
    use_variable_block_len: bool                                = false,
    use_noise_coding:       bool                                = false,
    byte_offset_bits:       i64                                 = 0,
    nb_block_sizes:         i64                                 = 1,
    coefs_start:            i64                                 = 0,
    coef_vlc_base:          i64                                 = 0,
    noise_mult:             f32                                 = 0.02,
    noise_index:            i64                                 = 0,
    noise_table:            f32[WMA_NOISE_TAB_SIZE]             = [0.0; WMA_NOISE_TAB_SIZE],
    exponent_bands:         u16[WMA_V1_MAX_SIZES * 25]          = [0; WMA_V1_MAX_SIZES * 25],
    exponent_sizes:         i64[WMA_V1_MAX_SIZES]               = [0; WMA_V1_MAX_SIZES],
    high_band_start:        i64[WMA_V1_MAX_SIZES]               = [0; WMA_V1_MAX_SIZES],
    coefs_end:              i64[WMA_V1_MAX_SIZES]               = [0; WMA_V1_MAX_SIZES],
    exponent_high_bands:    u16[WMA_V1_MAX_SIZES * 25]          = [0; WMA_V1_MAX_SIZES * 25],
    exponent_high_sizes:    i64[WMA_V1_MAX_SIZES]               = [0; WMA_V1_MAX_SIZES],
    prev_block_len_bits:    i64                                 = 11,
    block_len_bits:         i64                                 = 11,
    next_block_len_bits:    i64                                 = 11,
    block_len:              i64                                 = 2048,
    block_num:              i64                                 = 0,
    block_pos:              i64                                 = 0,
    ms_stereo:              bool                                = false,
    reset_block_lengths:    bool                                = true,
    v1_ch:                  WmaV1ChanState[WMA_V1_MAX_CHANNELS] = [WmaV1ChanState {}; WMA_V1_MAX_CHANNELS],
    lsp_cos_table:          f32[WMA_V1_MAX_FRAME_LEN]           = [0.0; WMA_V1_MAX_FRAME_LEN],

    // WMA 9 Pro parameters & bit reservoir
    pro_sfb_offsets:       i16[6 * WMA_PRO_MAX_BANDS]        = [0; 6 * WMA_PRO_MAX_BANDS],
    pro_sf_offsets:        i8[6 * 6 * WMA_PRO_MAX_BANDS]     = [0; 6 * 6 * WMA_PRO_MAX_BANDS],
    pro_num_sfb:           i8[6]                             = [0; 6],
    pro_subwoofer_cutoffs: i16[6]                            = [0; 6],
    pro_sin64:             f32[33]                           = [0.0; 33],
    pro_ch:                WmaProChanState[WMA_MAX_CHANNELS] = [WmaProChanState {}; WMA_MAX_CHANNELS],
    pro_grp:               WmaProGrp[WMA_MAX_CHANNELS]       = [WmaProGrp {}; WMA_MAX_CHANNELS],
    pro_num_chgroups:      i64                               = 0,
    pro_frame_data:        u8[WMA_MAX_SUPERFRAME_BYTES + 16] = [0; WMA_MAX_SUPERFRAME_BYTES + 16],
    pro_num_saved_bits:    i64                               = 0,
    pro_frame_offset:      i64                               = 0,
    pro_packet_offset:     i64                               = 0,
    pro_pkt_seq:           u8                                = 0,
    pro_packet_loss:       bool                              = true,
    pro_packet_done:       bool                              = true,
    pro_pkt_active:        bool                              = false,
    pro_pkt_in_tail:       bool                              = false,
    pro_pkt_bit_pos:       i64                               = 0,
    pro_skip_frame:        bool                              = true,
    pro_len_prefix:        bool                              = false,
    pro_drc:               bool                              = false,
    pro_bits_per_sample:   i64                               = 16,
    pro_log2_frame_size:   i32                               = 0,
    pro_lfe_channel:       i64                               = -1,
    pro_max_subframes:     i64                               = 1,
    pro_subframe_len_bits: i32                               = 1,
    pro_max_sf_len_bit:    bool                              = false,
    pro_min_sf_samples:    i64                               = 128,
    pro_samples_per_frame: i64                               = 2048,
    pro_trim_start:        i64                               = 0,
    pro_trim_end:          i64                               = 0,
    pro_subframe_len:      i64                               = 0,
    pro_channels_cur_sf:   i64                               = 0,
    pro_chan_idxs_cur_sf:  u8[WMA_MAX_CHANNELS]              = [0; WMA_MAX_CHANNELS],
    pro_num_bands:         i64                               = 0,
    pro_table_idx:         i64                               = 0,
    pro_esc_len:           i32                               = 0,
    pro_transmit_num_vec:  bool                              = false,
    pro_parsed_all_sf:     bool                              = false,
    pro_tmp:               f32[WMA_MAX_FRAME_OUT_LEN]        = [0.0; WMA_MAX_FRAME_OUT_LEN],

    // WMA Lossless (0x163) state
    ll_bv3_rtm:          bool                                                = false,
    ll_do_arith:         bool                                                = false,
    ll_do_ac_filter:     bool                                                = false,
    ll_do_inter_decorr:  bool                                                = false,
    ll_do_mclms:         bool                                                = false,
    ll_do_lpc:           bool                                                = false,
    ll_seekable_tile:    bool                                                = false,
    ll_ac_order:         i64                                                 = 0,
    ll_ac_scaling:       i64                                                 = 0,
    ll_ac_coeffs:        i16[16]                                             = [0; 16],
    ll_ac_prevvalues:    i32[WMA_MAX_CHANNELS * 16]                          = [0; WMA_MAX_CHANNELS * 16],
    ll_mclms_order:      i64                                                 = 0,
    ll_mclms_scaling:    i64                                                 = 0,
    ll_mclms_recent:     i64                                                 = 0,
    ll_mclms_coeffs:     i16[WMA_MAX_CHANNELS * WMA_MAX_CHANNELS * 32]       = [0; WMA_MAX_CHANNELS * WMA_MAX_CHANNELS * 32],
    ll_mclms_coeffs_cur: i16[WMA_MAX_CHANNELS * WMA_MAX_CHANNELS]            = [0; WMA_MAX_CHANNELS * WMA_MAX_CHANNELS],
    ll_mclms_prev:       i32[WMA_MAX_CHANNELS * 2 * 32]                      = [0; WMA_MAX_CHANNELS * 2 * 32],
    ll_mclms_updates:    i32[WMA_MAX_CHANNELS * 2 * 32]                      = [0; WMA_MAX_CHANNELS * 2 * 32],
    ll_movave_scaling:   i64                                                 = 0,
    ll_quant_stepsize:   i64                                                 = 1,
    ll_cdlms:            WmaLlLmsFilter[WMA_MAX_CHANNELS * WMA_LL_MAX_CDLMS] = [WmaLlLmsFilter {}; WMA_MAX_CHANNELS * WMA_LL_MAX_CDLMS],
    ll_cdlms_ttl:        i64[WMA_MAX_CHANNELS]                               = [0; WMA_MAX_CHANNELS],
    ll_ch_coded:         u8[WMA_MAX_CHANNELS]                                = [0; WMA_MAX_CHANNELS],
    ll_update_speed:     i32[WMA_MAX_CHANNELS]                               = [0; WMA_MAX_CHANNELS],
    ll_transient:        u8[WMA_MAX_CHANNELS]                                = [0; WMA_MAX_CHANNELS],
    ll_transient_pos:    i64[WMA_MAX_CHANNELS]                               = [0; WMA_MAX_CHANNELS],
    ll_transient_cnt:    i64[WMA_MAX_CHANNELS]                               = [0; WMA_MAX_CHANNELS],
    ll_ave_sum:          u32[WMA_MAX_CHANNELS]                               = [0; WMA_MAX_CHANNELS],
    ll_residues:         i32[WMA_MAX_CHANNELS * WMA_LL_MAX_BLOCK_SIZE]       = [0; WMA_MAX_CHANNELS * WMA_LL_MAX_BLOCK_SIZE],
    ll_pcm_out:          i32[WMA_MAX_CHANNELS * WMA_LL_MAX_BLOCK_SIZE]       = [0; WMA_MAX_CHANNELS * WMA_LL_MAX_BLOCK_SIZE],
}

// Decodes one symbol MSB-first using a 7-bit-per-stage packed LUT slice.
fn wma_read_huff(r: BitReader&, src: const u8[:], lut: const u32[:], base_off: i64) -> i32, bool {
    var tbl_off: i64 = base_off;
    for step in 5 {
        let avail64: i64 = r.bits_remaining(src);
        if avail64 <= 0 {
            return 0, false;
        }
        var avail:     i32 = if avail64 > 7 { 7 } else { avail64 as! i32 };
        var bits_need: i32 = 7;
        var peek_v:    u32 = 0;
        if avail >= 7 {
            if r.bit_count < 7 {
                r.refill(src);
            }
            peek_v = r.peek_u32(7);
        } else {
            if r.bit_count < avail {
                r.refill(src);
            }
            peek_v = r.peek_u32(avail) << ((7 - avail) as! u32);
            bits_need = avail;
        }
        let idx: i64 = tbl_off + peek_v;
        guard idx >= 0 && idx < lut.len else { return 0, false; }
        let entry: u32 = lut[idx];
        if entry == 0 {
            return 0, false;
        }
        if (entry & 0x80000000) == 0 {
            let total_bits: i32 = ((entry >> 24) & 0x7F) as! i32;
            let stage_bits: i32 = total_bits - (step as! i32) * 7;
            guard stage_bits > 0 && stage_bits <= bits_need else { return 0, false; }
            r.consume(stage_bits);
            return (entry & 0x00FFFFFF) as! i32, true;
        }
        guard avail >= 7 else { return 0, false; }
        r.consume(7);
        tbl_off = base_off + (entry & 0x7FFFFFFF);
    }
    return 0, false;
}

// Returns log2 of input/output samples per WMA frame for sample_rate and version.
fn wma_frame_len_bits(sample_rate: u32, version: i64, decode_flags: u16) -> i64 {
    var bits: i64 = 13;
    if sample_rate <= 16000 {
        bits = 9;
    } else if sample_rate <= 22050 || (sample_rate <= 32000 && version == 1) {
        bits = 10;
    } else if sample_rate <= 48000 || version < 3 {
        bits = 11;
    } else if sample_rate <= 96000 {
        bits = 12;
    }
    if version == 3 {
        let tmp: u16 = decode_flags & 6;
        if tmp == 2 {
            bits += 1;
        } else if tmp == 4 {
            bits -= 1;
        } else if tmp == 6 {
            bits -= 2;
        }
    }
    return bits;
}

// Configures whether multi-channel WMA streams downmix to 2-channel stereo.
fn set_downmix_stereo(dec: WmaDecoder&, enabled: bool) {
    dec.downmix_stereo = enabled;
}

// Returns stream metadata matching the configured WMA codec and downmix setting.
fn to_audio_info(dec: const WmaDecoder&) -> AudioStreamInfo {
    var out_ch: u16 = dec.channels;
    if dec.downmix_stereo && out_ch > 2 {
        out_ch = 2;
    }
    return AudioStreamInfo {
        format:          AudioFormat.Unknown,
        sample_rate:     dec.sample_rate,
        channels:        out_ch as! u8,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Resets superframe bit reservoir and overlap-add state (safe on seek).
fn flush(dec: WmaDecoder&) {
    dec.last_superframe_len = 0;
    dec.last_bitoffset = 0;
    dec.eof_done = false;
    dec.reset_block_lengths = true;
    dec.noise_index = 0;
    if dec.kind == WmaCodecKind.Pro || dec.kind == WmaCodecKind.V1 || dec.kind == WmaCodecKind.V2 {
        let nch:      i64 = dec.channels;
        let flen_clr: i64 = dec.frame_len * 2;
        if nch > 0 && nch <= WMA_MAX_CHANNELS && flen_clr > 0 && flen_clr <= WMA_MAX_FRAME_OUT_LEN * 2 {
            for c in nch {
                let cbase: i64 = c * WMA_MAX_FRAME_OUT_LEN * 2;
                let fo = dec.frame_out[cbase..cbase + flen_clr];
                for i in flen_clr {
                    fo[i] = 0.0;
                }
            }
        } else {
            for i in dec.frame_out.len {
                dec.frame_out[i] = 0.0;
            }
        }
    } else if dec.kind != WmaCodecKind.Lossless {
        for i in dec.frame_out.len {
            dec.frame_out[i] = 0.0;
        }
    }
    if dec.kind != WmaCodecKind.Pro && dec.kind != WmaCodecKind.Lossless {
        for c in WMA_V1_MAX_CHANNELS {
            dec.v1_ch[c].exponents_initialized = false;
            dec.v1_ch[c].max_exponent = 1.0;
        }
    }
    if dec.kind != WmaCodecKind.V1 && dec.kind != WmaCodecKind.V2 {
        for c in WMA_MAX_CHANNELS {
            dec.pro_ch[c].prev_block_len = dec.pro_samples_per_frame;
            dec.pro_ch[c].reuse_sf = false;
            dec.pro_ch[c].scale_factor_idx = 0;
        }
    }
    dec.pro_num_saved_bits = 0;
    dec.pro_frame_offset = 0;
    dec.pro_packet_offset = 0;
    dec.pro_packet_loss = true;
    dec.pro_packet_done = true;
    dec.pro_pkt_active = false;
    dec.pro_pkt_in_tail = false;
    dec.pro_pkt_bit_pos = 0;
    dec.pro_skip_frame = true;
    if dec.kind == WmaCodecKind.Lossless || dec.kind == WmaCodecKind.Unknown {
        for i in dec.ll_cdlms.len {
            dec.ll_cdlms[i].order = 0;
        }
        for i in dec.ll_ave_sum.len {
            dec.ll_ave_sum[i] = 0;
            dec.ll_transient_cnt[i] = 0;
        }
    }
}

// Resets decoder state identically to initial configuration.
fn reset(dec: WmaDecoder&) {
    dec.flush();
}

// Initializes a caller-owned `WmaDecoder` in place from parsed ASF
// WAVEFORMATEX / WAVEFORMATEXTENSIBLE fields without copying the ~1.15 MiB
// decoder struct by value.
//
// Example:
//   let err = wma_init_waveformat_into(dec, 0x0161, 2, 44100, 16000, 2973, 16, codec_data)
fn wma_init_waveformat_into(
    dec:               WmaDecoder&,
    format_tag:        u16,
    channels:          u16,
    sample_rate:       u32,
    avg_bytes_per_sec: u32,
    block_align:       u16,
    bits_per_sample:   u16,
    codec_data:        const u8[:],
) -> CodecError {
    dec.kind = WmaCodecKind.Unknown;
    dec.downmix_stereo = false;
    dec.eof_done = false;
    guard channels > 0 && channels <= (WMA_MAX_CHANNELS as! u16) else {
        return CodecError.UnsupportedChannelLayout;
    }
    guard sample_rate > 0 && sample_rate <= 192000 else {
        return CodecError.UnsupportedSampleRate;
    }
    guard block_align > 0 && block_align <= (WMA_MAX_SUPERFRAME_BYTES as! u16) else {
        return CodecError.InvalidHeader;
    }

    dec.format_tag = format_tag;
    dec.channels = channels;
    dec.sample_rate = sample_rate;
    dec.avg_bytes_per_sec = avg_bytes_per_sec;
    dec.block_align = block_align;
    dec.bits_per_sample = bits_per_sample;

    if format_tag == WMA_FORMAT_V1 || format_tag == WMA_FORMAT_V2 {
        return wma_v1_init(dec, format_tag, codec_data);
    }
    if format_tag == WMA_FORMAT_PRO {
        return wma_pro_init(dec, codec_data);
    }
    if format_tag == WMA_FORMAT_LOSSLESS {
        return wma_ll_init(dec, codec_data);
    }
    return CodecError.UnsupportedFormat;
}

// Initializes a WMA decoder from parsed ASF WAVEFORMATEX / WAVEFORMATEXTENSIBLE fields.
//
// Example:
//   dec, err := wma_init_waveformat(0x0161, 2, 44100, 16000, 2973, 16, codec_data)
fn wma_init_waveformat(
    format_tag:        u16,
    channels:          u16,
    sample_rate:       u32,
    avg_bytes_per_sec: u32,
    block_align:       u16,
    bits_per_sample:   u16,
    codec_data:        const u8[:],
) -> WmaDecoder, CodecError {
    var dec: WmaDecoder = WmaDecoder {};
    let err = wma_init_waveformat_into(
        dec,
        format_tag,
        channels,
        sample_rate,
        avg_bytes_per_sec,
        block_align,
        bits_per_sample,
        codec_data,
    );
    return dec, err;
}

fn wma_v1_init(dec: WmaDecoder&, format_tag: u16, codec_data: const u8[:]) -> CodecError {
    let ch: i64 = dec.channels;
    guard ch <= WMA_V1_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
    guard dec.sample_rate <= 50000 else { return CodecError.UnsupportedSampleRate; }
    let bit_rate: i64 = (dec.avg_bytes_per_sec as i64) * 8;
    guard bit_rate > 0 else { return CodecError.InvalidHeader; }

    let version: i64 = if format_tag == WMA_FORMAT_V1 { 1 } else { 2 };
    dec.kind = if version == 1 { WmaCodecKind.V1 } else { WmaCodecKind.V2 };

    var flags2: u16 = 0;
    if version == 1 && codec_data.len >= 4 {
        flags2 = codec_read_le_u16(codec_data, 2);
    } else if version == 2 && codec_data.len >= 6 {
        flags2 = codec_read_le_u16(codec_data, 4);
    }

    dec.use_exp_vlc = (flags2 & 1) != 0;
    dec.use_bit_reservoir = (flags2 & 2) != 0;
    dec.use_variable_block_len = (flags2 & 4) != 0;
    if version == 2 && codec_data.len >= 8 && codec_read_le_u16(codec_data, 4) == 0x000D {
        dec.use_variable_block_len = false;
    }

    dec.frame_len_bits = wma_frame_len_bits(dec.sample_rate, version, 0);
    dec.prev_block_len_bits = dec.frame_len_bits;
    dec.block_len_bits = dec.frame_len_bits;
    dec.next_block_len_bits = dec.frame_len_bits;
    dec.frame_len = 1 << dec.frame_len_bits;
    dec.block_len = dec.frame_len;

    if dec.use_variable_block_len {
        var nb: i64 = (((flags2 >> 3) & 3) as i64) + 1;
        if (bit_rate / ch) >= 32000 {
            nb += 2;
        }
        let nb_max: i64 = dec.frame_len_bits - WMA_V1_MIN_BLOCK_BITS;
        if nb > nb_max {
            nb = nb_max;
        }
        dec.nb_block_sizes = nb + 1;
    } else {
        dec.nb_block_sizes = 1;
    }
    guard dec.nb_block_sizes >= 1 && dec.nb_block_sizes <= WMA_V1_MAX_SIZES else {
        return CodecError.UnsupportedBlockSize;
    }

    dec.use_noise_coding = true;
    var high_freq: f64 = dec.sample_rate * 0.5;
    var sr1:       u32 = dec.sample_rate;
    if version == 2 {
        if sr1 >= 44100 {
            sr1 = 44100;
        } else if sr1 >= 22050 {
            sr1 = 22050;
        } else if sr1 >= 16000 {
            sr1 = 16000;
        } else if sr1 >= 11025 {
            sr1 = 11025;
        } else if sr1 >= 8000 {
            sr1 = 8000;
        }
    }

    let bps:    f64 = (bit_rate as f64) / (ch * dec.sample_rate);
    let bo_arg: i64 = (bps * dec.frame_len / 8.0 + 0.5) as! i64;
    var bo_log: i64 = 0;
    var bo_v:   i64 = bo_arg;
    while bo_v > 1 {
        bo_log += 1;
        bo_v = bo_v >> 1;
    }
    dec.byte_offset_bits = bo_log + 2;
    guard dec.byte_offset_bits >= 2 && dec.byte_offset_bits <= 15 else {
        return CodecError.InvalidHeader;
    }

    var bps1: f64 = bps;
    if ch == 2 {
        bps1 = bps * 1.6;
    }
    if sr1 == 44100 {
        if bps1 >= 0.61 {
            dec.use_noise_coding = false;
        } else {
            high_freq *= 0.4;
        }
    } else if sr1 == 22050 {
        if bps1 >= 1.16 {
            dec.use_noise_coding = false;
        } else if bps1 >= 0.72 {
            high_freq *= 0.7;
        } else {
            high_freq *= 0.6;
        }
    } else if sr1 == 16000 {
        if bps > 0.5 {
            high_freq *= 0.5;
        } else {
            high_freq *= 0.3;
        }
    } else if sr1 == 11025 {
        high_freq *= 0.7;
    } else if sr1 == 8000 {
        if bps <= 0.625 {
            high_freq *= 0.5;
        } else if bps > 0.75 {
            dec.use_noise_coding = false;
        } else {
            high_freq *= 0.65;
        }
    } else {
        if bps >= 0.8 {
            high_freq *= 0.75;
        } else if bps >= 0.6 {
            high_freq *= 0.6;
        } else {
            high_freq *= 0.5;
        }
    }

    dec.coefs_start = if version == 1 { 3 } else { 0 };
    let sr_i: i64 = dec.sample_rate;
    for k in dec.nb_block_sizes {
        let blen: i64 = dec.frame_len >> k;
        if version == 1 {
            var lpos: i64 = 0;
            var cnt:  i64 = 0;
            for i in 25 {
                let cf: i64 = WMA_CRITICAL_FREQS[i];
                var pos: i64 = ((blen * 2 * cf) + (sr_i >> 1)) / sr_i;
                if pos > blen {
                    pos = blen;
                }
                dec.exponent_bands[k * 25 + i] = (pos - lpos) as! u16;
                cnt = i + 1;
                if pos >= blen {
                    break;
                }
                lpos = pos;
            }
            dec.exponent_sizes[k] = cnt;
        } else {
            let a: i64 = dec.frame_len_bits - WMA_V1_MIN_BLOCK_BITS - k;
            var used_hard: bool = false;
            if a >= 0 && a < 3 && dec.sample_rate >= 22050 {
                used_hard = true;
                var n_bands: i64 = 0;
                if dec.sample_rate >= 44100 {
                    let base_t: i64 = WMA_EXP_BAND_44100_OFF[a];
                    n_bands = WMA_EXP_BAND_44100[base_t];
                    for i in n_bands {
                        dec.exponent_bands[k * 25 + i] = WMA_EXP_BAND_44100[base_t + 1 + i];
                    }
                } else if dec.sample_rate >= 32000 {
                    let base_t: i64 = WMA_EXP_BAND_32000_OFF[a];
                    n_bands = WMA_EXP_BAND_32000[base_t];
                    for i in n_bands {
                        dec.exponent_bands[k * 25 + i] = WMA_EXP_BAND_32000[base_t + 1 + i];
                    }
                } else {
                    let base_t: i64 = WMA_EXP_BAND_22050_OFF[a];
                    n_bands = WMA_EXP_BAND_22050[base_t];
                    for i in n_bands {
                        dec.exponent_bands[k * 25 + i] = WMA_EXP_BAND_22050[base_t + 1 + i];
                    }
                }
                dec.exponent_sizes[k] = n_bands;
            }
            if !used_hard {
                var j:    i64 = 0;
                var lpos: i64 = 0;
                for i in 25 {
                    let cf: i64 = WMA_CRITICAL_FREQS[i];
                    var pos: i64 = ((blen * 2 * cf) + (sr_i << 1)) / (4 * sr_i);
                    pos = pos << 2;
                    if pos > blen {
                        pos = blen;
                    }
                    if pos > lpos {
                        dec.exponent_bands[k * 25 + j] = (pos - lpos) as! u16;
                        j += 1;
                    }
                    if pos >= blen {
                        break;
                    }
                    lpos = pos;
                }
                dec.exponent_sizes[k] = j;
            }
        }

        dec.coefs_end[k] = (dec.frame_len - ((dec.frame_len * 9) / 100)) >> k;
        dec.high_band_start[k] = ((blen * 2) * high_freq / dec.sample_rate + 0.5) as! i64;
        let nb_e: i64 = dec.exponent_sizes[k];
        var j_hb:   i64 = 0;
        var pos_hb: i64 = 0;
        for i in nb_e {
            var st: i64 = pos_hb;
            pos_hb += dec.exponent_bands[k * 25 + i];
            var ed: i64 = pos_hb;
            if st < dec.high_band_start[k] {
                st = dec.high_band_start[k];
            }
            if ed > dec.coefs_end[k] {
                ed = dec.coefs_end[k];
            }
            if ed > st {
                dec.exponent_high_bands[k * 25 + j_hb] = (ed - st) as! u16;
                j_hb += 1;
            }
        }
        dec.exponent_high_sizes[k] = j_hb;
    }

    // Build sine windows at fixed offsets: bsize k -> offset (1 << (frame_len_bits - k)) - 128?
    // Store sequentially by size slot `k` (start = 0, flen, flen + flen/2, ...)
    var win_off: i64 = 0;
    for k in dec.nb_block_sizes {
        let blen: i64 = dec.frame_len >> k;
        wma_init_sine_window(dec.sine_wins[win_off..win_off + blen], blen);
        win_off += blen;
    }
    dec.sine_wins_mode = 1;

    if dec.use_noise_coding {
        dec.noise_mult = if dec.use_exp_vlc { 0.02 } else { 0.04 };
        var seed: u32 = 1;
        let norm: f64 = (1.0 / (1 << 31)) * wma_sqrt_f64(3.0) * dec.noise_mult;
        for i in WMA_NOISE_TAB_SIZE {
            seed = seed * 314159 + 1;
            dec.noise_table[i] = ((seed as! i32) * norm) as f32;
        }
    }

    if !dec.use_exp_vlc {
        let wdel: f64 = WMA_PI / dec.frame_len;
        for i in dec.frame_len {
            dec.lsp_cos_table[i] = (2.0 * wma_cos_f64(wdel * i)) as f32;
        }
    }

    var cvlc: i64 = 2;
    if dec.sample_rate >= 32000 {
        if bps1 < 0.72 {
            cvlc = 0;
        } else if bps1 < 1.16 {
            cvlc = 1;
        }
    }
    dec.coef_vlc_base = cvlc * 2;
    wma_init_imdct_v1_cache(dec.imdct_cur);
    dec.flush();
    return CodecError.None;
}

fn wma_v1_sine_win_offset(dec: const WmaDecoder&, bsize: i64) -> i64 {
    var off: i64 = 0;
    for k in bsize {
        off += dec.frame_len >> k;
    }
    return off;
}

fn wma_v1_decode_exp_vlc(dec: WmaDecoder&, r: BitReader&, src: const u8[:], ch: i64) -> bool {
    guard ch >= 0 && ch < WMA_V1_MAX_CHANNELS else { return false; }
    let bsize:     i64 = dec.frame_len_bits - dec.block_len_bits;
    let band_base: i64 = bsize * 25;
    guard bsize >= 0 && bsize < WMA_V1_MAX_SIZES else { return false; }
    let n_bands: i64 = dec.exponent_sizes[bsize];
    let blen:    i64 = dec.block_len;
    guard n_bands >= 0 && band_base + n_bands <= dec.exponent_bands.len && blen > 0 && blen <= WMA_V1_MAX_FRAME_LEN else { return false; }
    let exp_b = dec.exponent_bands[band_base..band_base + n_bands];
    let exps = dec.v1_ch[ch].exponents[0..blen];
    guard exp_b.len >= n_bands && exps.len >= blen else { return false; }
    var band_idx:  i64 = 0;
    var q:         i64 = 0;
    var max_scale: f32 = 0.0;
    var last_exp:  i64 = 36;

    if dec.kind == WmaCodecKind.V1 {
        let raw_exp, ok0 = r.read_u32(src, 5);
        guard ok0 && band_idx >= 0 && band_idx < n_bands else { return false; }
        last_exp = (raw_exp as i64) + 10;
        let idx0: i64 = last_exp + 60;
        guard idx0 >= 0 && idx0 < WMA_POW10_DIV16.len else { return false; }
        let v0: f32 = WMA_POW10_DIV16[idx0];
        max_scale = v0;
        let cnt0: i64 = exp_b[band_idx];
        band_idx += 1;
        guard cnt0 >= 0 && q >= 0 && q + cnt0 <= blen else { return false; }
        let e_seg = exps[q..q + cnt0];
        guard e_seg.len >= cnt0 else { return false; }
        for i in cnt0 {
            e_seg[i] = v0;
        }
        q += cnt0;
    }

    while q < blen {
        guard band_idx >= 0 && band_idx < n_bands else { return false; }
        let code, ok_c = wma_read_huff(r, src, WMA_EXP_HUF_LUT, 0);
        guard ok_c else { return false; }
        last_exp += (code as i64) - 60;
        let pidx: i64 = last_exp + 60;
        guard pidx >= 0 && pidx < WMA_POW10_DIV16.len else { return false; }
        let v: f32 = WMA_POW10_DIV16[pidx];
        if v > max_scale {
            max_scale = v;
        }
        let cnt: i64 = exp_b[band_idx];
        band_idx += 1;
        guard cnt >= 0 && q >= 0 && q + cnt <= blen else { return false; }
        let e_seg = exps[q..q + cnt];
        guard e_seg.len >= cnt else { return false; }
        for i in cnt {
            e_seg[i] = v;
        }
        q += cnt;
    }

    dec.v1_ch[ch].max_exponent = max_scale;
    return true;
}

fn wma_v1_decode_exp_lsp(dec: WmaDecoder&, r: BitReader&, src: const u8[:], ch: i64) -> bool {
    guard ch >= 0 && ch < WMA_V1_MAX_CHANNELS else { return false; }
    var lsp: f32[WMA_NB_LSP_COEFS];
    for i in WMA_NB_LSP_COEFS {
        let nbits: i32 = if i == 0 || i >= 8 { 3 } else { 4 };
        let val, ok = r.read_u32(src, nbits);
        guard ok else { return false; }
        let lidx: i64 = (WMA_LSP_OFF[i] as i64) + val;
        guard lidx >= 0 && lidx < WMA_LSP_CODEBOOK.len else { return false; }
        lsp[i] = WMA_LSP_CODEBOOK[lidx];
    }

    var val_max: f32 = 0.0;
    let blen: i64 = dec.block_len;
    guard blen > 0 && blen <= WMA_V1_MAX_FRAME_LEN else { return false; }
    let lcos = dec.lsp_cos_table[0..blen];
    let exps = dec.v1_ch[ch].exponents[0..blen];
    guard lcos.len >= blen && exps.len >= blen else { return false; }
    for i in blen {
        var p: f32 = 0.5;
        var q: f32 = 0.5;
        let w: f32 = lcos[i];
        var j: i64 = 1;
        while j < WMA_NB_LSP_COEFS {
            q *= w - lsp[j - 1];
            p *= w - lsp[j];
            j += 2;
        }
        p *= p * (2.0 - w);
        q *= q * (2.0 + w);
        let vv: f64 = p + q;
        var v: f32 = 0.0;
        if vv > 0.0 {
            let s1: f64 = wma_sqrt_f64(vv);
            let s2: f64 = wma_sqrt_f64(s1);
            if s2 > 0.0 {
                v = (1.0 / s2) as f32;
            }
        }
        if v > val_max {
            val_max = v;
        }
        exps[i] = v;
    }
    dec.v1_ch[ch].max_exponent = val_max;
    return true;
}

fn wma_refill_slow(src: const u8[:], bpos: i64&, bbuf: u64&, bcnt: i32&) {
    let slen = src.len;
    var p = bpos;
    var c = bcnt;
    while c <= 56 && p >= 0 && p < slen {
        bbuf |= (src[p] as u64) << ((56 - c) as! u64);
        c += 8;
        p += 1;
    }
    bpos = p;
    bcnt = c;
}

fn wma_v1_run_level_decode(
    r:              BitReader&,
    src:            const u8[:],
    vlc_idx:        i64,
    out_coefs:      i32[:],
    num_coefs:      i64,
    block_len:      i64,
    frame_len_bits: i32,
    coef_nb_bits:   i32,
) -> bool, i64 {
    guard vlc_idx >= 0 && vlc_idx < WMA_COEF_HUF_OFF.len && vlc_idx < WMA_COEF_DATA_OFF.len && vlc_idx < WMA_COEF_DATA_N.len else {
        return false, 0;
    }
    let lut_off:   i64 = WMA_COEF_HUF_OFF[vlc_idx];
    let data_off:  i64 = WMA_COEF_DATA_OFF[vlc_idx];
    let data_n:    i64 = WMA_COEF_DATA_N[vlc_idx];
    let coef_mask: i64 = block_len - 1;
    guard block_len > 0 && (block_len & coef_mask) == 0 && out_coefs.len >= block_len else { return false, 0; }
    guard lut_off >= 0 && lut_off + 128 <= WMA_COEF_HUF_LUT.len else { return false, 0; }
    guard data_off >= 0 && data_n >= 0 && data_off + data_n <= WMA_COEF_RUN.len && data_off + data_n <= WMA_COEF_LEVEL.len else {
        return false, 0;
    }
    let root_lut = WMA_COEF_HUF_LUT[lut_off..lut_off + 128];
    let run_s = WMA_COEF_RUN[data_off..data_off + data_n];
    let lvl_s = WMA_COEF_LEVEL[data_off..data_off + data_n];
    let out_c = out_coefs[0..block_len];
    guard root_lut.len >= 128 && run_s.len >= data_n && lvl_s.len >= data_n && out_c.len >= block_len else {
        return false, 0;
    }
    let slen = src.len;
    var bpos = r.byte_pos;
    var bbuf = r.bit_buf;
    var bcnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = bbuf;
        r.bit_count = bcnt;
    }
    var offset: i64 = 0;
    var max_nz: i64 = 0;

    while offset < num_coefs {
        if bcnt < 24 {
            let b4 = bpos + 4;
            if bpos >= 0 && b4 >= bpos && b4 <= slen {
                let ws = src[bpos..b4];
                guard ws.len >= 4 else { return false, 0; }
                let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                bbuf |= w << ((32 - bcnt) as! u64);
                bcnt += 32;
                bpos = b4;
            } else {
                wma_refill_slow(src, bpos, bbuf, bcnt);
            }
        }
        var c_i: i64 = 0;
        var need_huff = bcnt < 15;
        if !need_huff {
            let bbuf_s = bbuf;
            let bcnt_s = bcnt;
            let peek0: i64 = (bbuf >> 57) as! i64;
            guard peek0 >= 0 && peek0 < 128 else { return false, 0; }
            let e0: u32 = root_lut[peek0];
            if e0 == 0 {
                return false, 0;
            }
            if (e0 & 0x80000000) == 0 {
                let sbits: i32 = ((e0 >> 24) & 0x7F) as! i32;
                guard sbits > 0 && sbits <= 7 else { return false, 0; }
                c_i = e0 & 0x00FFFFFF;
                bbuf <<= (sbits as! u64);
                bcnt -= sbits;
            } else {
                bbuf <<= 7;
                bcnt -= 7;
                let off1: i64 = lut_off + (e0 & 0x7FFFFFFF);
                guard off1 >= 0 && off1 + 128 <= WMA_COEF_HUF_LUT.len else { return false, 0; }
                let sub_lut = WMA_COEF_HUF_LUT[off1..off1 + 128];
                let peek1: i64 = (bbuf >> 57) as! i64;
                guard sub_lut.len >= 128 && peek1 >= 0 && peek1 < 128 else { return false, 0; }
                let e1: u32 = sub_lut[peek1];
                if e1 == 0 {
                    return false, 0;
                }
                if (e1 & 0x80000000) == 0 {
                    let sbits: i32 = (((e1 >> 24) & 0x7F) as! i32) - 7;
                    guard sbits > 0 && sbits <= 7 else { return false, 0; }
                    c_i = e1 & 0x00FFFFFF;
                    bbuf <<= (sbits as! u64);
                    bcnt -= sbits;
                } else {
                    bbuf = bbuf_s;
                    bcnt = bcnt_s;
                    need_huff = true;
                }
            }
            if !need_huff && c_i > 1 {
                guard c_i >= 0 && c_i < data_n else { return false, 0; }
                offset += run_s[c_i];
                let lvl: i32 = lvl_s[c_i];
                let sbit = bbuf >> 63;
                bbuf <<= 1;
                bcnt -= 1;
                let idx = offset & coef_mask;
                guard idx >= 0 && idx < block_len else { return false, 0; }
                out_c[idx] = if sbit != 0 { lvl } else { -lvl };
                if idx + 1 > max_nz { max_nz = idx + 1; }
                offset += 1;
                continue;
            }
        }
        if need_huff {
            r.byte_pos = bpos;
            r.bit_buf = bbuf;
            r.bit_count = bcnt;
            let code, ok_h = wma_read_huff(r, src, WMA_COEF_HUF_LUT, lut_off);
            bpos = r.byte_pos;
            bbuf = r.bit_buf;
            bcnt = r.bit_count;
            guard ok_h else { return false, 0; }
            c_i = code;
            if c_i > 1 {
                guard c_i >= 0 && c_i < data_n else { return false, 0; }
                offset += run_s[c_i];
                let lvl: i32 = lvl_s[c_i];
                var sbit: u32 = 0;
                if bcnt >= 1 {
                    sbit = (bbuf >> 63) as! u32;
                    bbuf <<= 1;
                    bcnt -= 1;
                } else {
                    r.byte_pos = bpos;
                    r.bit_buf = bbuf;
                    r.bit_count = bcnt;
                    let sb, ok_s = r.read_u32(src, 1);
                    bpos = r.byte_pos;
                    bbuf = r.bit_buf;
                    bcnt = r.bit_count;
                    guard ok_s else { return false, 0; }
                    sbit = sb;
                }
                let idx = offset & coef_mask;
                guard idx >= 0 && idx < block_len else { return false, 0; }
                out_c[idx] = if sbit != 0 { lvl } else { -lvl };
                if idx + 1 > max_nz { max_nz = idx + 1; }
                offset += 1;
                continue;
            }
        }
        if c_i == 1 {
            break;
        }
        r.byte_pos = bpos;
        r.bit_buf = bbuf;
        r.bit_count = bcnt;
        let esc_lvl, ok_l = r.read_u32(src, coef_nb_bits);
        let esc_run, ok_r = r.read_u32(src, frame_len_bits);
        let sbit, ok_s = r.read_u32(src, 1);
        bpos = r.byte_pos;
        bbuf = r.bit_buf;
        bcnt = r.bit_count;
        guard ok_l && ok_r && ok_s else { return false, 0; }
        offset += esc_run;
        let lvl_i: i32 = esc_lvl as! i32;
        let idx = offset & coef_mask;
        guard idx >= 0 && idx < block_len else { return false, 0; }
        out_c[idx] = if sbit != 0 { lvl_i } else { -lvl_i };
        if idx + 1 > max_nz { max_nz = idx + 1; }
        offset += 1;
    }
    return offset <= num_coefs, max_nz;
}

fn wma_v1_window(dec: WmaDecoder&, out_off: i64) {
    let blen: i64 = dec.block_len;
    let dbl:  i64 = blen * 2;
    guard blen > 0 && out_off >= 0 && out_off + dbl <= dec.frame_out.len && dbl <= dec.imdct_out.len else {
        return;
    }
    let fo = dec.frame_out[out_off..out_off + dbl];
    let io = dec.imdct_out[0..dbl];
    guard fo.len >= dbl && io.len >= dbl else { return; }
    if dec.block_len_bits <= dec.prev_block_len_bits {
        let bsize: i64 = dec.frame_len_bits - dec.block_len_bits;
        let woff:  i64 = wma_v1_sine_win_offset(dec, bsize);
        guard woff >= 0 && woff + blen <= dec.sine_wins.len else { return; }
        let sw = dec.sine_wins[woff..woff + blen];
        let fo_l = fo[0..blen];
        let io_l = io[0..blen];
        guard sw.len >= blen && fo_l.len >= blen && io_l.len >= blen else { return; }
        for i in blen {
            fo_l[i] += io_l[i] * sw[i];
        }
    } else {
        let plen:  i64 = 1 << dec.prev_block_len_bits;
        let n:     i64 = (blen - plen) / 2;
        let bsize: i64 = dec.frame_len_bits - dec.prev_block_len_bits;
        let woff:  i64 = wma_v1_sine_win_offset(dec, bsize);
        let np:    i64 = n + plen;
        guard n >= 0 && plen >= 0 && np <= blen && woff >= 0 && woff + plen <= dec.sine_wins.len else { return; }
        let sw = dec.sine_wins[woff..woff + plen];
        let fo_m = fo[n..np];
        let io_m = io[n..np];
        guard sw.len >= plen && fo_m.len >= plen && io_m.len >= plen else { return; }
        for i in plen {
            fo_m[i] += io_m[i] * sw[i];
        }
        let fo_t = fo[np..blen];
        let io_t = io[np..blen];
        guard fo_t.len >= n && io_t.len >= n else { return; }
        for i in n {
            fo_t[i] = io_t[i];
        }
    }

    let fo_r = fo[blen..dbl];
    let io_r = io[blen..dbl];
    guard fo_r.len >= blen && io_r.len >= blen else { return; }
    if dec.block_len_bits <= dec.next_block_len_bits {
        let bsize: i64 = dec.frame_len_bits - dec.block_len_bits;
        let woff:  i64 = wma_v1_sine_win_offset(dec, bsize);
        guard woff >= 0 && woff + blen <= dec.sine_wins.len else { return; }
        let sw = dec.sine_wins[woff..woff + blen];
        guard sw.len >= blen else { return; }
        for i in blen {
            let rev: i64 = blen - 1 - i;
            guard rev >= 0 && rev < blen else { break; }
            fo_r[i] = io_r[i] * sw[rev];
        }
    } else {
        let nlen:  i64 = 1 << dec.next_block_len_bits;
        let n:     i64 = (blen - nlen) / 2;
        let bsize: i64 = dec.frame_len_bits - dec.next_block_len_bits;
        let woff:  i64 = wma_v1_sine_win_offset(dec, bsize);
        let nn:    i64 = n + nlen;
        guard n >= 0 && nlen >= 0 && nn <= blen && woff >= 0 && woff + nlen <= dec.sine_wins.len else { return; }
        let sw = dec.sine_wins[woff..woff + nlen];
        let fo_rm = fo_r[n..nn];
        let io_rm = io_r[n..nn];
        let fo_rz = fo_r[nn..blen];
        guard sw.len >= nlen && fo_rm.len >= nlen && io_rm.len >= nlen && fo_rz.len >= n else { return; }
        for i in n {
            fo_r[i] = io_r[i];
        }
        for i in nlen {
            let rev: i64 = nlen - 1 - i;
            guard rev >= 0 && rev < nlen else { break; }
            fo_rm[i] = io_rm[i] * sw[rev];
        }
        for i in n {
            fo_rz[i] = 0.0;
        }
    }
}

fn wma_v1_total_gain_to_bits(total_gain: i64) -> i32 {
    if total_gain < 15 {
        return 13;
    }
    if total_gain < 32 {
        return 12;
    }
    if total_gain < 40 {
        return 11;
    }
    if total_gain < 45 {
        return 10;
    }
    return 9;
}

fn wma_v1_decode_block(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> i32 {
    let ch_cnt: i64 = dec.channels;
    guard ch_cnt >= 1 && ch_cnt <= WMA_V1_MAX_CHANNELS && dec.nb_block_sizes >= 1 && dec.nb_block_sizes <= WMA_V1_MAX_SIZES else {
        return -1;
    }
    if dec.use_variable_block_len {
        var n_log: i32 = 1;
        var vtmp:  i64 = dec.nb_block_sizes - 1;
        while vtmp > 1 {
            n_log += 1;
            vtmp = vtmp >> 1;
        }
        if dec.reset_block_lengths {
            dec.reset_block_lengths = false;
            let p_v, ok_p = r.read_u32(src, n_log);
            guard ok_p && p_v < dec.nb_block_sizes else { return -1; }
            dec.prev_block_len_bits = dec.frame_len_bits - p_v;
            let b_v, ok_b = r.read_u32(src, n_log);
            guard ok_b && b_v < dec.nb_block_sizes else { return -1; }
            dec.block_len_bits = dec.frame_len_bits - b_v;
        } else {
            dec.prev_block_len_bits = dec.block_len_bits;
            dec.block_len_bits = dec.next_block_len_bits;
        }
        let n_v, ok_n = r.read_u32(src, n_log);
        guard ok_n && n_v < dec.nb_block_sizes else { return -1; }
        dec.next_block_len_bits = dec.frame_len_bits - n_v;
    } else {
        dec.next_block_len_bits = dec.frame_len_bits;
        dec.prev_block_len_bits = dec.frame_len_bits;
        dec.block_len_bits = dec.frame_len_bits;
    }

    let bsize: i64 = dec.frame_len_bits - dec.block_len_bits;
    guard bsize >= 0 && bsize < dec.nb_block_sizes && bsize < WMA_V1_MAX_SIZES else { return -1; }
    dec.block_len = 1 << dec.block_len_bits;
    guard dec.block_len > 0 && dec.block_len <= WMA_V1_MAX_FRAME_LEN && dec.frame_len > 0 && dec.frame_len <= WMA_MAX_FRAME_OUT_LEN && dec.block_pos >= 0 && dec.block_pos + dec.block_len <= dec.frame_len else {
        return -1;
    }

    dec.ms_stereo = false;
    if ch_cnt == 2 {
        let ms, ok_ms = r.read_u32(src, 1);
        guard ok_ms else { return -1; }
        dec.ms_stereo = ms != 0;
    }

    var any_coded: bool = false;
    for c in ch_cnt {
        let cc, ok_cc = r.read_u32(src, 1);
        guard ok_cc else { return -1; }
        dec.v1_ch[c].channel_coded = cc != 0;
        if cc != 0 {
            any_coded = true;
        }
    }

    var nb_coefs: i64[WMA_V1_MAX_CHANNELS];
    if any_coded {
        var total_gain: i64 = 1;
        loop {
            let tg, ok_tg = r.read_u32(src, 7);
            guard ok_tg else { return -1; }
            total_gain += tg;
            if tg != 127 {
                break;
            }
        }
        let coef_nb_bits: i32 = wma_v1_total_gain_to_bits(total_gain);
        let n_base:       i64 = dec.coefs_end[bsize] - dec.coefs_start;
        for c in ch_cnt {
            nb_coefs[c] = n_base;
        }

        let nhb: i64 = dec.exponent_high_sizes[bsize];
        guard ch_cnt >= 1 && ch_cnt <= WMA_V1_MAX_CHANNELS && nhb >= 0 && nhb <= 25 else { return -1; }
        let hb_off = bsize * 25;
        if dec.use_noise_coding {
            for c in ch_cnt {
                let vch .= dec.v1_ch[c];
                if vch.channel_coded {
                    for i in nhb {
                        let hb, ok_hb = r.read_u32(src, 1);
                        guard ok_hb else { return -1; }
                        vch.high_band_coded[i] = hb as! u8;
                        if hb != 0 {
                            nb_coefs[c] -= dec.exponent_high_bands[hb_off + i];
                        }
                    }
                }
            }
            for c in ch_cnt {
                let vch .= dec.v1_ch[c];
                if vch.channel_coded {
                    var hval:     i32  = 0;
                    var has_hval: bool = false;
                    for i in nhb {
                        if vch.high_band_coded[i] != 0 {
                            if !has_hval {
                                let raw_hv, ok_hv = r.read_u32(src, 7);
                                guard ok_hv else { return -1; }
                                hval = (raw_hv as! i32) - 19;
                                has_hval = true;
                            } else {
                                let d_hv, ok_d = wma_read_huff(r, src, WMA_HGAIN_HUF_LUT, 0);
                                guard ok_d else { return -1; }
                                hval += d_hv - 18;
                            }
                            vch.high_band_values[i] = hval;
                        }
                    }
                }
            }
        }

        var read_exp: bool = dec.block_len_bits == dec.frame_len_bits;
        if !read_exp {
            let eb, ok_eb = r.read_u32(src, 1);
            guard ok_eb else { return -1; }
            read_exp = eb != 0;
        }
        if read_exp {
            for c in ch_cnt {
                if dec.v1_ch[c].channel_coded {
                    let ok_ex: bool = if dec.use_exp_vlc {
                        wma_v1_decode_exp_vlc(dec, r, src, c)
                    } else {
                        wma_v1_decode_exp_lsp(dec, r, src, c)
                    };
                    guard ok_ex else { return -1; }
                    let vch .= dec.v1_ch[c];
                    vch.exponents_bsize = bsize;
                    vch.exponents_initialized = true;
                }
            }
        }

        for c in ch_cnt {
            if dec.v1_ch[c].channel_coded && !dec.v1_ch[c].exponents_initialized {
                return -1;
            }
        }

        var max_nz: i64[WMA_V1_MAX_CHANNELS] = [0; WMA_V1_MAX_CHANNELS];
        for c in ch_cnt {
            let vch .= dec.v1_ch[c];
            if vch.channel_coded {
                let tidx: i64 = if c == 1 && dec.ms_stereo { 1 } else { 0 };
                let blen: i64 = dec.block_len;
                let c1 = vch.coefs1[..blen];
                guard c1.len >= blen else { return -1; }
                for k in blen {
                    c1[k] = 0;
                }
                let ok_rl, m_nz = wma_v1_run_level_decode(
                    r,
                    src,
                    dec.coef_vlc_base + tidx,
                    c1,
                    nb_coefs[c],
                    blen,
                    dec.frame_len_bits as! i32,
                    coef_nb_bits,
                );
                guard ok_rl else { return -1; }
                max_nz[c] = m_nz;
            }
            if dec.kind == WmaCodecKind.V1 && ch_cnt >= 2 {
                r.align_byte();
            }
        }

        let n4: i64 = dec.block_len / 2;
        var mdct_norm: f64 = 1.0 / n4;
        if dec.kind == WmaCodecKind.V1 {
            mdct_norm *= wma_sqrt_f64(n4);
        }
        let gain_pow10: f64 = wma_pow10_f64(total_gain * 0.05);

        let blen_c: i64 = dec.block_len;
        let ntab = dec.noise_table[..];
        guard ntab.len == WMA_NOISE_TAB_SIZE else { return -1; }
        for c in ch_cnt {
            let ch .= dec.v1_ch[c];
            if ch.channel_coded {
                let esize: i64 = ch.exponents_bsize;
                guard esize >= bsize && ch.max_exponent > 0.0 else { return -1; }
                let mult: f64 = (gain_pow10 / ch.max_exponent) * mdct_norm;
                var ci: i64 = 0;
                let exps = ch.exponents[..blen_c];
                let coefs = ch.coefs[..blen_c];
                let cf1 = ch.coefs1[..blen_c];
                guard exps.len >= blen_c && coefs.len >= blen_c && cf1.len >= blen_c else { return -1; }

                if dec.use_noise_coding {
                    let c_start: i64 = dec.coefs_start;
                    let c_end:   i64 = dec.coefs_end[bsize];
                    guard c_start >= 0 && c_start <= blen_c && c_end >= c_start && c_end <= blen_c else {
                        return -1;
                    }
                    for i in c_start {
                        let e_idx: i64 = (i << bsize) >> esize;
                        guard e_idx >= 0 && e_idx < blen_c && ci >= 0 && ci < blen_c else { return -1; }
                        let nidx: i64 = dec.noise_index & (WMA_NOISE_TAB_SIZE - 1);
                        guard nidx >= 0 && nidx < WMA_NOISE_TAB_SIZE else { return -1; }
                        coefs[ci] = (ntab[nidx] * exps[e_idx] * mult) as f32;
                        dec.noise_index = (nidx + 1) & (WMA_NOISE_TAB_SIZE - 1);
                        ci += 1;
                    }

                    let n1:    i64 = dec.exponent_high_sizes[bsize];
                    let hb_st: i64 = dec.high_band_start[bsize];
                    guard n1 >= 0 && n1 <= WMA_HIGH_BAND_MAX_SIZE && n1 <= 25 && hb_st >= c_start else { return -1; }
                    var exp_power:      f64[WMA_HIGH_BAND_MAX_SIZE];
                    var exp_pos:        i64 = (hb_st << bsize) >> esize;
                    var last_high_band: i64 = 0;
                    for j in n1 {
                        let nh: i64 = dec.exponent_high_bands[hb_off + j];
                        if ch.high_band_coded[j] != 0 {
                            var e2: f64 = 0.0;
                            for i in nh {
                                let e_idx = exp_pos + ((i << bsize) >> esize);
                                guard e_idx >= 0 && e_idx < blen_c else { return -1; }
                                let v: f64 = exps[e_idx];
                                e2 += v * v;
                            }
                            exp_power[j] = e2 / nh;
                            last_high_band = j;
                        }
                        exp_pos += (nh << bsize) >> esize;
                    }

                    var main_exp_pos: i64 = (c_start << bsize) >> esize;
                    var c1_idx:       i64 = 0;
                    for j in -1..n1 {
                        let n_seg: i64 = if j < 0 {
                            hb_st - c_start
                        } else {
                            dec.exponent_high_bands[hb_off + j]
                        };
                        guard n_seg >= 0 && ci >= 0 && ci + n_seg <= blen_c else { return -1; }
                        if j >= 0 && ch.high_band_coded[j] != 0 {
                            var mult1: f64 = 0.0;
                            if exp_power[last_high_band] > 0.0 {
                                mult1 = wma_sqrt_f64(exp_power[j] / exp_power[last_high_band]);
                            }
                            mult1 *= wma_pow10_f64(ch.high_band_values[j] * 0.05);
                            mult1 /= ch.max_exponent * dec.noise_mult;
                            mult1 *= mdct_norm;
                            for i in n_seg {
                                let nidx: i64 = dec.noise_index & (WMA_NOISE_TAB_SIZE - 1);
                                guard nidx >= 0 && nidx < WMA_NOISE_TAB_SIZE else { return -1; }
                                let noise: f64 = ntab[nidx];
                                dec.noise_index = (nidx + 1) & (WMA_NOISE_TAB_SIZE - 1);
                                let e_idx = main_exp_pos + ((i << bsize) >> esize);
                                guard e_idx >= 0 && e_idx < blen_c && ci < blen_c else { return -1; }
                                let ev: f64 = exps[e_idx];
                                coefs[ci] = (noise * ev * mult1) as f32;
                                ci += 1;
                            }
                        } else {
                            guard c1_idx >= 0 && c1_idx + n_seg <= blen_c else { return -1; }
                            for i in n_seg {
                                let nidx: i64 = dec.noise_index & (WMA_NOISE_TAB_SIZE - 1);
                                guard nidx >= 0 && nidx < WMA_NOISE_TAB_SIZE else { return -1; }
                                let noise: f64 = ntab[nidx];
                                dec.noise_index = (nidx + 1) & (WMA_NOISE_TAB_SIZE - 1);
                                let e_idx = main_exp_pos + ((i << bsize) >> esize);
                                guard e_idx >= 0 && e_idx < blen_c && c1_idx < blen_c && ci < blen_c else { return -1; }
                                let ev: f64 = exps[e_idx];
                                coefs[ci] = ((cf1[c1_idx] + noise) * ev * mult) as f32;
                                c1_idx += 1;
                                ci += 1;
                            }
                        }
                        main_exp_pos += (n_seg << bsize) >> esize;
                    }

                    let nhigh:    i64 = blen_c - c_end;
                    let hi_e_idx: i64 = main_exp_pos - ((1 << bsize) >> esize);
                    let hi_e:     f64 = if hi_e_idx >= 0 && hi_e_idx < blen_c { exps[hi_e_idx] } else { 0.0 };
                    let m_hi:     f64 = mult * hi_e;
                    guard nhigh >= 0 && ci >= 0 && ci + nhigh <= blen_c else { return -1; }
                    for i in nhigh {
                        let nidx: i64 = dec.noise_index & (WMA_NOISE_TAB_SIZE - 1);
                        guard nidx >= 0 && nidx < WMA_NOISE_TAB_SIZE && ci < blen_c else { return -1; }
                        coefs[ci] = (ntab[nidx] * m_hi) as f32;
                        dec.noise_index = (nidx + 1) & (WMA_NOISE_TAB_SIZE - 1);
                        ci += 1;
                    }
                } else {
                    let c_start: i64 = dec.coefs_start;
                    let n_c:     i64 = nb_coefs[c];
                    let nhigh:   i64 = blen_c - dec.coefs_end[bsize];
                    guard c_start >= 0 && n_c >= 0 && nhigh >= 0 && c_start + n_c + nhigh <= blen_c else {
                        return -1;
                    }
                    let mult_f: f32 = mult as f32;
                    let c_pad0 = coefs[0..c_start];
                    guard c_pad0.len >= c_start else { return -1; }
                    for i in c_start {
                        c_pad0[i] = 0.0;
                    }
                    ci = c_start;
                    if bsize == esize {
                        guard n_c <= blen_c && ci + n_c <= blen_c else { return -1; }
                        let nz_n: i64 = if max_nz[c] < n_c { max_nz[c] } else { n_c };
                        guard nz_n >= 0 && nz_n <= n_c else { return -1; }
                        let c_dst = coefs[ci..ci + n_c];
                        guard c_dst.len >= n_c else { return -1; }
                        for i in nz_n {
                            c_dst[i] = cf1[i] * exps[i] * mult_f;
                        }
                        for i in nz_n..n_c {
                            c_dst[i] = 0.0;
                        }
                        ci += n_c;
                    } else {
                        for i in n_c {
                            let e_idx = (i << bsize) >> esize;
                            guard e_idx >= 0 && e_idx < blen_c && ci < blen_c else { return -1; }
                            coefs[ci] = cf1[i] * exps[e_idx] * mult_f;
                            ci += 1;
                        }
                    }
                    let c_pad1 = coefs[ci..ci + nhigh];
                    guard c_pad1.len >= nhigh else { return -1; }
                    for i in nhigh {
                        c_pad1[i] = 0.0;
                    }
                }
            }
        }

        if dec.ms_stereo && dec.v1_ch[1].channel_coded {
            let blen = dec.block_len;
            guard blen > 0 && blen <= WMA_V1_MAX_FRAME_LEN else { return -1; }
            let c0 .= dec.v1_ch[0].coefs[..blen];
            let c1 .= dec.v1_ch[1].coefs[..blen];
            guard c0.len >= blen && c1.len >= blen else { return -1; }
            if !dec.v1_ch[0].channel_coded {
                for i in blen {
                    c0[i] = 0.0;
                }
                dec.v1_ch[0].channel_coded = true;
            }
            for i in blen {
                let a: f32 = c0[i];
                let b: f32 = c1[i];
                c0[i] = a + b;
                c1[i] = a - b;
            }
        }
    }

    let blen_w:  i64 = dec.block_len;
    let imdct_n: i64 = blen_w * 2;
    if !(dec.imdct_cur.packed_v1 && imdct_n >= 256 && imdct_n <= 4096) && dec.imdct_cur.n != imdct_n {
        wma_init_imdct_tables(dec.imdct_cur, imdct_n);
    }
    guard blen_w > 0 && blen_w <= WMA_V1_MAX_FRAME_LEN && imdct_n <= WMA_IMDCT_MAX_N else { return -1; }
    let scale_v1:    f32  = -1.0 / 32768.0;
    let steady_len:  bool = dec.block_len_bits == dec.prev_block_len_bits && dec.block_len_bits == dec.next_block_len_bits;
    let ms_silent_r: bool = dec.ms_stereo && ch_cnt == 2 && !dec.v1_ch[1].channel_coded;
    let sw_off:      i64  = if steady_len { wma_v1_sine_win_offset(dec, bsize) } else { 0 };
    let sw_end:      i64  = sw_off + blen_w;
    for c in ch_cnt {
        let n4:     i64 = blen_w / 2;
        let ch_off: i64 = c * WMA_MAX_FRAME_OUT_LEN * 2;
        let index:  i64 = (dec.frame_len / 2) + dec.block_pos - n4;
        let fo_off: i64 = ch_off + index;
        let fo_end: i64 = fo_off + imdct_n;
        if dec.v1_ch[c].channel_coded {
            let v_coefs = dec.v1_ch[c].coefs[0..blen_w];
            if steady_len && !ms_silent_r && fo_off >= 0 && fo_end >= fo_off && fo_end <= dec.frame_out.len &&
               sw_off >= 0 && sw_end >= sw_off && sw_end <= dec.sine_wins.len {
                wma_imdct_window_v1(
                    dec.imdct_cur,
                    imdct_n,
                    v_coefs,
                    dec.imdct_re[..], dec.imdct_im[..],
                    dec.imdct_out[0..blen_w],
                    dec.sine_wins[sw_off..sw_end],
                    dec.frame_out[fo_off..fo_end],
                    scale_v1,
                );
                continue;
            }
            wma_imdct_full(dec.imdct_cur, imdct_n, v_coefs, dec.imdct_out[0..imdct_n], dec.imdct_re[..], dec.imdct_im[..], scale_v1);
        } else if !(dec.ms_stereo && c == 1) {
            let io_clr = dec.imdct_out[0..imdct_n];
            guard io_clr.len >= imdct_n else { return -1; }
            for i in imdct_n {
                io_clr[i] = 0.0;
            }
        }
        wma_v1_window(dec, fo_off);
    }

    dec.block_num += 1;
    dec.block_pos += dec.block_len;
    if dec.block_pos >= dec.frame_len {
        return 1;
    }
    return 0;
}

fn wma_v1_decode_frame(dec: WmaDecoder&, r: BitReader&, src: const u8[:], out: f32[:], sample_off: i64) -> bool {
    dec.block_num = 0;
    dec.block_pos = 0;
    loop {
        let st: i32 = wma_v1_decode_block(dec, r, src);
        guard st >= 0 else { return false; }
        if st > 0 {
            break;
        }
    }

    let ch_cnt: i64 = dec.channels;
    let flen:   i64 = dec.frame_len;
    guard ch_cnt >= 1 && ch_cnt <= WMA_V1_MAX_CHANNELS && flen > 0 && flen <= WMA_MAX_FRAME_OUT_LEN else {
        return false;
    }
    guard sample_off >= 0 && (sample_off + flen) * ch_cnt <= out.len else {
        return false;
    }
    guard ch_cnt * WMA_MAX_FRAME_OUT_LEN * 2 <= dec.frame_out.len else { return false; }
    if ch_cnt == 2 {
        let r_st: i64 = WMA_MAX_FRAME_OUT_LEN * 2;
        let r_ed: i64 = r_st + flen;
        let o_st: i64 = sample_off * 2;
        let o_ed: i64 = (sample_off + flen) * 2;
        let l = dec.frame_out[0..flen];
        let r_ch = dec.frame_out[r_st..r_ed];
        let out_s = out[o_st..o_ed];
        guard l.len >= flen && r_ch.len >= flen && out_s.len >= flen * 2 else { return false; }
        for i in flen {
            let o2: i64 = i * 2;
            guard o2 + 1 < out_s.len else { break; }
            out_s[o2] = l[i];
            out_s[o2 + 1] = r_ch[i];
        }
    } else {
        let o_ed: i64 = sample_off + flen;
        let l = dec.frame_out[0..flen];
        let out_s = out[sample_off..o_ed];
        guard l.len >= flen && out_s.len >= flen else { return false; }
        for i in flen {
            out_s[i] = l[i];
        }
    }
    for c in ch_cnt {
        let ch_base: i64 = c * WMA_MAX_FRAME_OUT_LEN * 2;
        let mid:     i64 = ch_base + flen;
        let end_c:   i64 = ch_base + flen * 2;
        guard ch_base >= 0 && mid >= ch_base && end_c >= mid && end_c <= dec.frame_out.len else { return false; }
        let cur_s = dec.frame_out[ch_base..mid];
        let nxt_s = dec.frame_out[mid..end_c];
        guard cur_s.len >= flen && nxt_s.len >= flen else { return false; }
        for i in flen {
            cur_s[i] = nxt_s[i];
            nxt_s[i] = 0.0;
        }
    }
    return true;
}

// Decodes one ASF packet into interleaved f32 PCM samples. Pass an empty slice at EOF to flush delayed OLA samples.
//
// Example:
//   res := dec.decode_packet_f32(pkt_bytes, pcm_out)
fn decode_packet_f32(dec: WmaDecoder&, pkt: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    if dec.kind == WmaCodecKind.Pro || dec.kind == WmaCodecKind.Lossless {
        return wma_pkt_decode_shared(dec, pkt, out_interleaved_f32);
    }
    var res: DecodeResult = DecodeResult {};
    if dec.kind != WmaCodecKind.V1 && dec.kind != WmaCodecKind.V2 {
        res.err = CodecError.UnsupportedFormat;
        return res;
    }

    let ch_cnt: i64 = dec.channels;
    let flen:   i64 = dec.frame_len;
    if pkt.len == 0 {
        if dec.eof_done {
            return res;
        }
        guard out_interleaved_f32.len >= flen * ch_cnt else {
            res.err = CodecError.OutputBufferTooSmall;
            return res;
        }
        for i in flen {
            for c in ch_cnt {
                out_interleaved_f32[i * ch_cnt + c] = dec.frame_out[c * WMA_MAX_FRAME_OUT_LEN * 2 + i];
            }
        }
        dec.last_superframe_len = 0;
        dec.eof_done = true;
        res.frames_written = flen;
        return res;
    }

    let ba: i64 = dec.block_align;
    guard pkt.len >= ba else {
        res.err = CodecError.NeedMoreInput;
        return res;
    }
    let buf: const u8[:] = pkt[0..ba];
    var r:          BitReader = BitReader {};
    var nb_frames:  i64       = 1;
    var sample_off: i64       = 0;

    if dec.use_bit_reservoir {
        let _sf_idx, ok_sf = r.read_u32(buf, 4);
        let nb_raw, ok_nf = r.read_u32(buf, 4);
        guard ok_sf && ok_nf else {
            dec.last_superframe_len = 0;
            res.err = CodecError.CorruptedBitstream;
            return res;
        }
        nb_frames = (nb_raw as i64) - (if dec.last_superframe_len <= 0 { 1 } else { 0 });
        if nb_frames <= 0 {
            if nb_frames < 0 || r.bits_remaining(buf) <= 8 {
                dec.last_superframe_len = 0;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
            guard dec.last_superframe_len + ba - 1 <= WMA_MAX_SUPERFRAME_BYTES else {
                dec.last_superframe_len = 0;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
            for i in ba - 1 {
                let b, ok_b = r.read_u32(buf, 8);
                guard ok_b else {
                    dec.last_superframe_len = 0;
                    res.err = CodecError.CorruptedBitstream;
                    return res;
                }
                dec.last_superframe[dec.last_superframe_len + i] = b as! u8;
            }
            dec.last_superframe_len += ba - 1;
            res.bytes_consumed = ba;
            return res;
        }

        let need_out: i64 = nb_frames * flen * ch_cnt;
        guard out_interleaved_f32.len >= need_out else {
            res.err = CodecError.OutputBufferTooSmall;
            return res;
        }

        let bo_raw, ok_bo = r.read_u32(buf, (dec.byte_offset_bits + 3) as! i32);
        guard ok_bo && (bo_raw as i32) <= r.bits_remaining(buf) else {
            dec.last_superframe_len = 0;
            res.err = CodecError.CorruptedBitstream;
            return res;
        }
        let bit_offset: i64 = bo_raw;

        if dec.last_superframe_len > 0 {
            let add_bytes: i64 = (bit_offset + 7) >> 3;
            guard dec.last_superframe_len + add_bytes <= WMA_MAX_SUPERFRAME_BYTES else {
                dec.last_superframe_len = 0;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
            var q:     i64 = dec.last_superframe_len;
            var rem_b: i64 = bit_offset;
            while rem_b > 7 {
                let vb, _ = r.read_u32(buf, 8);
                dec.last_superframe[q] = vb as! u8;
                q += 1;
                rem_b -= 8;
            }
            if rem_b > 0 {
                let vb, _ = r.read_u32(buf, rem_b as! i32);
                dec.last_superframe[q] = (vb << ((8 - rem_b) as! u32)) as! u8;
                q += 1;
            }
            for p_idx in 8 {
                dec.last_superframe[q + p_idx] = 0;
            }
            var sr: BitReader = BitReader {};
            let sf_slice: const u8[:] = dec.last_superframe[0..q];
            if dec.last_bitoffset > 0 {
                let _, ok_sk = sr.read_u32(sf_slice, dec.last_bitoffset as! i32);
                guard ok_sk else {
                    dec.last_superframe_len = 0;
                    res.err = CodecError.CorruptedBitstream;
                    return res;
                }
            }
            guard wma_v1_decode_frame(dec, sr, sf_slice, out_interleaved_f32, sample_off) else {
                dec.last_superframe_len = 0;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
            sample_off += flen;
            nb_frames -= 1;
        }

        let hdr_bits: i64 = 4 + 4 + dec.byte_offset_bits + 3;
        let pos_bits: i64 = bit_offset + hdr_bits;
        guard pos_bits < WMA_MAX_SUPERFRAME_BYTES * 8 && pos_bits <= ba * 8 else {
            dec.last_superframe_len = 0;
            res.err = CodecError.CorruptedBitstream;
            return res;
        }
        var fr: BitReader = BitReader {};
        let f_buf:  const u8[:] = buf[(pos_bits >> 3)..ba];
        let skip_b: i32         = (pos_bits & 7) as! i32;
        if skip_b > 0 {
            let _, _ = fr.read_u32(f_buf, skip_b);
        }
        dec.reset_block_lengths = true;
        for f_idx in nb_frames {
            guard wma_v1_decode_frame(dec, fr, f_buf, out_interleaved_f32, sample_off) else {
                dec.last_superframe_len = 0;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
            sample_off += flen;
        }

        let consumed_rel_bits: i64 = (ba * 8 - (pos_bits & ~7)) - fr.bits_remaining(f_buf);
        let abs_bits:          i64 = consumed_rel_bits + (pos_bits & ~7);
        dec.last_bitoffset = abs_bits & 7;
        let byte_pos: i64 = abs_bits >> 3;
        let tail_len: i64 = ba - byte_pos;
        guard tail_len >= 0 && tail_len <= WMA_MAX_SUPERFRAME_BYTES else {
            dec.last_superframe_len = 0;
            res.err = CodecError.CorruptedBitstream;
            return res;
        }
        dec.last_superframe_len = tail_len;
        for i in tail_len {
            dec.last_superframe[i] = buf[byte_pos + i];
        }
    } else {
        guard out_interleaved_f32.len >= flen * ch_cnt else {
            res.err = CodecError.OutputBufferTooSmall;
            return res;
        }
        guard wma_v1_decode_frame(dec, r, buf, out_interleaved_f32, 0) else {
            res.err = CodecError.CorruptedBitstream;
            return res;
        }
        sample_off += flen;
    }

    res.bytes_consumed = ba;
    res.frames_written = sample_off;
    return res;
}

const WMA_PRO_BLOCK_MIN_BITS: i64 = 6;
const WMA_PRO_BLOCK_MAX_BITS: i64 = 12;
const WMA_PRO_BLOCK_SIZES:    i64 = 7;
const WMA_PRO_BLOCK_MIN_SIZE: i64 = 64;
const WMA_PRO_BLOCK_MAX_SIZE: i64 = 4096;

const WMA_PRO_FVAL_TAB: f32[16] = [
    0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0,
    8.0, 9.0, 10.0, 11.0, 12.0, 13.0, 14.0, 15.0,
];

const WMA_PRO_DECORR_OFF: u8[7] = [0, 0, 1, 5, 14, 30, 55];

inline fn wma_log2_u64(v_in: i64) -> i64 {
    if v_in <= 1 {
        return 0;
    }
    return 63 - clz(v_in as! u64);
}

fn wma_pro_sine_win_offset(b_bits: i64) -> i64 {
    // Store Pro windows sequentially for bits 6..12 inside dec.sine_wins:
    // bits 6 -> 64 (off 0), 7 -> 128 (off 64), 8 -> 256 (192), 9 -> 512 (448), 10 -> 1024 (960), 11 -> 2048 (1984), 12 -> 4096 (4032).
    // Note: total length = 8128 <= 8192!
    var off: i64 = 0;
    for b in WMA_PRO_BLOCK_MIN_BITS..b_bits {
        off += 1 << b;
    }
    return off;
}

fn wma_pro_init(dec: WmaDecoder&, codec_data: const u8[:]) -> CodecError {
    guard codec_data.len >= 18 else { return CodecError.InvalidHeader; }
    dec.kind = WmaCodecKind.Pro;
    dec.pro_bits_per_sample = codec_read_le_u16(codec_data, 0);
    let ch_mask: u32 = codec_read_le_u32(codec_data, 2);
    dec.decode_flags = codec_read_le_u16(codec_data, 14);
    guard dec.pro_bits_per_sample >= 1 && dec.pro_bits_per_sample <= 32 else {
        return CodecError.UnsupportedBitDepth;
    }

    var nb_ch: i64 = 0;
    if ch_mask != 0 {
        for b in 32 {
            if ((ch_mask >> (b as! u32)) & 1) != 0 {
                nb_ch += 1;
            }
        }
    } else {
        nb_ch = dec.channels;
    }
    guard nb_ch > 0 && nb_ch <= WMA_MAX_CHANNELS && nb_ch <= dec.channels else {
        return CodecError.UnsupportedChannelLayout;
    }
    dec.channels = nb_ch as! u16;

    dec.pro_log2_frame_size = (wma_log2_u64(dec.block_align) + 4) as! i32;
    guard dec.pro_log2_frame_size <= 25 else { return CodecError.InvalidHeader; }
    dec.pro_len_prefix = (dec.decode_flags & 0x40) != 0;
    dec.pro_drc = (dec.decode_flags & 0x80) != 0;

    let bits: i64 = wma_frame_len_bits(dec.sample_rate, 3, dec.decode_flags);
    guard bits >= WMA_PRO_BLOCK_MIN_BITS && bits <= WMA_PRO_BLOCK_MAX_BITS else {
        return CodecError.UnsupportedBlockSize;
    }
    dec.frame_len_bits = bits;
    dec.pro_samples_per_frame = 1 << bits;
    dec.frame_len = dec.pro_samples_per_frame;

    let log2_max_sf: i64 = (dec.decode_flags & 0x38) >> 3;
    dec.pro_max_subframes = 1 << log2_max_sf;
    guard dec.pro_max_subframes <= WMA_PRO_MAX_SUBFRAMES else { return CodecError.UnsupportedBlockSize; }
    dec.pro_max_sf_len_bit = dec.pro_max_subframes == 16 || dec.pro_max_subframes == 4;
    dec.pro_subframe_len_bits = (wma_log2_u64(log2_max_sf) + 1) as! i32;
    let num_possible_bsizes: i64 = log2_max_sf + 1;
    guard num_possible_bsizes >= 1 && num_possible_bsizes <= 6 else { return CodecError.UnsupportedBlockSize; }

    dec.pro_min_sf_samples = dec.pro_samples_per_frame / dec.pro_max_subframes;
    guard dec.pro_min_sf_samples >= WMA_PRO_BLOCK_MIN_SIZE else { return CodecError.UnsupportedBlockSize; }

    dec.pro_lfe_channel = -1;
    if (ch_mask & 8) != 0 {
        for bit_i in 4 {
            if ((ch_mask >> (bit_i as! u32)) & 1) != 0 {
                dec.pro_lfe_channel += 1;
            }
        }
    }

    let rate: i64 = dec.sample_rate;
    for i in num_possible_bsizes {
        let sf_len: i64 = dec.pro_samples_per_frame >> i;
        var band: i64 = 1;
        dec.pro_sfb_offsets[i * WMA_PRO_MAX_BANDS] = 0;
        var x: i64 = 0;
        while x < WMA_PRO_MAX_BANDS - 1 && dec.pro_sfb_offsets[i * WMA_PRO_MAX_BANDS + band - 1] < sf_len {
            let cf: i64 = WMA_PRO_CRITICAL_FREQ[x];
            var off: i64 = (sf_len * 2 * cf) / rate + 2;
            off = off & ~3;
            if off > dec.pro_sfb_offsets[i * WMA_PRO_MAX_BANDS + band - 1] {
                dec.pro_sfb_offsets[i * WMA_PRO_MAX_BANDS + band] = off as! i16;
                band += 1;
            }
            if off >= sf_len {
                break;
            }
            x += 1;
        }
        dec.pro_sfb_offsets[i * WMA_PRO_MAX_BANDS + band - 1] = sf_len as! i16;
        dec.pro_num_sfb[i] = (band - 1) as! i8;
        guard dec.pro_num_sfb[i] > 0 else { return CodecError.InvalidHeader; }
    }

    for i in num_possible_bsizes {
        let nb: i64 = dec.pro_num_sfb[i];
        for b in nb {
            let s0:      i64 = dec.pro_sfb_offsets[i * WMA_PRO_MAX_BANDS + b];
            let s1:      i64 = dec.pro_sfb_offsets[i * WMA_PRO_MAX_BANDS + b + 1];
            let off_mid: i64 = ((s0 + s1 - 1) << i) >> 1;
            for x in num_possible_bsizes {
                var v: i64 = 0;
                while v + 1 < WMA_PRO_MAX_BANDS && ((dec.pro_sfb_offsets[x * WMA_PRO_MAX_BANDS + v + 1] as i64) << x) < off_mid {
                    v += 1;
                }
                dec.pro_sf_offsets[(i * 6 + x) * WMA_PRO_MAX_BANDS + b] = v as! i8;
            }
        }
    }

    for i in num_possible_bsizes {
        let bsize: i64 = dec.pro_samples_per_frame >> i;
        var cutoff: i64 = (440 * bsize + 3 * (rate >> 1) - 1) / rate;
        if cutoff < 4 {
            cutoff = 4;
        }
        if cutoff > bsize {
            cutoff = bsize;
        }
        dec.pro_subwoofer_cutoffs[i] = cutoff as! i16;
    }

    dec.pro_sin64.copy_from(WMA_PRO_SIN64);
    if dec.sine_wins_mode != 2 {
        for b_bits in WMA_PRO_BLOCK_MIN_BITS..WMA_PRO_BLOCK_MAX_BITS + 1 {
            let wlen: i64 = 1 << b_bits;
            let woff: i64 = wma_pro_sine_win_offset(b_bits);
            wma_init_sine_window(dec.sine_wins[woff..woff + wlen], wlen);
        }
        dec.sine_wins_mode = 2;
    }
    if dec.pro_samples_per_frame <= 2048 && !(dec.imdct_cur.packed_v1 && dec.imdct_cur.n == 4096) {
        wma_init_imdct_v1_cache(dec.imdct_cur);
    }

    dec.flush();
    return CodecError.None;
}

fn wma_pro_decode_sf_len(dec: WmaDecoder&, r: BitReader&, src: const u8[:], offset: i64) -> i64 {
    if offset == dec.pro_samples_per_frame - dec.pro_min_sf_samples {
        return dec.pro_min_sf_samples;
    }
    guard r.bits_remaining(src) >= 1 else { return -1; }
    var shift: i64 = 0;
    if dec.pro_max_sf_len_bit {
        let b0, ok0 = r.read_u32(src, 1);
        guard ok0 else { return -1; }
        if b0 != 0 {
            let rem_bits: i32 = dec.pro_subframe_len_bits - 1;
            let b1, ok1 = r.read_u32(src, rem_bits);
            guard ok1 else { return -1; }
            shift = 1 + b1;
        }
    } else {
        let b0, ok0 = r.read_u32(src, dec.pro_subframe_len_bits);
        guard ok0 else { return -1; }
        shift = b0;
    }
    let sflen: i64 = dec.pro_samples_per_frame >> shift;
    guard sflen >= dec.pro_min_sf_samples && sflen <= dec.pro_samples_per_frame else { return -1; }
    return sflen;
}

fn wma_pro_decode_tilehdr(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    let nch: i64 = dec.channels;
    var num_samples:  i64[WMA_MAX_CHANNELS] = [0; WMA_MAX_CHANNELS];
    var contains_sf:  u8[WMA_MAX_CHANNELS]  = [0; WMA_MAX_CHANNELS];
    var ch_cur_sf:    i64                   = nch;
    var fixed_layout: bool                  = dec.pro_max_subframes == 1;
    var min_len:      i64                   = 0;

    for c in nch {
        dec.pro_ch[c].num_subframes = 0;
    }
    if !fixed_layout {
        let fb, ok_f = r.read_u32(src, 1);
        guard ok_f else { return false; }
        fixed_layout = fb != 0;
    }

    while min_len < dec.pro_samples_per_frame {
        for c in nch {
            if num_samples[c] == min_len {
                if fixed_layout || ch_cur_sf == 1 || min_len == dec.pro_samples_per_frame - dec.pro_min_sf_samples {
                    contains_sf[c] = 1;
                } else {
                    let b, ok_b = r.read_u32(src, 1);
                    guard ok_b else { return false; }
                    contains_sf[c] = b as! u8;
                }
            } else {
                contains_sf[c] = 0;
            }
        }
        let sflen: i64 = wma_pro_decode_sf_len(dec, r, src, min_len);
        guard sflen > 0 else { return false; }
        min_len += sflen;
        for c in nch {
            if contains_sf[c] != 0 {
                let nsf: i64 = dec.pro_ch[c].num_subframes;
                guard nsf < WMA_PRO_MAX_SUBFRAMES else { return false; }
                dec.pro_ch[c].subframe_len[nsf] = sflen as! u16;
                num_samples[c] += sflen;
                dec.pro_ch[c].num_subframes = nsf + 1;
                guard num_samples[c] <= dec.pro_samples_per_frame else { return false; }
            } else if num_samples[c] <= min_len {
                if num_samples[c] < min_len {
                    ch_cur_sf = 0;
                    min_len = num_samples[c];
                }
                ch_cur_sf += 1;
            }
        }
    }

    for c in nch {
        var off: i64 = 0;
        for i in dec.pro_ch[c].num_subframes {
            dec.pro_ch[c].subframe_offset[i] = off as! u16;
            off += dec.pro_ch[c].subframe_len[i];
        }
    }
    return true;
}

fn wma_pro_decode_decorr_matrix(dec: WmaDecoder&, r: BitReader&, src: const u8[:], grp_idx: i64) -> bool {
    let nch: i64 = dec.pro_grp[grp_idx].num_channels;
    var rot_off: i64[64] = [0; 64];
    for i in nch * nch {
        dec.pro_grp[grp_idx].decorr[i] = 0.0;
    }
    let npairs: i64 = (nch * (nch - 1)) >> 1;
    for i in npairs {
        let ro, ok_ro = r.read_u32(src, 6);
        guard ok_ro else { return false; }
        rot_off[i] = ro;
    }
    for i in nch {
        let sb, ok_s = r.read_u32(src, 1);
        guard ok_s else { return false; }
        dec.pro_grp[grp_idx].decorr[nch * i + i] = if sb != 0 { 1.0 } else { -1.0 };
    }
    var off: i64 = 0;
    for i in 1..nch {
        for x in i {
            for y in i + 1 {
                let v1: f32 = dec.pro_grp[grp_idx].decorr[x * nch + y];
                let v2: f32 = dec.pro_grp[grp_idx].decorr[i * nch + y];
                let n:  i64 = rot_off[off + x];
                var sinv: f32 = 0.0;
                var cosv: f32 = 0.0;
                if n < 32 {
                    sinv = dec.pro_sin64[n];
                    cosv = dec.pro_sin64[32 - n];
                } else {
                    sinv = dec.pro_sin64[64 - n];
                    cosv = -dec.pro_sin64[n - 32];
                }
                dec.pro_grp[grp_idx].decorr[y + x * nch] = (v1 * sinv) - (v2 * cosv);
                dec.pro_grp[grp_idx].decorr[y + i * nch] = (v1 * cosv) + (v2 * sinv);
            }
        }
        off += i;
    }
    return true;
}

fn wma_pro_decode_ch_transform(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    dec.pro_num_chgroups = 0;
    let total_ch: i64 = dec.channels;
    if total_ch <= 1 {
        return true;
    }
    let res_b, ok_r = r.read_u32(src, 1);
    guard ok_r && res_b == 0 else { return false; }

    var rem:   i64 = dec.pro_channels_cur_sf;
    var g_idx: i64 = 0;
    while rem > 0 && g_idx < dec.pro_channels_cur_sf {
        dec.pro_grp[g_idx].num_channels = 0;
        dec.pro_grp[g_idx].transform = false;
        if rem > 2 {
            for i in dec.pro_channels_cur_sf {
                let c: i64 = dec.pro_chan_idxs_cur_sf[i];
                if !dec.pro_ch[c].grouped {
                    let mb, ok_mb = r.read_u32(src, 1);
                    guard ok_mb else { return false; }
                    if mb != 0 {
                        let k: i64 = dec.pro_grp[g_idx].num_channels;
                        dec.pro_grp[g_idx].ch_idx[k] = c as! u8;
                        dec.pro_grp[g_idx].num_channels = k + 1;
                        dec.pro_ch[c].grouped = true;
                    }
                }
            }
        } else {
            dec.pro_grp[g_idx].num_channels = rem;
            var k: i64 = 0;
            for i in dec.pro_channels_cur_sf {
                let c: i64 = dec.pro_chan_idxs_cur_sf[i];
                if !dec.pro_ch[c].grouped {
                    dec.pro_grp[g_idx].ch_idx[k] = c as! u8;
                    k += 1;
                }
                dec.pro_ch[c].grouped = true;
            }
        }

        let gch: i64 = dec.pro_grp[g_idx].num_channels;
        if gch == 2 {
            let b0, ok0 = r.read_u32(src, 1);
            guard ok0 else { return false; }
            if b0 != 0 {
                let b1, ok1 = r.read_u32(src, 1);
                guard ok1 && b1 == 0 else { return false; }
            } else {
                dec.pro_grp[g_idx].transform = true;
                let s: f32 = if total_ch == 2 { 1.0 } else { 0.70703125 };
                dec.pro_grp[g_idx].decorr[0] = s;
                dec.pro_grp[g_idx].decorr[1] = -s;
                dec.pro_grp[g_idx].decorr[2] = s;
                dec.pro_grp[g_idx].decorr[3] = s;
            }
        } else if gch > 2 {
            let b0, ok0 = r.read_u32(src, 1);
            guard ok0 else { return false; }
            if b0 != 0 {
                dec.pro_grp[g_idx].transform = true;
                let b1, ok1 = r.read_u32(src, 1);
                guard ok1 else { return false; }
                if b1 != 0 {
                    guard wma_pro_decode_decorr_matrix(dec, r, src, g_idx) else { return false; }
                } else {
                    guard gch <= 6 else { return false; }
                    let doff: i64 = WMA_PRO_DECORR_OFF[gch];
                    for m in gch * gch {
                        dec.pro_grp[g_idx].decorr[m] = WMA_PRO_DECORR[doff + m];
                    }
                }
            }
        }

        if dec.pro_grp[g_idx].transform {
            let all_b, ok_a = r.read_u32(src, 1);
            guard ok_a else { return false; }
            if all_b == 0 {
                for b in dec.pro_num_bands {
                    let tb, ok_tb = r.read_u32(src, 1);
                    guard ok_tb else { return false; }
                    dec.pro_grp[g_idx].transform_band[b] = tb as! u8;
                }
            } else {
                for b in dec.pro_num_bands {
                    dec.pro_grp[g_idx].transform_band[b] = 1;
                }
            }
        }
        rem -= gch;
        g_idx += 1;
    }
    dec.pro_num_chgroups = g_idx;
    return true;
}

fn wma_pro_get_large_val(r: BitReader&, src: const u8[:]) -> u32, bool {
    var n_bits: i32 = 8;
    let b0, ok0 = r.read_u32(src, 1);
    guard ok0 else { return 0, false; }
    if b0 != 0 {
        n_bits += 8;
        let b1, ok1 = r.read_u32(src, 1);
        guard ok1 else { return 0, false; }
        if b1 != 0 {
            n_bits += 8;
            let b2, ok2 = r.read_u32(src, 1);
            guard ok2 else { return 0, false; }
            if b2 != 0 {
                n_bits += 7;
            }
        }
    }
    return r.read_u32(src, n_bits);
}

fn wma_pro_decode_coeffs(dec: WmaDecoder&, r: BitReader&, src: const u8[:], c: i64) -> bool {
    let vlctab, ok_vt = r.read_u32(src, 1);
    guard ok_vt else { return false; }
    guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
    let coff:  i64 = dec.pro_ch[c].coeffs_off;
    let n_vec: i64 = dec.pro_ch[c].num_vec_coeffs;
    let sflen: i64 = dec.pro_subframe_len;
    guard sflen > 0 && (sflen & (sflen - 1)) == 0 && coff >= 0 && coff + sflen <= dec.frame_out.len && n_vec >= 0 && n_vec <= sflen else {
        return false;
    }
    let coefs = dec.frame_out[coff..coff + sflen];
    guard coefs.len >= sflen else { return false; }
    let rl_thr: i64 = sflen >> 8;

    let slen = src.len;
    var bpos = r.byte_pos;
    var bbuf = r.bit_buf;
    var bcnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = bbuf;
        r.bit_count = bcnt;
    }

    var cur_c:     i64  = 0;
    var num_zeros: i64  = 0;
    var rl_mode:   bool = false;

    while (dec.pro_transmit_num_vec || !rl_mode) && cur_c + 3 < n_vec {
        if bcnt < 24 {
            let b4 = bpos + 4;
            if bpos >= 0 && b4 >= bpos && b4 <= slen {
                let ws = src[bpos..b4];
                guard ws.len >= 4 else { return false; }
                let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                bbuf |= w << ((32 - bcnt) as! u64);
                bcnt += 32;
                bpos = b4;
            } else {
                wma_refill_slow(src, bpos, bbuf, bcnt);
            }
        }
        var v4_sym: i32 = 0;
        if bcnt >= 14 {
            let p0: i64 = (bbuf >> 57) as! i64;
            guard p0 >= 0 && p0 < 128 else { return false; }
            let e0: u32 = WMA_PRO_VEC4_HUF_LUT[p0];
            if e0 == 0 {
                return false;
            }
            if (e0 & 0x80000000) == 0 {
                let sbits: i32 = ((e0 >> 24) & 0x7F) as! i32;
                guard sbits > 0 && sbits <= 7 else { return false; }
                v4_sym = (e0 & 0x00FFFFFF) as! i32;
                bbuf <<= (sbits as! u64);
                bcnt -= sbits;
            } else {
                bbuf <<= 7;
                bcnt -= 7;
                let off1: i64 = e0 & 0x7FFFFFFF;
                guard off1 >= 0 && off1 + 128 <= WMA_PRO_VEC4_HUF_LUT.len else { return false; }
                let p1: i64 = (bbuf >> 57) as! i64;
                guard p1 >= 0 && p1 < 128 else { return false; }
                let e1: u32 = WMA_PRO_VEC4_HUF_LUT[off1 + p1];
                guard e1 != 0 && (e1 & 0x80000000) == 0 else { return false; }
                let sbits: i32 = (((e1 >> 24) & 0x7F) as! i32) - 7;
                guard sbits > 0 && sbits <= 7 else { return false; }
                v4_sym = (e1 & 0x00FFFFFF) as! i32;
                bbuf <<= (sbits as! u64);
                bcnt -= sbits;
            }
        } else {
            r.byte_pos = bpos;
            r.bit_buf = bbuf;
            r.bit_count = bcnt;
            let sym4, ok_v4 = wma_read_huff(r, src, WMA_PRO_VEC4_HUF_LUT, 0);
            bpos = r.byte_pos;
            bbuf = r.bit_buf;
            bcnt = r.bit_count;
            guard ok_v4 else { return false; }
            v4_sym = sym4;
        }

        var vals: f32[4] = [0.0; 4];
        if v4_sym == 0 {
            for idx2 in 2 {
                let i: i64 = idx2 * 2;
                if bcnt < 24 {
                    let b4 = bpos + 4;
                    if bpos >= 0 && b4 >= bpos && b4 <= slen {
                        let ws = src[bpos..b4];
                        guard ws.len >= 4 else { return false; }
                        let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                        bbuf |= w << ((32 - bcnt) as! u64);
                        bcnt += 32;
                        bpos = b4;
                    } else {
                        wma_refill_slow(src, bpos, bbuf, bcnt);
                    }
                }
                var v2_sym: i32 = 0;
                if bcnt >= 14 {
                    let p0: i64 = (bbuf >> 57) as! i64;
                    guard p0 >= 0 && p0 < 128 else { return false; }
                    let e0: u32 = WMA_PRO_VEC2_HUF_LUT[p0];
                    if e0 == 0 {
                        return false;
                    }
                    if (e0 & 0x80000000) == 0 {
                        let sbits: i32 = ((e0 >> 24) & 0x7F) as! i32;
                        guard sbits > 0 && sbits <= 7 else { return false; }
                        v2_sym = (e0 & 0x00FFFFFF) as! i32;
                        bbuf <<= (sbits as! u64);
                        bcnt -= sbits;
                    } else {
                        bbuf <<= 7;
                        bcnt -= 7;
                        let off1: i64 = e0 & 0x7FFFFFFF;
                        guard off1 >= 0 && off1 + 128 <= WMA_PRO_VEC2_HUF_LUT.len else { return false; }
                        let p1: i64 = (bbuf >> 57) as! i64;
                        guard p1 >= 0 && p1 < 128 else { return false; }
                        let e1: u32 = WMA_PRO_VEC2_HUF_LUT[off1 + p1];
                        guard e1 != 0 && (e1 & 0x80000000) == 0 else { return false; }
                        let sbits: i32 = (((e1 >> 24) & 0x7F) as! i32) - 7;
                        guard sbits > 0 && sbits <= 7 else { return false; }
                        v2_sym = (e1 & 0x00FFFFFF) as! i32;
                        bbuf <<= (sbits as! u64);
                        bcnt -= sbits;
                    }
                } else {
                    r.byte_pos = bpos;
                    r.bit_buf = bbuf;
                    r.bit_count = bcnt;
                    let sym2, ok_v2 = wma_read_huff(r, src, WMA_PRO_VEC2_HUF_LUT, 0);
                    bpos = r.byte_pos;
                    bbuf = r.bit_buf;
                    bcnt = r.bit_count;
                    guard ok_v2 else { return false; }
                    v2_sym = sym2;
                }
                if v2_sym == 0 {
                    for sub in 2 {
                        if bcnt < 24 {
                            let b4 = bpos + 4;
                            if bpos >= 0 && b4 >= bpos && b4 <= slen {
                                let ws = src[bpos..b4];
                                guard ws.len >= 4 else { return false; }
                                let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                                bbuf |= w << ((32 - bcnt) as! u64);
                                bcnt += 32;
                                bpos = b4;
                            } else {
                                wma_refill_slow(src, bpos, bbuf, bcnt);
                            }
                        }
                        var s1: i32 = 0;
                        if bcnt >= 14 {
                            let p0: i64 = (bbuf >> 57) as! i64;
                            guard p0 >= 0 && p0 < 128 else { return false; }
                            let e0: u32 = WMA_PRO_VEC1_HUF_LUT[p0];
                            if e0 == 0 {
                                return false;
                            }
                            if (e0 & 0x80000000) == 0 {
                                let sbits: i32 = ((e0 >> 24) & 0x7F) as! i32;
                                guard sbits > 0 && sbits <= 7 else { return false; }
                                s1 = (e0 & 0x00FFFFFF) as! i32;
                                bbuf <<= (sbits as! u64);
                                bcnt -= sbits;
                            } else {
                                bbuf <<= 7;
                                bcnt -= 7;
                                let off1: i64 = e0 & 0x7FFFFFFF;
                                guard off1 >= 0 && off1 + 128 <= WMA_PRO_VEC1_HUF_LUT.len else { return false; }
                                let p1: i64 = (bbuf >> 57) as! i64;
                                guard p1 >= 0 && p1 < 128 else { return false; }
                                let e1: u32 = WMA_PRO_VEC1_HUF_LUT[off1 + p1];
                                guard e1 != 0 && (e1 & 0x80000000) == 0 else { return false; }
                                let sbits: i32 = (((e1 >> 24) & 0x7F) as! i32) - 7;
                                guard sbits > 0 && sbits <= 7 else { return false; }
                                s1 = (e1 & 0x00FFFFFF) as! i32;
                                bbuf <<= (sbits as! u64);
                                bcnt -= sbits;
                            }
                        } else {
                            r.byte_pos = bpos;
                            r.bit_buf = bbuf;
                            r.bit_count = bcnt;
                            let sym1, ok_v1 = wma_read_huff(r, src, WMA_PRO_VEC1_HUF_LUT, 0);
                            bpos = r.byte_pos;
                            bbuf = r.bit_buf;
                            bcnt = r.bit_count;
                            guard ok_v1 else { return false; }
                            s1 = sym1;
                        }
                        var v_u: u32 = s1 as! u32;
                        if v_u == 136 {
                            r.byte_pos = bpos;
                            r.bit_buf = bbuf;
                            r.bit_count = bcnt;
                            let lv, ok_lv = wma_pro_get_large_val(r, src);
                            bpos = r.byte_pos;
                            bbuf = r.bit_buf;
                            bcnt = r.bit_count;
                            guard ok_lv else { return false; }
                            v_u += lv;
                        }
                        vals[i + sub] = v_u;
                    }
                } else {
                    let s2: i64 = v2_sym - 1;
                    vals[i] = WMA_PRO_FVAL_TAB[(s2 >> 4) & 0xF];
                    vals[i + 1] = WMA_PRO_FVAL_TAB[s2 & 0xF];
                }
            }
        } else {
            let s4: i64 = v4_sym - 1;
            vals[0] = WMA_PRO_FVAL_TAB[(s4 >> 12) & 0xF];
            vals[1] = WMA_PRO_FVAL_TAB[(s4 >> 8) & 0xF];
            vals[2] = WMA_PRO_FVAL_TAB[(s4 >> 4) & 0xF];
            vals[3] = WMA_PRO_FVAL_TAB[s4 & 0xF];
        }

        if bcnt < 4 {
            wma_refill_slow(src, bpos, bbuf, bcnt);
        }
        guard cur_c >= 0 && cur_c + 4 <= sflen else { return false; }
        let c4 = coefs[cur_c..cur_c + 4];
        guard c4.len >= 4 else { return false; }
        if bcnt >= 4 {
            for i in 4 {
                let v = vals[i];
                if v != 0.0 {
                    let sbit = bbuf >> 63;
                    bbuf <<= 1;
                    bcnt -= 1;
                    c4[i] = if sbit != 0 { v } else { -v };
                    num_zeros = 0;
                } else {
                    c4[i] = 0.0;
                    num_zeros += 1;
                    if num_zeros > rl_thr {
                        rl_mode = true;
                    }
                }
            }
        } else {
            for i in 4 {
                let v = vals[i];
                if v != 0.0 {
                    if bcnt < 1 {
                        wma_refill_slow(src, bpos, bbuf, bcnt);
                        guard bcnt >= 1 else { return false; }
                    }
                    let sbit = bbuf >> 63;
                    bbuf <<= 1;
                    bcnt -= 1;
                    c4[i] = if sbit != 0 { v } else { -v };
                    num_zeros = 0;
                } else {
                    c4[i] = 0.0;
                    num_zeros += 1;
                    if num_zeros > rl_thr {
                        rl_mode = true;
                    }
                }
            }
        }
        cur_c += 4;
    }

    if cur_c < sflen {
        guard cur_c >= 0 else { return false; }
        let z_tail = coefs[cur_c..sflen];
        guard z_tail.len >= sflen - cur_c else { return false; }
        for z in z_tail.len {
            z_tail[z] = 0.0;
        }
        let huf_lut = if vlctab != 0 { WMA_PRO_COEF1_HUF_LUT[..] } else { WMA_PRO_COEF0_HUF_LUT[..] };
        let run_tbl = if vlctab != 0 { WMA_PRO_COEF1_RUN[..] } else { WMA_PRO_COEF0_RUN[..] };
        let lvl_tbl = if vlctab != 0 { WMA_PRO_COEF1_LEVEL[..] } else { WMA_PRO_COEF0_LEVEL[..] };
        guard huf_lut.len >= 128 else { return false; }
        let root_huf = huf_lut[0..128];
        guard root_huf.len >= 128 else { return false; }
        let coef_mask: i64 = sflen - 1;
        var off: i64 = cur_c;
        while off < sflen {
            if bcnt < 24 {
                let b4 = bpos + 4;
                if bpos >= 0 && b4 >= bpos && b4 <= slen {
                    let ws = src[bpos..b4];
                    guard ws.len >= 4 else { return false; }
                    let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                    bbuf |= w << ((32 - bcnt) as! u64);
                    bcnt += 32;
                    bpos = b4;
                } else {
                    wma_refill_slow(src, bpos, bbuf, bcnt);
                }
            }
            var code:      i32  = 0;
            var need_huff: bool = bcnt < 15;
            if !need_huff {
                let bbuf_s = bbuf;
                let bcnt_s = bcnt;
                let p0: i64 = (bbuf >> 57) as! i64;
                guard p0 >= 0 && p0 < 128 else { return false; }
                let e0: u32 = root_huf[p0];
                if e0 == 0 {
                    return false;
                }
                if (e0 & 0x80000000) == 0 {
                    let sbits: i32 = ((e0 >> 24) & 0x7F) as! i32;
                    guard sbits > 0 && sbits <= 7 else { return false; }
                    code = (e0 & 0x00FFFFFF) as! i32;
                    bbuf <<= (sbits as! u64);
                    bcnt -= sbits;
                } else {
                    bbuf <<= 7;
                    bcnt -= 7;
                    let off1: i64 = e0 & 0x7FFFFFFF;
                    guard off1 >= 0 && off1 + 128 <= huf_lut.len else { return false; }
                    let sub_huf = huf_lut[off1..off1 + 128];
                    let p1: i64 = (bbuf >> 57) as! i64;
                    guard sub_huf.len >= 128 && p1 >= 0 && p1 < 128 else { return false; }
                    let e1: u32 = sub_huf[p1];
                    if e1 == 0 {
                        return false;
                    }
                    if (e1 & 0x80000000) == 0 {
                        let sbits: i32 = (((e1 >> 24) & 0x7F) as! i32) - 7;
                        guard sbits > 0 && sbits <= 7 else { return false; }
                        code = (e1 & 0x00FFFFFF) as! i32;
                        bbuf <<= (sbits as! u64);
                        bcnt -= sbits;
                    } else {
                        bbuf = bbuf_s;
                        bcnt = bcnt_s;
                        need_huff = true;
                    }
                }
            }
            if need_huff {
                r.byte_pos = bpos;
                r.bit_buf = bbuf;
                r.bit_count = bcnt;
                let hc, ok_c = wma_read_huff(r, src, huf_lut, 0);
                bpos = r.byte_pos;
                bbuf = r.bit_buf;
                bcnt = r.bit_count;
                guard ok_c else { return false; }
                code = hc;
            }
            if code > 1 {
                guard code >= 0 && code < run_tbl.len && code < lvl_tbl.len else { return false; }
                let run_v: i64 = run_tbl[code];
                let lvl_v: f32 = lvl_tbl[code];
                off += run_v;
                if bcnt < 1 {
                    wma_refill_slow(src, bpos, bbuf, bcnt);
                    guard bcnt >= 1 else { return false; }
                }
                let sbit = bbuf >> 63;
                bbuf <<= 1;
                bcnt -= 1;
                let idx: i64 = off & coef_mask;
                guard idx >= 0 && idx < sflen else { return false; }
                coefs[idx] = if sbit != 0 { lvl_v } else { -lvl_v };
            } else if code == 1 {
                break;
            } else {
                r.byte_pos = bpos;
                r.bit_buf = bbuf;
                r.bit_count = bcnt;
                let lv, ok_lv = wma_pro_get_large_val(r, src);
                guard ok_lv else { return false; }
                let e0, ok_e0 = r.read_u32(src, 1);
                guard ok_e0 else { return false; }
                if e0 != 0 {
                    let e1, ok_e1 = r.read_u32(src, 1);
                    guard ok_e1 else { return false; }
                    if e1 != 0 {
                        let e2, ok_e2 = r.read_u32(src, 1);
                        guard ok_e2 && e2 == 0 else { return false; }
                        let er, ok_er = r.read_u32(src, dec.pro_esc_len);
                        guard ok_er else { return false; }
                        off += (er as i64) + 4;
                    } else {
                        let er, ok_er = r.read_u32(src, 2);
                        guard ok_er else { return false; }
                        off += (er as i64) + 1;
                    }
                }
                let sbit, ok_s = r.read_u32(src, 1);
                guard ok_s else { return false; }
                bpos = r.byte_pos;
                bbuf = r.bit_buf;
                bcnt = r.bit_count;
                let lv_f: f32 = lv;
                let idx:  i64 = off & coef_mask;
                guard idx >= 0 && idx < sflen else { return false; }
                coefs[idx] = if sbit != 0 { lv_f } else { -lv_f };
            }
            off += 1;
        }
        guard off <= sflen else { return false; }
    }
    return true;
}

fn wma_pro_decode_sf(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    for ci in dec.pro_channels_cur_sf {
        let c:        i64 = dec.pro_chan_idxs_cur_sf[ci];
        let old_slot: i64 = dec.pro_ch[c].scale_factor_idx;
        let new_slot: i64 = if old_slot == 0 { 1 } else { 0 };
        let new_base: i64 = new_slot * WMA_PRO_MAX_BANDS;
        let old_base: i64 = old_slot * WMA_PRO_MAX_BANDS;

        if dec.pro_ch[c].reuse_sf {
            let sf_off_base: i64 = (dec.pro_table_idx * 6 + dec.pro_ch[c].table_idx) * WMA_PRO_MAX_BANDS;
            for b in dec.pro_num_bands {
                let src_b: i64 = dec.pro_sf_offsets[sf_off_base + b];
                dec.pro_ch[c].saved_scale_factors[new_base + b] = dec.pro_ch[c].saved_scale_factors[old_base + src_b];
            }
        }

        var read_sf: bool = dec.pro_ch[c].cur_subframe == 0;
        if !read_sf {
            let b, ok_b = r.read_u32(src, 1);
            guard ok_b else { return false; }
            read_sf = b != 0;
        }
        if read_sf {
            if !dec.pro_ch[c].reuse_sf {
                let sstep, ok_st = r.read_u32(src, 2);
                guard ok_st else { return false; }
                dec.pro_ch[c].scale_factor_step = (sstep as! i32) + 1;
                var val: i32 = 45 / dec.pro_ch[c].scale_factor_step;
                for b in dec.pro_num_bands {
                    let sym, ok_s = wma_read_huff(r, src, WMA_PRO_SCALE_HUF_LUT, 0);
                    guard ok_s else { return false; }
                    val += sym - 60;
                    dec.pro_ch[c].saved_scale_factors[new_base + b] = val;
                }
            } else {
                var bi: i64 = 0;
                while bi < dec.pro_num_bands {
                    let sym, ok_s = wma_read_huff(r, src, WMA_PRO_SCALE_RL_HUF_LUT, 0);
                    guard ok_s else { return false; }
                    var skip_v: i64 = 0;
                    var val_i:  i32 = 0;
                    if sym == 0 {
                        let raw14, ok_r14 = r.read_u32(src, 14);
                        guard ok_r14 else { return false; }
                        val_i = ((raw14 >> 6) & 0xFF) as! i32;
                        let sbit: u32 = raw14 & 1;
                        if sbit == 0 {
                            val_i = -val_i;
                        }
                        skip_v = ((raw14 & 0x3F) >> 1);
                    } else if sym == 1 {
                        break;
                    } else {
                        skip_v = WMA_PRO_SCALE_RL_RUN[sym];
                        val_i = WMA_PRO_SCALE_RL_LEVEL[sym];
                        let sbit, ok_sb = r.read_u32(src, 1);
                        guard ok_sb else { return false; }
                        if sbit == 0 {
                            val_i = -val_i;
                        }
                    }
                    bi += skip_v;
                    guard bi < dec.pro_num_bands else { return false; }
                    dec.pro_ch[c].saved_scale_factors[new_base + bi] += val_i;
                    bi += 1;
                }
            }
            dec.pro_ch[c].scale_factor_idx = new_slot;
            dec.pro_ch[c].active_sf_slot = new_slot;
            dec.pro_ch[c].table_idx = dec.pro_table_idx;
            dec.pro_ch[c].reuse_sf = true;
        } else {
            dec.pro_ch[c].active_sf_slot = new_slot;
        }

        let act_base: i64 = dec.pro_ch[c].active_sf_slot * WMA_PRO_MAX_BANDS;
        var max_sf: i32 = dec.pro_ch[c].saved_scale_factors[act_base];
        for b in 1..dec.pro_num_bands {
            let sv: i32 = dec.pro_ch[c].saved_scale_factors[act_base + b];
            if sv > max_sf {
                max_sf = sv;
            }
        }
        dec.pro_ch[c].max_scale_factor = max_sf;
    }
    return true;
}

fn wma_pro_inv_ch_transform(dec: WmaDecoder&) {
    let nch_total: i64 = dec.channels;
    let sflen:     i64 = dec.pro_subframe_len;
    let sfb_off:   i64 = dec.pro_table_idx * WMA_PRO_MAX_BANDS;
    let nbands:    i64 = dec.pro_num_bands;
    guard sflen > 0 && nbands >= 0 && sfb_off >= 0 && sfb_off + nbands + 1 <= dec.pro_sfb_offsets.len else { return; }
    let sfb = dec.pro_sfb_offsets[sfb_off..sfb_off + nbands + 1];
    guard sfb.len >= nbands + 1 else { return; }

    for g in dec.pro_num_chgroups {
        let grp .= dec.pro_grp[g];
        if grp.transform {
            let nch: i64 = grp.num_channels;
            guard nch >= 1 && nch <= WMA_MAX_CHANNELS else { continue; }
            if nch == 2 {
                let c0: i64 = grp.ch_idx[0];
                let c1: i64 = grp.ch_idx[1];
                guard c0 >= 0 && c0 < WMA_MAX_CHANNELS && c1 >= 0 && c1 < WMA_MAX_CHANNELS else { continue; }
                let off0: i64 = dec.pro_ch[c0].coeffs_off;
                let off1: i64 = dec.pro_ch[c1].coeffs_off;
                guard off0 >= 0 && off0 + sflen <= dec.frame_out.len && off1 >= 0 && off1 + sflen <= dec.frame_out.len else { continue; }
                let ch0 = dec.frame_out[off0..off0 + sflen];
                let ch1 = dec.frame_out[off1..off1 + sflen];
                guard ch0.len >= sflen && ch1.len >= sflen else { continue; }
                let m00:    f32 = grp.decorr[0];
                let m01:    f32 = grp.decorr[1];
                let m10:    f32 = grp.decorr[2];
                let m11:    f32 = grp.decorr[3];
                let scale2: f32 = 181.0 / 128.0;
                for b in nbands {
                    let st: i64 = sfb[b];
                    var ed: i64 = sfb[b + 1];
                    if ed > sflen {
                        ed = sflen;
                    }
                    guard st >= 0 && st <= ed && ed <= sflen && b < WMA_PRO_MAX_BANDS else { continue; }
                    if grp.transform_band[b] == 1 {
                        for y in st..ed {
                            let v0: f32 = ch0[y];
                            let v1: f32 = ch1[y];
                            ch0[y] = v0 * m00 + v1 * m01;
                            ch1[y] = v0 * m10 + v1 * m11;
                        }
                    } else if nch_total == 2 {
                        for y in st..ed {
                            ch0[y] *= scale2;
                            ch1[y] *= scale2;
                        }
                    }
                }
            } else {
                var data: f32[WMA_MAX_CHANNELS] = [0.0; WMA_MAX_CHANNELS];
                for b in nbands {
                    let st: i64 = sfb[b];
                    var ed: i64 = sfb[b + 1];
                    if ed > sflen {
                        ed = sflen;
                    }
                    guard st >= 0 && st <= ed && ed <= sflen && b < WMA_PRO_MAX_BANDS else { continue; }
                    if grp.transform_band[b] == 1 {
                        for y in st..ed {
                            for k in nch {
                                let c: i64 = grp.ch_idx[k];
                                guard c >= 0 && c < WMA_MAX_CHANNELS else { return; }
                                let idx: i64 = dec.pro_ch[c].coeffs_off + y;
                                guard idx >= 0 && idx < dec.frame_out.len else { return; }
                                data[k] = dec.frame_out[idx];
                            }
                            var m_idx: i64 = 0;
                            for k in nch {
                                var sum: f32 = 0.0;
                                for p in nch {
                                    guard m_idx >= 0 && m_idx < grp.decorr.len else { return; }
                                    sum += data[p] * grp.decorr[m_idx];
                                    m_idx += 1;
                                }
                                let c:   i64 = grp.ch_idx[k];
                                let idx: i64 = dec.pro_ch[c].coeffs_off + y;
                                guard idx >= 0 && idx < dec.frame_out.len else { return; }
                                dec.frame_out[idx] = sum;
                            }
                        }
                    }
                }
            }
        }
    }
}

fn wma_pro_window(dec: WmaDecoder&) {
    let n_sf_ch: i64 = dec.pro_channels_cur_sf;
    guard n_sf_ch >= 0 && n_sf_ch <= WMA_MAX_CHANNELS else { return; }
    let sflen: i64 = dec.pro_subframe_len;
    let ch_idxs = dec.pro_chan_idxs_cur_sf[0..n_sf_ch];
    guard ch_idxs.len >= n_sf_ch else { return; }
    for ci in n_sf_ch {
        let c: i64 = ch_idxs[ci];
        guard c >= 0 && c < WMA_MAX_CHANNELS else { return; }
        let pch .= dec.pro_ch[c];
        var winlen: i64 = pch.prev_block_len;
        var start:  i64 = pch.coeffs_off - (winlen >> 1);
        if sflen < winlen {
            start += (winlen - sflen) >> 1;
            winlen = sflen;
        }
        let b_bits:  i64 = wma_log2_u64(winlen);
        let win_off: i64 = wma_pro_sine_win_offset(b_bits);
        let half_w:  i64 = winlen >> 1;
        let fo_mid:  i64 = start + half_w;
        let fo_end:  i64 = start + winlen;
        let sw_mid:  i64 = win_off + half_w;
        let sw_end:  i64 = win_off + winlen;
        guard half_w > 0 && winlen == half_w * 2 && start >= 0 && fo_mid >= start && fo_end >= fo_mid &&
              fo_end <= dec.frame_out.len && win_off >= 0 && sw_mid >= win_off && sw_end >= sw_mid &&
              sw_end <= dec.sine_wins.len else {
            return;
        }
        let fo_l = dec.frame_out[start..fo_mid];
        let fo_r = dec.frame_out[fo_mid..fo_end];
        let sw_l = dec.sine_wins[win_off..sw_mid];
        let sw_r = dec.sine_wins[sw_mid..sw_end];
        guard fo_l.len >= half_w && fo_r.len >= half_w && sw_l.len >= half_w && sw_r.len >= half_w else { return; }
        for k in half_w {
            let j: i64 = half_w - 1 - k;
            guard j >= 0 && j < half_w else { break; }
            let s0: f32 = fo_l[k];
            let s1: f32 = fo_r[j];
            let wi: f32 = sw_l[k];
            let wj: f32 = sw_r[j];
            fo_l[k] = s0 * wj - s1 * wi;
            fo_r[j] = s0 * wi + s1 * wj;
        }
        pch.prev_block_len = sflen;
    }
}

fn wma_pro_decode_subframe(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    let nch: i64 = dec.channels;
    let spf: i64 = dec.pro_samples_per_frame;
    guard nch >= 1 && nch <= WMA_MAX_CHANNELS && spf > 0 && spf <= WMA_MAX_FRAME_OUT_LEN else { return false; }
    var offset:         i64  = spf;
    var sflen:          i64  = spf;
    var total_samples:  i64  = spf * nch;
    var transmit_coefs: bool = false;

    for c in nch {
        let pch .= dec.pro_ch[c];
        pch.grouped = false;
        if offset > pch.decoded_samples {
            offset = pch.decoded_samples;
            let csf: i64 = pch.cur_subframe;
            guard csf >= 0 && csf < WMA_PRO_MAX_SUBFRAMES else { return false; }
            sflen = pch.subframe_len[csf];
        }
    }

    var n_sf_ch: i64 = 0;
    for c in nch {
        let pch .= dec.pro_ch[c];
        let csf: i64 = pch.cur_subframe;
        total_samples -= pch.decoded_samples;
        if offset == pch.decoded_samples && csf >= 0 && csf < pch.num_subframes && csf < WMA_PRO_MAX_SUBFRAMES && sflen == pch.subframe_len[csf] {
            total_samples -= sflen;
            pch.decoded_samples += sflen;
            guard n_sf_ch < WMA_MAX_CHANNELS else { return false; }
            dec.pro_chan_idxs_cur_sf[n_sf_ch] = c as! u8;
            n_sf_ch += 1;
        }
    }
    dec.pro_channels_cur_sf = n_sf_ch;
    if total_samples == 0 {
        dec.pro_parsed_all_sf = true;
    }

    guard sflen > 0 && sflen <= spf else { return false; }
    let tidx: i64 = wma_log2_u64(spf / sflen);
    guard tidx >= 0 && tidx < 6 else { return false; }
    dec.pro_table_idx = tidx;
    let nbands: i64 = dec.pro_num_sfb[tidx];
    dec.pro_num_bands = nbands;
    let cur_subwoofer_cutoff: i64 = dec.pro_subwoofer_cutoffs[tidx];

    let ch_idxs = dec.pro_chan_idxs_cur_sf[0..n_sf_ch];
    guard ch_idxs.len >= n_sf_ch else { return false; }
    offset += spf >> 1;
    for ci in n_sf_ch {
        let c: i64 = ch_idxs[ci];
        guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
        dec.pro_ch[c].coeffs_off = c * WMA_MAX_FRAME_OUT_LEN * 2 + offset;
    }

    dec.pro_subframe_len = sflen;
    dec.pro_esc_len = (wma_log2_u64(sflen - 1) + 1) as! i32;

    let ext_h, ok_eh = r.read_u32(src, 1);
    guard ok_eh else { return false; }
    if ext_h != 0 {
        let nf2, ok_nf2 = r.read_u32(src, 2);
        guard ok_nf2 else { return false; }
        var n_fill: i64 = nf2;
        if n_fill == 0 {
            let lbits, ok_lb = r.read_u32(src, 4);
            guard ok_lb else { return false; }
            var add: u32 = 0;
            if lbits > 0 {
                let raw_a, ok_ra = r.read_u32(src, lbits as! i32);
                guard ok_ra else { return false; }
                add = raw_a;
            }
            n_fill = (add as i64) + 1;
        }
        guard n_fill <= r.bits_remaining(src) else { return false; }
        while n_fill > 32 {
            let _, _ = r.read_u32(src, 32);
            n_fill -= 32;
        }
        if n_fill > 0 {
            let _, _ = r.read_u32(src, n_fill as! i32);
        }
    }

    let rbit, ok_rb = r.read_u32(src, 1);
    guard ok_rb && rbit == 0 else { return false; }

    guard wma_pro_decode_ch_transform(dec, r, src) else { return false; }

    for ci in n_sf_ch {
        let c: i64 = ch_idxs[ci];
        guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
        let tc, ok_tc = r.read_u32(src, 1);
        guard ok_tc else { return false; }
        dec.pro_ch[c].transmit_coefs = tc != 0;
        if tc != 0 {
            transmit_coefs = true;
        }
    }

    if transmit_coefs {
        let tnv, ok_tnv = r.read_u32(src, 1);
        guard ok_tnv else { return false; }
        dec.pro_transmit_num_vec = tnv != 0;
        if dec.pro_transmit_num_vec {
            let nb: i32 = (wma_log2_u64((sflen + 3) / 4) + 1) as! i32;
            for ci in n_sf_ch {
                let c: i64 = ch_idxs[ci];
                guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
                let raw_nv, ok_nv = r.read_u32(src, nb);
                guard ok_nv else { return false; }
                let nvec: i64 = (raw_nv as i64) << 2;
                guard nvec <= sflen else { return false; }
                dec.pro_ch[c].num_vec_coeffs = nvec;
            }
        } else {
            for ci in n_sf_ch {
                let c: i64 = ch_idxs[ci];
                guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
                dec.pro_ch[c].num_vec_coeffs = sflen;
            }
        }

        let step_s, ok_st = r.read_i32_signed(src, 6);
        guard ok_st else { return false; }
        var qstep: i32 = ((90 * dec.pro_bits_per_sample) >> 4) as! i32;
        qstep += step_s;
        if step_s == -32 || step_s == 31 {
            let sign: i32 = if step_s == 31 { 0 } else { -1 };
            var quant: i32 = 0;
            var es:    u32 = 31;
            while r.bits_remaining(src) >= 5 {
                let raw5, ok_r5 = r.read_u32(src, 5);
                guard ok_r5 else { return false; }
                es = raw5;
                if es != 31 {
                    break;
                }
                quant += 31;
            }
            let tot_q: i32 = quant + (es as! i32);
            qstep += (tot_q ^ sign) - sign;
        }

        if n_sf_ch == 1 {
            guard n_sf_ch > 0 else { return false; }
            let c0: i64 = ch_idxs[0];
            guard c0 >= 0 && c0 < WMA_MAX_CHANNELS else { return false; }
            dec.pro_ch[c0].quant_step = qstep;
        } else {
            let mod_len, ok_ml = r.read_u32(src, 3);
            guard ok_ml else { return false; }
            for ci in n_sf_ch {
                let c: i64 = ch_idxs[ci];
                guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
                dec.pro_ch[c].quant_step = qstep;
                let has_mod, ok_hm = r.read_u32(src, 1);
                guard ok_hm else { return false; }
                if has_mod != 0 {
                    if mod_len != 0 {
                        let mv, ok_mv = r.read_u32(src, mod_len as! i32);
                        guard ok_mv else { return false; }
                        dec.pro_ch[c].quant_step += (mv as! i32) + 1;
                    } else {
                        dec.pro_ch[c].quant_step += 1;
                    }
                }
            }
        }

        guard wma_pro_decode_sf(dec, r, src) else { return false; }
    }

    for ci in n_sf_ch {
        let c: i64 = ch_idxs[ci];
        guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
        let coff: i64 = dec.pro_ch[c].coeffs_off;
        if dec.pro_ch[c].transmit_coefs && r.bits_remaining(src) > 0 {
            guard wma_pro_decode_coeffs(dec, r, src, c) else { return false; }
        } else {
            let cend: i64 = coff + sflen;
            guard coff >= 0 && cend >= coff && cend <= dec.frame_out.len else { return false; }
            let fo_z = dec.frame_out[coff..cend];
            guard fo_z.len >= sflen else { return false; }
            for z in sflen {
                fo_z[z] = 0.0;
            }
        }
    }

    if transmit_coefs {
        wma_pro_inv_ch_transform(dec);
        let imdct_n: i64 = sflen * 2;
        if !(dec.imdct_cur.packed_v1 && imdct_n >= 128 && imdct_n <= 4096) && dec.imdct_cur.n != imdct_n {
            wma_init_imdct_tables(dec.imdct_cur, imdct_n);
        }
        let scale_pro: f32 = (-1.0 / (sflen / 2)) / ((1 << (dec.pro_bits_per_sample - 1)) as f64) as f32;
        let sfb_base:  i64 = tidx * WMA_PRO_MAX_BANDS;
        let sfb_n:     i64 = nbands + 1;
        let sfb_end:   i64 = sfb_base + sfb_n;
        let h_off:     i64 = sflen >> 1;
        let h_end:     i64 = h_off + sflen;
        guard sflen > 0 && sflen <= WMA_MAX_FRAME_OUT_LEN && imdct_n <= WMA_IMDCT_MAX_N &&
              nbands >= 0 && sfb_base >= 0 && sfb_end >= sfb_base && sfb_end <= dec.pro_sfb_offsets.len &&
              h_off >= 0 && h_end >= h_off && h_end <= dec.imdct_out.len else {
            return false;
        }
        let sfb = dec.pro_sfb_offsets[sfb_base..sfb_end];
        let tmp_s = dec.pro_tmp[0..sflen];
        let io_h = dec.imdct_out[h_off..h_end];
        let io_w = dec.imdct_out[0..imdct_n];
        guard sfb.len >= sfb_n && tmp_s.len >= sflen && io_h.len >= sflen && io_w.len >= imdct_n else { return false; }

        for ci in n_sf_ch {
            let c: i64 = ch_idxs[ci];
            guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
            let pch .= dec.pro_ch[c];
            let coff:    i64 = pch.coeffs_off;
            let cend:    i64 = coff + sflen;
            let sf_base: i64 = pch.active_sf_slot * WMA_PRO_MAX_BANDS;
            let sf_end:  i64 = sf_base + nbands;
            guard coff >= 0 && cend >= coff && cend <= dec.frame_out.len &&
                  sf_base >= 0 && sf_end >= sf_base && sf_end <= pch.saved_scale_factors.len else {
                return false;
            }
            let fo_ch = dec.frame_out[coff..cend];
            let sf_s = pch.saved_scale_factors[sf_base..sf_end];
            guard fo_ch.len >= sflen && sf_s.len >= nbands else { return false; }
            let qstep_c: i64 = pch.quant_step;
            let max_sf:  i64 = pch.max_scale_factor;
            let sf_step: i64 = pch.scale_factor_step;

            for b in nbands {
                let b1: i64 = b + 1;
                guard b1 < sfb_n else { break; }
                let st: i64 = sfb[b];
                var ed: i64 = sfb[b1];
                if ed > sflen {
                    ed = sflen;
                }
                guard st >= 0 && st <= ed && ed <= sflen else { return false; }
                let sf_val: i64 = sf_s[b];
                let exp_v:  i64 = qstep_c - (max_sf - sf_val) * sf_step;
                let quant: f32 = if exp_v >= -128 && exp_v <= 127 {
                    WMA_PRO_POW10_LUT[exp_v + 128]
                } else {
                    wma_pow10_f64(exp_v / 20.0) as f32
                };
                for i in st..ed {
                    tmp_s[i] = fo_ch[i] * quant;
                }
            }
            if c == dec.pro_lfe_channel {
                let cut: i64 = if cur_subwoofer_cutoff >= 0 && cur_subwoofer_cutoff <= sflen { cur_subwoofer_cutoff } else { 0 };
                for i in cut..sflen {
                    tmp_s[i] = 0.0;
                }
            }

            wma_imdct_full(dec.imdct_cur, imdct_n, tmp_s, io_w, dec.imdct_re[..], dec.imdct_im[..], scale_pro);
            fo_ch.copy_from(io_h);
        }
    }

    wma_pro_window(dec);

    for ci in n_sf_ch {
        let c: i64 = ch_idxs[ci];
        guard c >= 0 && c < WMA_MAX_CHANNELS else { return false; }
        let pch .= dec.pro_ch[c];
        guard pch.cur_subframe < pch.num_subframes else { return false; }
        pch.cur_subframe += 1;
    }
    return true;
}

fn wma_pro_copy_bits_append(dst: u8[:], bit_len: i64&, src_r: BitReader&, src: const u8[:], nbits: i64) -> bool {
    guard nbits >= 0 && bit_len + nbits <= (dst.len - 8) * 8 else { return false; }
    var cur_bit: i64 = bit_len;
    var rem:     i64 = nbits;
    while rem >= 8 {
        let bv, ok_b = src_r.read_u32(src, 8);
        guard ok_b else { return false; }
        let byte_i:  i64 = cur_bit >> 3;
        let bit_off: i32 = (cur_bit & 7) as! i32;
        if bit_off == 0 {
            dst[byte_i] = bv as! u8;
        } else {
            dst[byte_i] = dst[byte_i] | ((bv >> (bit_off as! u32)) as! u8);
            dst[byte_i + 1] = ((bv << ((8 - bit_off) as! u32)) as! u8);
        }
        cur_bit += 8;
        rem -= 8;
    }
    if rem > 0 {
        let bv, ok_b = src_r.read_u32(src, rem as! i32);
        guard ok_b else { return false; }
        for k in rem {
            let bit_val: u8  = ((bv >> ((rem - 1 - k) as! u32)) & 1) as! u8;
            let byte_i:  i64 = cur_bit >> 3;
            let bpos:    i32 = 7 - ((cur_bit & 7) as! i32);
            if (cur_bit & 7) == 0 {
                dst[byte_i] = bit_val << (bpos as! u32);
            } else {
                dst[byte_i] = dst[byte_i] | (bit_val << (bpos as! u32));
            }
            cur_bit += 1;
        }
    }
    bit_len = cur_bit;
    let tail_byte: i64 = (cur_bit + 7) >> 3;
    for p_idx in 8 {
        if tail_byte + p_idx < dst.len {
            dst[tail_byte + p_idx] = 0;
        }
    }
    return true;
}

fn wma_pro_write_interleaved(dec: const WmaDecoder&, start_s: i64, cnt_s: i64, out_f32: f32[:], out_frame_off: i64) -> i64 {
    let nch:    i64 = dec.channels;
    let out_ch: i64 = if dec.downmix_stereo && nch > 2 { 2 } else { nch };
    if out_frame_off + cnt_s * out_ch > out_f32.len {
        return -1;
    }
    if out_ch == 2 && nch > 2 {
        let s0707: f32 = 0.70710678;
        for s in cnt_s {
            let src_i: i64 = start_s + s;
            let fl:    f32 = dec.frame_out[src_i];
            let fr:    f32 = dec.frame_out[WMA_MAX_FRAME_OUT_LEN * 2 + src_i];
            var fc: f32 = 0.0;
            var bl: f32 = 0.0;
            var br: f32 = 0.0;
            if nch >= 3 {
                fc = dec.frame_out[2 * WMA_MAX_FRAME_OUT_LEN * 2 + src_i];
            }
            if nch >= 6 {
                bl = dec.frame_out[4 * WMA_MAX_FRAME_OUT_LEN * 2 + src_i];
                br = dec.frame_out[5 * WMA_MAX_FRAME_OUT_LEN * 2 + src_i];
            }
            out_f32[out_frame_off + s * 2] = fl + s0707 * fc + s0707 * bl;
            out_f32[out_frame_off + s * 2 + 1] = fr + s0707 * fc + s0707 * br;
        }
    } else {
        for s in cnt_s {
            let src_i:    i64 = start_s + s;
            let dst_base: i64 = out_frame_off + s * nch;
            for c in nch {
                out_f32[dst_base + c] = dec.frame_out[c * WMA_MAX_FRAME_OUT_LEN * 2 + src_i];
            }
        }
    }
    return cnt_s;
}

fn wma_init_frame_reader(data: const u8[:], bit_off: i64, num_saved_bits: i64) -> const u8[:], BitReader, i64, bool {
    let buf_bytes:  i64 = (num_saved_bits + 7) >> 3;
    let skip_bytes: i64 = bit_off >> 3;
    guard skip_bytes >= 0 && skip_bytes <= buf_bytes else {
        return data[0..0], BitReader {}, 0, false;
    }
    let src: const u8[:] = data[skip_bytes..buf_bytes + 8];
    var r: BitReader = BitReader {};
    let rem_b: i32 = (bit_off & 7) as! i32;
    if rem_b > 0 {
        let _, ok_sk = r.read_u32(src, rem_b);
        guard ok_sk else { return src, r, 0, false; }
    }
    return src, r, skip_bytes * 8, true;
}

fn wma_pro_decode_frame(dec: WmaDecoder&, out_f32: f32[:], out_frame_off: i64, written_frames: i64&) -> i32 {
    let nch: i64 = dec.channels;
    let spf: i64 = dec.pro_samples_per_frame;
    let src, r_in, base_bits, ok_fr = wma_init_frame_reader(dec.pro_frame_data[..], dec.pro_frame_offset, dec.pro_num_saved_bits);
    guard ok_fr else { return -1; }
    var r: BitReader = r_in;
    let max_bits: i64 = dec.pro_num_saved_bits;

    if dec.pro_len_prefix {
        let _fl, ok_fl = r.read_u32(src, dec.pro_log2_frame_size);
        guard ok_fl else { return -1; }
    }
    guard wma_pro_decode_tilehdr(dec, r, src) else { return -1; }

    if nch > 1 {
        let pp, ok_pp = r.read_u32(src, 1);
        guard ok_pp else { return -1; }
        if pp != 0 {
            let pp2, ok_pp2 = r.read_u32(src, 1);
            guard ok_pp2 else { return -1; }
            if pp2 != 0 {
                for _i in nch * nch {
                    let _, ok_m = r.read_u32(src, 4);
                    guard ok_m else { return -1; }
                }
            }
        }
    }

    if dec.pro_drc {
        let _dg, ok_dg = r.read_u32(src, 8);
        guard ok_dg else { return -1; }
    }

    dec.pro_trim_start = 0;
    dec.pro_trim_end = 0;
    let has_trim, ok_tr = r.read_u32(src, 1);
    guard ok_tr else { return -1; }
    if has_trim != 0 {
        let tbits: i32 = wma_log2_u64(spf * 2) as! i32;
        let ts_on, ok_t1 = r.read_u32(src, 1);
        guard ok_t1 else { return -1; }
        if ts_on != 0 {
            let ts, ok_ts = r.read_u32(src, tbits);
            guard ok_ts else { return -1; }
            dec.pro_trim_start = ts;
        }
        let te_on, ok_t2 = r.read_u32(src, 1);
        guard ok_t2 else { return -1; }
        if te_on != 0 {
            let te, ok_te = r.read_u32(src, tbits);
            guard ok_te else { return -1; }
            dec.pro_trim_end = te;
        }
    }

    dec.pro_parsed_all_sf = false;
    for c in nch {
        dec.pro_ch[c].decoded_samples = 0;
        dec.pro_ch[c].cur_subframe = 0;
        dec.pro_ch[c].reuse_sf = false;
    }

    while !dec.pro_parsed_all_sf {
        guard wma_pro_decode_subframe(dec, r, src) else { return -1; }
    }

    if dec.pro_skip_frame {
        dec.pro_skip_frame = false;
    } else {
        var st_s:  i64 = 0;
        var cnt_s: i64 = spf;
        if dec.pro_trim_start > 0 && dec.pro_trim_start < cnt_s {
            st_s = dec.pro_trim_start;
            cnt_s -= dec.pro_trim_start;
        } else if dec.pro_trim_start >= cnt_s {
            cnt_s = 0;
        }
        if dec.pro_trim_end > 0 && dec.pro_trim_end < cnt_s {
            cnt_s -= dec.pro_trim_end;
        } else if dec.pro_trim_end >= cnt_s {
            cnt_s = 0;
        }
        if cnt_s > 0 {
            let w: i64 = wma_pro_write_interleaved(dec, st_s, cnt_s, out_f32, out_frame_off);
            guard w >= 0 else { return -2; }
            written_frames += w;
        }
    }

    for c in nch {
        let cbase:    i64 = c * WMA_MAX_FRAME_OUT_LEN * 2;
        let half_spf: i64 = spf >> 1;
        for i in half_spf {
            dec.frame_out[cbase + i] = dec.frame_out[cbase + spf + i];
        }
    }

    if !dec.pro_len_prefix {
        while (base_bits + (src.len * 8) - r.bits_remaining(src)) < max_bits {
            let b, ok_b = r.read_u32(src, 1);
            guard ok_b else { break; }
            if b != 0 {
                break;
            }
        }
    }
    let after_pad: i64 = base_bits + (src.len * 8) - r.bits_remaining(src);
    var more: i32 = 0;
    if after_pad < max_bits {
        let mb, ok_mb = r.read_u32(src, 1);
        if ok_mb && mb != 0 {
            more = 1;
        }
    }
    dec.pro_frame_offset = base_bits + (src.len * 8) - r.bits_remaining(src);
    return more;
}

fn wma_ll_init(dec: WmaDecoder&, codec_data: const u8[:]) -> CodecError {
    guard codec_data.len >= 18 else { return CodecError.InvalidHeader; }
    dec.kind = WmaCodecKind.Lossless;
    dec.pro_bits_per_sample = codec_read_le_u16(codec_data, 0);
    guard dec.pro_bits_per_sample == 16 || dec.pro_bits_per_sample == 24 else {
        return CodecError.UnsupportedBitDepth;
    }
    let ch_mask: u32 = codec_read_le_u32(codec_data, 2);
    dec.decode_flags = codec_read_le_u16(codec_data, 14);
    var nb_ch: i64 = 0;
    if ch_mask != 0 {
        for b in 32 {
            if ((ch_mask >> (b as! u32)) & 1) != 0 {
                nb_ch += 1;
            }
        }
    } else {
        nb_ch = dec.channels;
    }
    guard nb_ch > 0 && nb_ch <= WMA_MAX_CHANNELS && nb_ch <= dec.channels else {
        return CodecError.UnsupportedChannelLayout;
    }
    dec.channels = nb_ch as! u16;

    dec.pro_lfe_channel = -1;
    if (ch_mask & 8) != 0 {
        for bit_i in 4 {
            if ((ch_mask >> (bit_i as! u32)) & 1) != 0 {
                dec.pro_lfe_channel += 1;
            }
        }
    }

    dec.pro_log2_frame_size = (wma_log2_u64(dec.block_align) + 4) as! i32;
    guard dec.pro_log2_frame_size <= 25 else { return CodecError.InvalidHeader; }
    dec.pro_len_prefix = (dec.decode_flags & 0x40) != 0;
    let fbits: i64 = wma_frame_len_bits(dec.sample_rate, 3, dec.decode_flags);
    dec.frame_len_bits = fbits;
    dec.pro_samples_per_frame = 1 << fbits;
    dec.frame_len = dec.pro_samples_per_frame;
    guard dec.pro_samples_per_frame <= WMA_LL_MAX_BLOCK_SIZE else {
        return CodecError.UnsupportedBlockSize;
    }

    let log2_max_sf: i64 = (dec.decode_flags & 0x38) >> 3;
    dec.pro_max_subframes = 1 << log2_max_sf;
    guard dec.pro_max_subframes <= WMA_PRO_MAX_SUBFRAMES else { return CodecError.UnsupportedBlockSize; }
    dec.pro_subframe_len_bits = (wma_log2_u64(log2_max_sf) + 1) as! i32;
    dec.pro_min_sf_samples = dec.pro_samples_per_frame / dec.pro_max_subframes;
    dec.pro_drc = (dec.decode_flags & 0x80) != 0;
    dec.ll_bv3_rtm = (dec.decode_flags & 0x100) != 0;

    dec.flush();
    return CodecError.None;
}

fn wma_ll_decode_sf_len(dec: WmaDecoder&, r: BitReader&, src: const u8[:], offset: i64) -> i64 {
    if offset == dec.pro_samples_per_frame - dec.pro_min_sf_samples {
        return dec.pro_min_sf_samples;
    }
    let lbits: i32 = (wma_log2_u64(dec.pro_max_subframes - 1) + 1) as! i32;
    let ratio, ok = r.read_u32(src, lbits);
    guard ok else { return -1; }
    let sflen: i64 = dec.pro_min_sf_samples * ((ratio as i64) + 1);
    guard sflen >= dec.pro_min_sf_samples && sflen <= dec.pro_samples_per_frame else { return -1; }
    return sflen;
}

fn wma_ll_decode_tilehdr(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    let nch: i64 = dec.channels;
    var num_samples: i64[WMA_MAX_CHANNELS] = [0; WMA_MAX_CHANNELS];
    var contains_sf: u8[WMA_MAX_CHANNELS]  = [0; WMA_MAX_CHANNELS];
    var ch_cur_sf:   i64                   = nch;
    let tile_aligned, ok_f = r.read_u32(src, 1);
    guard ok_f else { return false; }
    var fixed_layout: bool = dec.pro_max_subframes == 1 || tile_aligned != 0;
    var min_len:      i64  = 0;

    for c in nch {
        dec.pro_ch[c].num_subframes = 0;
    }
    while min_len < dec.pro_samples_per_frame {
        for c in nch {
            if num_samples[c] == min_len {
                if fixed_layout || ch_cur_sf == 1 || min_len == dec.pro_samples_per_frame - dec.pro_min_sf_samples {
                    contains_sf[c] = 1;
                } else {
                    let b, ok_b = r.read_u32(src, 1);
                    guard ok_b else { return false; }
                    contains_sf[c] = b as! u8;
                }
            } else {
                contains_sf[c] = 0;
            }
        }
        let sflen: i64 = wma_ll_decode_sf_len(dec, r, src, min_len);
        guard sflen > 0 else { return false; }
        min_len += sflen;
        for c in nch {
            if contains_sf[c] != 0 {
                let nsf: i64 = dec.pro_ch[c].num_subframes;
                guard nsf < WMA_PRO_MAX_SUBFRAMES else { return false; }
                dec.pro_ch[c].subframe_len[nsf] = sflen as! u16;
                num_samples[c] += sflen;
                dec.pro_ch[c].num_subframes = nsf + 1;
                guard num_samples[c] <= dec.pro_samples_per_frame else { return false; }
            } else if num_samples[c] <= min_len {
                if num_samples[c] < min_len {
                    ch_cur_sf = 0;
                    min_len = num_samples[c];
                }
                ch_cur_sf += 1;
            }
        }
    }
    return true;
}

fn wma_ll_clear_buffers(dec: WmaDecoder&) {
    for i in dec.ll_ac_coeffs.len {
        dec.ll_ac_coeffs[i] = 0;
    }
    for i in dec.ll_ac_prevvalues.len {
        dec.ll_ac_prevvalues[i] = 0;
    }
    for i in dec.ll_mclms_coeffs.len {
        dec.ll_mclms_coeffs[i] = 0;
    }
    for i in dec.ll_mclms_coeffs_cur.len {
        dec.ll_mclms_coeffs_cur[i] = 0;
    }
    for i in dec.ll_mclms_prev.len {
        dec.ll_mclms_prev[i] = 0;
    }
    for i in dec.ll_mclms_updates.len {
        dec.ll_mclms_updates[i] = 0;
    }
    let nch: i64 = dec.channels;
    for ch in nch {
        for lms in dec.ll_cdlms_ttl[ch] {
            let f_idx: i64 = ch * WMA_LL_MAX_CDLMS + lms;
            for j in dec.ll_cdlms[f_idx].coefs.len {
                dec.ll_cdlms[f_idx].coefs[j] = 0;
            }
            for j in dec.ll_cdlms[f_idx].lms_prevvalues.len {
                dec.ll_cdlms[f_idx].lms_prevvalues[j] = 0;
            }
            for j in dec.ll_cdlms[f_idx].lms_updates.len {
                dec.ll_cdlms[f_idx].lms_updates[j] = 0;
            }
        }
        dec.ll_ave_sum[ch] = 0;
    }
}

fn wma_ll_reset_codec(dec: WmaDecoder&) {
    let nch: i64 = dec.channels;
    dec.ll_mclms_recent = dec.ll_mclms_order * nch;
    for ch in nch {
        for lms in dec.ll_cdlms_ttl[ch] {
            let f_idx: i64 = ch * WMA_LL_MAX_CDLMS + lms;
            dec.ll_cdlms[f_idx].recent = dec.ll_cdlms[f_idx].order;
        }
        dec.ll_transient_cnt[ch] = dec.pro_samples_per_frame;
        dec.ll_transient[ch] = 1;
        dec.ll_transient_pos[ch] = 0;
    }
}

fn wma_ll_decode_ac_filter(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    let ord, ok_o = r.read_u32(src, 4);
    let sc, ok_s = r.read_u32(src, 4);
    guard ok_o && ok_s else { return false; }
    dec.ll_ac_order = ord + 1;
    dec.ll_ac_scaling = sc;
    let sc_bits: i32 = sc as! i32;
    for i in dec.ll_ac_order {
        let v, ok_v = r.read_u32(src, sc_bits);
        guard ok_v else { return false; }
        dec.ll_ac_coeffs[i] = ((v + 1) as! u16) as! i16;
    }
    return true;
}

fn wma_ll_decode_mclms(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    let ord, ok_o = r.read_u32(src, 4);
    let sc, ok_s = r.read_u32(src, 4);
    let send, ok_sd = r.read_u32(src, 1);
    guard ok_o && ok_s && ok_sd else { return false; }
    dec.ll_mclms_order = (ord + 1) * 2;
    dec.ll_mclms_scaling = sc;
    if send != 0 {
        var cbits: i64 = wma_log2_u64(dec.ll_mclms_scaling + 1);
        if (1 << cbits) < dec.ll_mclms_scaling + 1 {
            cbits += 1;
        }
        let scb, ok_scb = r.read_u32(src, cbits as! i32);
        guard ok_scb else { return false; }
        let send_bits: i32 = (scb as! i32) + 2;
        guard send_bits >= 2 && send_bits <= 16 else { return false; }
        let nch: i64 = dec.channels;
        let tot: i64 = dec.ll_mclms_order * nch * nch;
        for i in tot {
            let cv, ok_cv = r.read_u32(src, send_bits);
            guard ok_cv else { return false; }
            dec.ll_mclms_coeffs[i] = cv as! i16;
        }
        for i in nch {
            for c in i {
                let cv, ok_cv = r.read_u32(src, send_bits);
                guard ok_cv else { return false; }
                dec.ll_mclms_coeffs_cur[i * nch + c] = cv as! i16;
            }
        }
    }
    return true;
}

fn wma_ll_decode_cdlms(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> bool {
    var ok_done: bool = false;
    defer if !ok_done {
        dec.ll_cdlms[0].order = 0;
    }
    let send_coef, ok_sc = r.read_u32(src, 1);
    guard ok_sc else { return false; }
    let nch: i64 = dec.channels;
    for c in nch {
        let ttl_u, ok_ttl = r.read_u32(src, 3);
        guard ok_ttl else { return false; }
        let ttl: i64 = ttl_u + 1;
        dec.ll_cdlms_ttl[c] = ttl;
        for i in ttl {
            let f_idx: i64 = c * WMA_LL_MAX_CDLMS + i;
            let ord_u, ok_o = r.read_u32(src, 7);
            guard ok_o else { return false; }
            let ord: i64 = (ord_u + 1) * 8;
            guard ord <= WMA_LL_MAX_ORDER else { return false; }
            dec.ll_cdlms[f_idx].order = ord;
        }
        for i in ttl {
            let f_idx: i64 = c * WMA_LL_MAX_CDLMS + i;
            let sc, ok_s = r.read_u32(src, 4);
            guard ok_s else { return false; }
            dec.ll_cdlms[f_idx].scaling = sc;
        }
        if send_coef != 0 {
            for i in ttl {
                let f_idx: i64 = c * WMA_LL_MAX_CDLMS + i;
                var cbits: i64 = wma_log2_u64(dec.ll_cdlms[f_idx].order);
                if (1 << cbits) < dec.ll_cdlms[f_idx].order {
                    cbits += 1;
                }
                let ce_u, ok_ce = r.read_u32(src, cbits as! i32);
                guard ok_ce else { return false; }
                dec.ll_cdlms[f_idx].coefsend = ce_u + 1;

                var sbits: i64 = wma_log2_u64(dec.ll_cdlms[f_idx].scaling + 1);
                if (1 << sbits) < dec.ll_cdlms[f_idx].scaling + 1 {
                    sbits += 1;
                }
                let be_u, ok_be = r.read_u32(src, sbits as! i32);
                guard ok_be else { return false; }
                let bend: i32 = (be_u as! i32) + 2;
                guard bend >= 2 && bend <= 32 else { return false; }
                dec.ll_cdlms[f_idx].bitsend = bend;
                let shift_l: i32 = 32 - bend;
                let shift_r: i32 = (32 - dec.ll_cdlms[f_idx].scaling - 2) as! i32;
                let ce:      i64 = dec.ll_cdlms[f_idx].coefsend;
                guard ce <= dec.ll_cdlms[f_idx].order else { return false; }
                for j in ce {
                    let raw, ok_r = r.read_u32(src, bend);
                    guard ok_r else { return false; }
                    let s_val: i32 = ((raw as! i32) << shift_l) >> shift_r;
                    dec.ll_cdlms[f_idx].coefs[j] = s_val as! i16;
                }
            }
        }
        for i in ttl {
            let f_idx: i64 = c * WMA_LL_MAX_CDLMS + i;
            let ord:   i64 = dec.ll_cdlms[f_idx].order;
            for p_idx in 16 {
                dec.ll_cdlms[f_idx].coefs[ord + p_idx] = 0;
            }
        }
    }
    ok_done = true;
    return true;
}

fn wma_ll_decode_residues(dec: WmaDecoder&, r: BitReader&, src: const u8[:], ch: i64, tile_size: i64) -> bool {
    guard ch >= 0 && ch < WMA_MAX_CHANNELS && tile_size >= 0 && tile_size <= WMA_LL_MAX_BLOCK_SIZE else { return false; }
    let tr_b, ok_tr = r.read_u32(src, 1);
    guard ok_tr else { return false; }
    dec.ll_transient[ch] = tr_b as! u8;
    if dec.ll_transient[ch] != 0 {
        let tbits: i32 = wma_log2_u64(tile_size) as! i32;
        let tpos, ok_tp = r.read_u32(src, tbits);
        guard ok_tp else { return false; }
        dec.ll_transient_pos[ch] = tpos;
        if tpos != 0 {
            dec.ll_transient[ch] = 0;
        }
        let half_spf: i64 = dec.pro_samples_per_frame >> 1;
        if half_spf > dec.ll_transient_cnt[ch] {
            dec.ll_transient_cnt[ch] = half_spf;
        }
    } else if dec.ll_transient_cnt[ch] > 0 {
        dec.ll_transient[ch] = 1;
    }

    let bps:      i32 = dec.pro_bits_per_sample as! i32;
    let res_base: i64 = ch * WMA_LL_MAX_BLOCK_SIZE;
    guard res_base + tile_size <= dec.ll_residues.len else { return false; }
    let res = dec.ll_residues[res_base..res_base + tile_size];
    var i: i64 = 0;
    if dec.ll_seekable_tile {
        let ave_m, ok_av = r.read_u32(src, bps);
        guard ok_av else { return false; }
        dec.ll_ave_sum[ch] = ave_m << ((dec.ll_movave_scaling + 1) as! u32);
        let init_bits: i32 = if dec.ll_do_inter_decorr { bps + 1 } else { bps };
        let s0, ok_s0 = r.read_i32_signed(src, init_bits);
        guard ok_s0 else { return false; }
        if tile_size > 0 {
            res[0] = s0;
        }
        i = 1;
    }

    let slen = src.len;
    var bpos = r.byte_pos;
    var bbuf = r.bit_buf;
    var bcnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = bbuf;
        r.bit_count = bcnt;
    }
    var ave_sum: u32 = dec.ll_ave_sum[ch];
    let mov_s:    u32 = dec.ll_movave_scaling as! u32;
    let mov_s1:   u32 = (dec.ll_movave_scaling + 1) as! u32;
    let mov_half: u32 = 1 << mov_s;

    while i < tile_size {
        if bcnt < 24 {
            if bpos >= 0 && bpos + 4 <= slen {
                let ws = src[bpos..bpos + 4];
                let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                bbuf |= w << ((32 - bcnt) as! u64);
                bcnt += 32;
                bpos += 4;
            } else {
                wma_refill_slow(src, bpos, bbuf, bcnt);
            }
        }
        var quo: u32 = 0;
        if bcnt > 0 {
            let lo: i32 = clz(~bbuf) as! i32;
            if lo < bcnt {
                quo = lo as! u32;
                let sh: i32 = lo + 1;
                if sh >= 64 {
                    bbuf = 0;
                } else {
                    bbuf <<= (sh as! u64);
                }
                bcnt -= sh;
            } else {
                quo = bcnt as! u32;
                bbuf = 0;
                bcnt = 0;
                loop {
                    wma_refill_slow(src, bpos, bbuf, bcnt);
                    guard bcnt > 0 else { return false; }
                    let lo2: i32 = clz(~bbuf) as! i32;
                    if lo2 < bcnt {
                        quo += lo2 as! u32;
                        guard quo <= 65536 else { return false; }
                        let sh2: i32 = lo2 + 1;
                        if sh2 >= 64 {
                            bbuf = 0;
                        } else {
                            bbuf <<= (sh2 as! u64);
                        }
                        bcnt -= sh2;
                        break;
                    }
                    quo += bcnt as! u32;
                    guard quo <= 65536 else { return false; }
                    bbuf = 0;
                    bcnt = 0;
                }
            }
        } else {
            return false;
        }
        if quo >= 32 {
            if bcnt < 5 {
                wma_refill_slow(src, bpos, bbuf, bcnt);
                guard bcnt >= 5 else { return false; }
            }
            let extra_b: i32 = (bbuf >> 59) as! i32;
            bbuf <<= 5;
            bcnt -= 5;
            let need_ev: i32 = extra_b + 1;
            if bcnt < need_ev {
                if bpos >= 0 && bpos + 4 <= slen {
                    let ws = src[bpos..bpos + 4];
                    let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                    bbuf |= w << ((32 - bcnt) as! u64);
                    bcnt += 32;
                    bpos += 4;
                } else {
                    wma_refill_slow(src, bpos, bbuf, bcnt);
                }
                guard bcnt >= need_ev else { return false; }
            }
            let extra_v: u32 = (bbuf >> ((64 - need_ev) as! u64)) as! u32;
            bbuf <<= (need_ev as! u64);
            bcnt -= need_ev;
            quo += extra_v;
        }

        let ave_mean: u32 = (ave_sum + mov_half) >> mov_s1;
        var residue: u32 = quo;
        if ave_mean > 1 {
            let rem_bits: i32 = (64 - clz(ave_mean - 1)) as! i32;
            if bcnt < rem_bits {
                if bpos >= 0 && bpos + 4 <= slen {
                    let ws = src[bpos..bpos + 4];
                    let w: u64 = ((ws[0] as u64) << 24) | ((ws[1] as u64) << 16) | ((ws[2] as u64) << 8) | ws[3];
                    bbuf |= w << ((32 - bcnt) as! u64);
                    bcnt += 32;
                    bpos += 4;
                } else {
                    wma_refill_slow(src, bpos, bbuf, bcnt);
                }
                guard bcnt >= rem_bits else { return false; }
            }
            let rem_v: u32 = (bbuf >> ((64 - rem_bits) as! u64)) as! u32;
            bbuf <<= (rem_bits as! u64);
            bcnt -= rem_bits;
            residue = (quo << (rem_bits as! u32)) + rem_v;
        }

        ave_sum = residue + ave_sum - (ave_sum >> mov_s);
        let sign_mask: u32 = if (residue & 1) != 0 { 0xFFFFFFFF } else { 0 };
        res[i] = ((residue >> 1) ^ sign_mask) as! i32;
        i += 1;
    }
    dec.ll_ave_sum[ch] = ave_sum;
    return true;
}

inline fn wma_sign_i32(x: i32) -> i32 {
    if x > 0 { return 1; }
    if x < 0 { return -1; }
    return 0;
}

inline fn wma_clip_i32(v: i32, lo: i32, hi: i32) -> i32 {
    if v < lo { return lo; }
    if v > hi { return hi; }
    return v;
}

fn wma_ll_revert_cdlms(dec: WmaDecoder&, ch: i64, tile_size: i64) {
    guard ch >= 0 && ch < WMA_MAX_CHANNELS && tile_size >= 0 && tile_size <= WMA_LL_MAX_BLOCK_SIZE else { return; }
    let num_lms:  i64 = dec.ll_cdlms_ttl[ch];
    let res_base: i64 = ch * WMA_LL_MAX_BLOCK_SIZE;
    let res_end:  i64 = res_base + tile_size;
    guard num_lms >= 0 && num_lms <= WMA_LL_MAX_CDLMS && res_end >= res_base && res_end <= dec.ll_residues.len else { return; }
    let res_s = dec.ll_residues[res_base..res_end];
    guard res_s.len >= tile_size else { return; }
    let range_v: i32 = (1 << ((dec.pro_bits_per_sample - 1) as! u32)) as! i32;
    let lo_v:    i32 = -range_v;
    let hi_v:    i32 = range_v - 1;
    let upd_spd: i32 = dec.ll_update_speed[ch];

    var ilms: i64 = num_lms - 1;
    while ilms >= 0 {
        let f_idx: i64 = ch * WMA_LL_MAX_CDLMS + ilms;
        let flt .= dec.ll_cdlms[f_idx];
        let ord:     i64 = flt.order;
        let ord_dbl: i64 = ord * 2;
        let sc_bits: i32 = flt.scaling as! i32;
        guard ord > 0 && ord <= WMA_LL_MAX_ORDER && ord_dbl <= flt.lms_prevvalues.len && ord_dbl <= flt.lms_updates.len &&
              ord <= flt.coefs.len && sc_bits >= 0 && sc_bits < 32 else {
            ilms -= 1;
            continue;
        }
        let coefs = flt.coefs[0..ord];
        let prev_all = flt.lms_prevvalues[0..ord_dbl];
        let upd_all = flt.lms_updates[0..ord_dbl];
        guard coefs.len >= ord && prev_all.len >= ord_dbl && upd_all.len >= ord_dbl else {
            ilms -= 1;
            continue;
        }
        let round_v: u32 = ((1 << (sc_bits as! u32)) >> 1) as! u32;
        let o4_off:  i64 = ord >> 4;
        let o8_off:  i64 = ord >> 3;
        var recent: i64 = flt.recent;

        for icoef in tile_size {
            let rec_end: i64 = recent + ord;
            guard recent >= 0 && rec_end >= recent && rec_end <= ord_dbl else { break; }
            var pred_u: u32 = round_v;
            let residue: i32 = res_s[icoef];
            let prev = prev_all[recent..rec_end];
            let upd = upd_all[recent..rec_end];
            guard prev.len >= ord && upd.len >= ord else { break; }
            if residue == 0 {
                for k in ord {
                    pred_u += (coefs[k] as! u32) * (prev[k] as! u32);
                }
            } else if residue > 0 {
                for k in ord {
                    let c_val: i32 = coefs[k];
                    pred_u += (c_val as! u32) * (prev[k] as! u32);
                    coefs[k] = (c_val + upd[k]) as! i16;
                }
            } else {
                for k in ord {
                    let c_val: i32 = coefs[k];
                    pred_u += (c_val as! u32) * (prev[k] as! u32);
                    coefs[k] = (c_val - upd[k]) as! i16;
                }
            }
            let pred_s: i32 = (pred_u as! i32) >> sc_bits;
            let input:  i32 = ((residue as! u32) + (pred_s as! u32)) as! i32;
            res_s[icoef] = input;

            if recent > 0 {
                recent -= 1;
            } else {
                let p_src = prev_all[0..ord];
                let p_dst = prev_all[ord..ord_dbl];
                let u_src = upd_all[0..ord];
                let u_dst = upd_all[ord..ord_dbl];
                guard p_src.len >= ord && p_dst.len >= ord && u_src.len >= ord && u_dst.len >= ord else { break; }
                p_dst.copy_from(p_src);
                u_dst.copy_from(u_src);
                recent = ord - 1;
            }
            let r_o4: i64 = recent + o4_off;
            let r_o8: i64 = recent + o8_off;
            guard recent >= 0 && recent < ord_dbl && r_o4 >= 0 && r_o4 < ord_dbl && r_o8 >= 0 && r_o8 < ord_dbl else { break; }
            prev_all[recent] = wma_clip_i32(input, lo_v, hi_v);
            upd_all[recent] = (wma_sign_i32(input) * upd_spd) as! i16;
            upd_all[r_o4] = upd_all[r_o4] >> 2;
            upd_all[r_o8] = upd_all[r_o8] >> 1;
        }
        flt.recent = recent;
        ilms -= 1;
    }
}

fn wma_ll_revert_mclms(dec: WmaDecoder&, tile_size: i64) {
    let nch:       i64 = dec.channels;
    let ord:       i64 = dec.ll_mclms_order;
    let sc_bits:   i32 = dec.ll_mclms_scaling as! i32;
    let range_v:   i32 = (1 << ((dec.pro_bits_per_sample - 1) as! u32)) as! i32;
    let lo_v:      i32 = -range_v;
    let hi_v:      i32 = range_v - 1;
    let tot_hist:  i64 = ord * nch;
    let hist_dbl:  i64 = tot_hist * 2;
    let coeff_len: i64 = tot_hist * nch;
    let cur_len:   i64 = nch * nch;
    guard nch >= 1 && nch <= WMA_MAX_CHANNELS && ord > 0 && ord <= 32 && tile_size >= 0 && tile_size <= WMA_LL_MAX_BLOCK_SIZE else { return; }
    guard sc_bits >= 0 && sc_bits < 32 && tot_hist > 0 && hist_dbl <= dec.ll_mclms_prev.len &&
          hist_dbl <= dec.ll_mclms_updates.len && coeff_len <= dec.ll_mclms_coeffs.len &&
          cur_len <= dec.ll_mclms_coeffs_cur.len && nch * WMA_LL_MAX_BLOCK_SIZE <= dec.ll_residues.len else {
        return;
    }

    let prev_all = dec.ll_mclms_prev[0..hist_dbl];
    let upd_all = dec.ll_mclms_updates[0..hist_dbl];
    let coeffs = dec.ll_mclms_coeffs[0..coeff_len];
    let coeff_cur = dec.ll_mclms_coeffs_cur[0..cur_len];
    guard prev_all.len >= hist_dbl && upd_all.len >= hist_dbl &&
          coeffs.len >= coeff_len && coeff_cur.len >= cur_len else {
        return;
    }
    let round_v: u32 = ((1 << (sc_bits as! u32)) >> 1) as! u32;
    var recent: i64 = dec.ll_mclms_recent;
    defer dec.ll_mclms_recent = recent;

    if nch == 2 {
        let r1_st:  i64 = WMA_LL_MAX_BLOCK_SIZE;
        let r1_end: i64 = r1_st + tile_size;
        guard r1_end >= r1_st && r1_end <= dec.ll_residues.len && cur_len >= 4 else { return; }
        let r0 = dec.ll_residues[0..tile_size];
        let r1 = dec.ll_residues[r1_st..r1_end];
        let c0 = coeffs[0..tot_hist];
        let c1 = coeffs[tot_hist..hist_dbl];
        guard r0.len >= tile_size && r1.len >= tile_size && c0.len >= tot_hist && c1.len >= tot_hist else { return; }
        let coded0 = dec.ll_ch_coded[0] != 0;
        let coded1 = dec.ll_ch_coded[1] != 0;
        for icoef in tile_size {
            let rec_end: i64 = recent + tot_hist;
            guard recent >= 2 && rec_end >= recent && rec_end <= hist_dbl else { break; }
            let prev_s = prev_all[recent..rec_end];
            let upd_s = upd_all[recent..rec_end];
            guard prev_s.len >= tot_hist && upd_s.len >= tot_hist else { break; }
            let pe0: i32 = r0[icoef];
            var v0: i32 = pe0;
            if coded0 {
                var acc0: u32 = round_v;
                for i in tot_hist {
                    acc0 += (prev_s[i] as! u32) * (c0[i] as! u32);
                }
                let p0: i32 = (acc0 as! i32) >> sc_bits;
                v0 = ((pe0 as! u32) + (p0 as! u32)) as! i32;
                r0[icoef] = v0;
            }
            let pe1: i32 = r1[icoef];
            var v1: i32 = pe1;
            if coded1 {
                var acc1: u32 = round_v;
                for i in tot_hist {
                    acc1 += (prev_s[i] as! u32) * (c1[i] as! u32);
                }
                acc1 += (v0 as! u32) * (coeff_cur[2] as! u32);
                let p1: i32 = (acc1 as! i32) >> sc_bits;
                v1 = ((pe1 as! u32) + (p1 as! u32)) as! i32;
                r1[icoef] = v1;
            }
            if pe0 > 0 {
                for i in tot_hist {
                    c0[i] = (c0[i] + upd_s[i]) as! i16;
                }
            } else if pe0 < 0 {
                for i in tot_hist {
                    c0[i] = (c0[i] - upd_s[i]) as! i16;
                }
            }
            if pe1 > 0 {
                for i in tot_hist {
                    c1[i] = (c1[i] + upd_s[i]) as! i16;
                }
                coeff_cur[2] = (coeff_cur[2] + wma_sign_i32(v0)) as! i16;
            } else if pe1 < 0 {
                for i in tot_hist {
                    c1[i] = (c1[i] - upd_s[i]) as! i16;
                }
                coeff_cur[2] = (coeff_cur[2] - wma_sign_i32(v0)) as! i16;
            }
            recent -= 1;
            guard recent >= 1 && recent < hist_dbl else { break; }
            prev_all[recent] = wma_clip_i32(v1, lo_v, hi_v);
            upd_all[recent] = wma_sign_i32(v1);
            recent -= 1;
            prev_all[recent] = wma_clip_i32(v0, lo_v, hi_v);
            upd_all[recent] = wma_sign_i32(v0);
            if recent == 0 {
                let p_src = prev_all[0..tot_hist];
                let p_dst = prev_all[tot_hist..hist_dbl];
                let u_src = upd_all[0..tot_hist];
                let u_dst = upd_all[tot_hist..hist_dbl];
                guard p_src.len >= tot_hist && p_dst.len >= tot_hist && u_src.len >= tot_hist && u_dst.len >= tot_hist else { break; }
                p_dst.copy_from(p_src);
                u_dst.copy_from(u_src);
                recent = tot_hist;
            }
        }
        return;
    }

    var orig_r: i32[WMA_MAX_CHANNELS] = [0; WMA_MAX_CHANNELS];
    var cur_r:  i32[WMA_MAX_CHANNELS] = [0; WMA_MAX_CHANNELS];
    for icoef in tile_size {
        let rec_end: i64 = recent + tot_hist;
        guard recent >= nch && rec_end >= recent && rec_end <= hist_dbl else { break; }
        let prev_s = prev_all[recent..rec_end];
        let upd_s = upd_all[recent..rec_end];
        guard prev_s.len >= tot_hist && upd_s.len >= tot_hist else { break; }
        for ich in nch {
            let r_idx: i64 = ich * WMA_LL_MAX_BLOCK_SIZE + icoef;
            guard r_idx < dec.ll_residues.len else { return; }
            let orig_v: i32 = dec.ll_residues[r_idx];
            orig_r[ich] = orig_v;
            if dec.ll_ch_coded[ich] != 0 {
                var acc: u32 = round_v;
                let mc_st:  i64 = tot_hist * ich;
                let mc_end: i64 = mc_st + tot_hist;
                guard mc_st >= 0 && mc_end >= mc_st && mc_end <= coeff_len else { return; }
                let mc_s = coeffs[mc_st..mc_end];
                guard mc_s.len >= tot_hist else { return; }
                for i in tot_hist {
                    acc += (prev_s[i] as! u32) * (mc_s[i] as! u32);
                }
                for i in ich {
                    let c_idx: i64 = nch * ich + i;
                    guard c_idx < cur_len else { return; }
                    acc += (cur_r[i] as! u32) * (coeff_cur[c_idx] as! u32);
                }
                let p_s: i32 = (acc as! i32) >> sc_bits;
                let nv:  i32 = ((orig_v as! u32) + (p_s as! u32)) as! i32;
                dec.ll_residues[r_idx] = nv;
                cur_r[ich] = nv;
            } else {
                cur_r[ich] = orig_v;
            }
        }

        for ich in nch {
            let pe:     i32 = orig_r[ich];
            let mc_st:  i64 = tot_hist * ich;
            let mc_end: i64 = mc_st + tot_hist;
            guard mc_st >= 0 && mc_end >= mc_st && mc_end <= coeff_len else { return; }
            let mc_s = coeffs[mc_st..mc_end];
            guard mc_s.len >= tot_hist else { return; }
            if pe > 0 {
                for i in tot_hist {
                    mc_s[i] = (mc_s[i] + upd_s[i]) as! i16;
                }
                for j in ich {
                    let c_idx: i64 = ich * nch + j;
                    guard c_idx < cur_len else { return; }
                    coeff_cur[c_idx] = (coeff_cur[c_idx] + wma_sign_i32(cur_r[j])) as! i16;
                }
            } else if pe < 0 {
                for i in tot_hist {
                    mc_s[i] = (mc_s[i] - upd_s[i]) as! i16;
                }
                for j in ich {
                    let c_idx: i64 = ich * nch + j;
                    guard c_idx < cur_len else { return; }
                    coeff_cur[c_idx] = (coeff_cur[c_idx] - wma_sign_i32(cur_r[j])) as! i16;
                }
            }
        }

        var ich_r: i64 = nch - 1;
        while ich_r >= 0 {
            recent -= 1;
            let val: i32 = cur_r[ich_r];
            guard recent >= 0 && recent < hist_dbl else { return; }
            prev_all[recent] = wma_clip_i32(val, lo_v, hi_v);
            upd_all[recent] = wma_sign_i32(val);
            ich_r -= 1;
        }
        if recent == 0 {
            let p_src = prev_all[0..tot_hist];
            let p_dst = prev_all[tot_hist..hist_dbl];
            let u_src = upd_all[0..tot_hist];
            let u_dst = upd_all[tot_hist..hist_dbl];
            guard p_src.len >= tot_hist && p_dst.len >= tot_hist && u_src.len >= tot_hist && u_dst.len >= tot_hist else { break; }
            p_dst.copy_from(p_src);
            u_dst.copy_from(u_src);
            recent = tot_hist;
        }
    }
}

fn wma_ll_revert_inter_ch(dec: WmaDecoder&, tile_size: i64) {
    guard dec.channels == 2 && tile_size >= 0 && tile_size <= WMA_LL_MAX_BLOCK_SIZE else { return; }
    guard WMA_LL_MAX_BLOCK_SIZE + tile_size <= dec.ll_residues.len else { return; }
    if dec.ll_ch_coded[0] != 0 || dec.ll_ch_coded[1] != 0 {
        let ch0 = dec.ll_residues[0..tile_size];
        let ch1 = dec.ll_residues[WMA_LL_MAX_BLOCK_SIZE..WMA_LL_MAX_BLOCK_SIZE + tile_size];
        for i in tile_size {
            let r0: u32 = ch0[i] as! u32;
            let r1: i32 = ch1[i];
            let n0: u32 = r0 - ((r1 >> 1) as! u32);
            let n1: u32 = (r1 as! u32) + n0;
            ch0[i] = n0 as! i32;
            ch1[i] = n1 as! i32;
        }
    }
}

fn wma_ll_revert_acfilter(dec: WmaDecoder&, tile_size: i64) {
    let nch: i64 = dec.channels;
    let ord: i64 = dec.ll_ac_order;
    let sc:  i32 = dec.ll_ac_scaling as! i32;
    guard nch >= 1 && nch <= WMA_MAX_CHANNELS && ord > 0 && ord <= 16 && tile_size >= 0 && tile_size <= WMA_LL_MAX_BLOCK_SIZE else { return; }
    guard sc >= 0 && sc < 32 && nch * WMA_LL_MAX_BLOCK_SIZE <= dec.ll_residues.len && nch * 16 <= dec.ll_ac_prevvalues.len else { return; }
    let ac_c = dec.ll_ac_coeffs[0..ord];
    for ich in nch {
        let pbase: i64 = ich * 16;
        let rbase: i64 = ich * WMA_LL_MAX_BLOCK_SIZE;
        let prev_s = dec.ll_ac_prevvalues[pbase..pbase + ord];
        let res_s = dec.ll_residues[rbase..rbase + tile_size];
        let lim1: i64 = if ord < tile_size { ord } else { tile_size };
        for i in lim1 {
            var acc: u32 = 0;
            for j in ord {
                let fc: u32 = ac_c[j] as! u32;
                if i <= j {
                    acc += fc * (prev_s[j - i] as! u32);
                } else {
                    acc += (res_s[i - j - 1] as! u32) * fc;
                }
            }
            let ps: i32 = (acc as! i32) >> sc;
            res_s[i] = ((res_s[i] as! u32) + (ps as! u32)) as! i32;
        }
        for i in lim1..tile_size {
            var acc: u32 = 0;
            for j in ord {
                let fc: u32 = ac_c[j] as! u32;
                acc += (res_s[i - j - 1] as! u32) * fc;
            }
            let ps: i32 = (acc as! i32) >> sc;
            res_s[i] = ((res_s[i] as! u32) + (ps as! u32)) as! i32;
        }
        var j: i64 = ord - 1;
        while j >= 0 {
            if tile_size <= j {
                prev_s[j] = prev_s[j - tile_size];
            } else {
                prev_s[j] = res_s[tile_size - j - 1];
            }
            j -= 1;
        }
    }
}

fn wma_ll_decode_subframe(dec: WmaDecoder&, r: BitReader&, src: const u8[:]) -> i32 {
    let nch: i64 = dec.channels;
    let spf: i64 = dec.pro_samples_per_frame;
    guard nch >= 1 && nch <= WMA_MAX_CHANNELS && spf > 0 && spf <= WMA_LL_MAX_BLOCK_SIZE else { return -1; }
    var offset:        i64 = spf;
    var sflen:         i64 = spf;
    var total_samples: i64 = spf * nch;

    for c in nch {
        let pch .= dec.pro_ch[c];
        if offset > pch.decoded_samples {
            offset = pch.decoded_samples;
            let csf: i64 = pch.cur_subframe;
            guard csf >= 0 && csf < WMA_PRO_MAX_SUBFRAMES else { return -1; }
            sflen = pch.subframe_len[csf];
        }
    }
    guard sflen > 0 && sflen <= WMA_LL_MAX_BLOCK_SIZE && offset >= 0 && offset + sflen <= WMA_LL_MAX_BLOCK_SIZE else { return -1; }

    dec.pro_channels_cur_sf = 0;
    for c in nch {
        let pch .= dec.pro_ch[c];
        let csf: i64 = pch.cur_subframe;
        total_samples -= pch.decoded_samples;
        if offset == pch.decoded_samples && csf < pch.num_subframes && csf >= 0 && csf < WMA_PRO_MAX_SUBFRAMES && sflen == pch.subframe_len[csf] {
            total_samples -= sflen;
            pch.decoded_samples += sflen;
            dec.pro_chan_idxs_cur_sf[dec.pro_channels_cur_sf] = c as! u8;
            dec.pro_channels_cur_sf += 1;
        }
    }
    if total_samples == 0 {
        dec.pro_parsed_all_sf = true;
    }

    let sk, ok_sk = r.read_u32(src, 1);
    guard ok_sk else { return -1; }
    dec.ll_seekable_tile = sk != 0;
    if dec.ll_seekable_tile {
        wma_ll_clear_buffers(dec);
        let ar, ok_ar = r.read_u32(src, 1);
        guard ok_ar && ar == 0 else { return -1; }
        let b_ac, ok1 = r.read_u32(src, 1);
        let b_ic, ok2 = r.read_u32(src, 1);
        let b_mc, ok3 = r.read_u32(src, 1);
        guard ok1 && ok2 && ok3 else { return -1; }
        dec.ll_do_ac_filter = b_ac != 0;
        dec.ll_do_inter_decorr = b_ic != 0;
        dec.ll_do_mclms = b_mc != 0;
        if dec.ll_do_ac_filter {
            guard wma_ll_decode_ac_filter(dec, r, src) else { return -1; }
        }
        if dec.ll_do_mclms {
            guard wma_ll_decode_mclms(dec, r, src) else { return -1; }
        }
        guard wma_ll_decode_cdlms(dec, r, src) else { return -1; }
        let mov_s, ok_ms = r.read_u32(src, 3);
        let qss, ok_qs = r.read_u32(src, 8);
        guard ok_ms && ok_qs else { return -1; }
        dec.ll_movave_scaling = mov_s;
        dec.ll_quant_stepsize = qss + 1;
        wma_ll_reset_codec(dec);
    }

    let raw_pcm_b, ok_rp = r.read_u32(src, 1);
    guard ok_rp else { return -1; }
    let rawpcm_tile: bool = raw_pcm_b != 0;
    if !rawpcm_tile && dec.ll_cdlms[0].order == 0 {
        return 1; // waiting for first seekable tile
    }

    for c in nch {
        dec.ll_ch_coded[c] = 1;
    }
    if !rawpcm_tile {
        for c in nch {
            let cc, ok_cc = r.read_u32(src, 1);
            guard ok_cc else { return -1; }
            dec.ll_ch_coded[c] = cc as! u8;
        }
        if dec.ll_bv3_rtm {
            let lpc_b, ok_lpc = r.read_u32(src, 1);
            guard ok_lpc && lpc_b == 0 else { return -1; }
        }
    }

    guard r.bits_remaining(src) >= 1 else { return -1; }
    var pad_zeroes: u32 = 0;
    let has_pz, ok_hpz = r.read_u32(src, 1);
    guard ok_hpz else { return -1; }
    if has_pz != 0 {
        let pz, ok_pz = r.read_u32(src, 5);
        guard ok_pz else { return -1; }
        pad_zeroes = pz;
    }

    if rawpcm_tile {
        let rbits: i32 = (dec.pro_bits_per_sample as! i32) - (pad_zeroes as! i32);
        guard rbits > 0 else { return -1; }
        for c in nch {
            let r_st:  i64 = c * WMA_LL_MAX_BLOCK_SIZE;
            let r_end: i64 = r_st + sflen;
            guard r_end >= r_st && r_end <= dec.ll_residues.len else { return -1; }
            let res_s = dec.ll_residues[r_st..r_end];
            guard res_s.len >= sflen else { return -1; }
            for j in sflen {
                let sv, ok_sv = r.read_i32_signed(src, rbits);
                guard ok_sv else { return -1; }
                res_s[j] = sv;
            }
        }
    } else {
        guard pad_zeroes < dec.pro_bits_per_sample else { return -1; }
        for c in nch {
            if dec.ll_ch_coded[c] != 0 {
                guard wma_ll_decode_residues(dec, r, src, c, sflen) else { return -1; }
                let tgt_speed: i32 = if dec.ll_seekable_tile { 16 } else { 8 };
                if dec.ll_update_speed[c] != tgt_speed {
                    let num_lms: i64 = dec.ll_cdlms_ttl[c];
                    guard num_lms >= 0 && num_lms <= WMA_LL_MAX_CDLMS else { return -1; }
                    var ilms: i64 = num_lms - 1;
                    while ilms >= 0 {
                        let f_idx: i64 = c * WMA_LL_MAX_CDLMS + ilms;
                        let flt .= dec.ll_cdlms[f_idx];
                        let rec:   i64 = flt.recent;
                        let ord:   i64 = flt.order;
                        let off_b: i64 = if dec.ll_bv3_rtm { rec } else { 0 };
                        let off_e: i64 = off_b + ord;
                        guard ord >= 0 && off_b >= 0 && off_e >= off_b && off_e <= flt.lms_updates.len else { return -1; }
                        let upd = flt.lms_updates[off_b..off_e];
                        guard upd.len >= ord else { return -1; }
                        if tgt_speed == 16 {
                            for k in ord {
                                upd[k] *= 2;
                            }
                        } else {
                            for k in ord {
                                upd[k] /= 2;
                            }
                        }
                        ilms -= 1;
                    }
                    dec.ll_update_speed[c] = tgt_speed;
                }
                wma_ll_revert_cdlms(dec, c, sflen);
            } else {
                let r_st:  i64 = c * WMA_LL_MAX_BLOCK_SIZE;
                let r_end: i64 = r_st + sflen;
                guard r_end >= r_st && r_end <= dec.ll_residues.len else { return -1; }
                let res_s = dec.ll_residues[r_st..r_end];
                guard res_s.len >= sflen else { return -1; }
                for j in sflen {
                    res_s[j] = 0;
                }
            }
        }
        if dec.ll_do_mclms {
            wma_ll_revert_mclms(dec, sflen);
        }
        if dec.ll_do_inter_decorr {
            wma_ll_revert_inter_ch(dec, sflen);
        }
        if dec.ll_do_ac_filter {
            wma_ll_revert_acfilter(dec, sflen);
        }
        if dec.ll_quant_stepsize != 1 {
            let qs: u32 = dec.ll_quant_stepsize as! u32;
            for c in nch {
                let r_st:  i64 = c * WMA_LL_MAX_BLOCK_SIZE;
                let r_end: i64 = r_st + sflen;
                guard r_end >= r_st && r_end <= dec.ll_residues.len else { return -1; }
                let res_s = dec.ll_residues[r_st..r_end];
                guard res_s.len >= sflen else { return -1; }
                for j in sflen {
                    res_s[j] = ((res_s[j] as! u32) * qs) as! i32;
                }
            }
        }
    }

    let n_sf_ch: i64 = dec.pro_channels_cur_sf;
    guard n_sf_ch >= 0 && n_sf_ch <= WMA_MAX_CHANNELS else { return -1; }
    let ch_idxs = dec.pro_chan_idxs_cur_sf[0..n_sf_ch];
    guard ch_idxs.len >= n_sf_ch else { return -1; }
    let is_16:    bool = dec.pro_bits_per_sample == 16;
    let scale_sh: u32  = if is_16 { pad_zeroes } else { pad_zeroes + 8 };
    for ci in n_sf_ch {
        let c: i64 = ch_idxs[ci];
        guard c >= 0 && c < WMA_MAX_CHANNELS else { return -1; }
        let pch .= dec.pro_ch[c];
        let csf: i64 = pch.cur_subframe;
        guard csf >= 0 && csf < WMA_PRO_MAX_SUBFRAMES else { return -1; }
        let slen:  i64 = pch.subframe_len[csf];
        let r_st:  i64 = c * WMA_LL_MAX_BLOCK_SIZE;
        let r_end: i64 = r_st + slen;
        let p_st:  i64 = r_st + offset;
        let p_end: i64 = p_st + slen;
        guard slen >= 0 && slen <= WMA_LL_MAX_BLOCK_SIZE && offset + slen <= WMA_LL_MAX_BLOCK_SIZE &&
              r_end >= r_st && r_end <= dec.ll_residues.len && p_end >= p_st && p_end <= dec.ll_pcm_out.len else {
            return -1;
        }
        let res_s = dec.ll_residues[r_st..r_end];
        let pcm_s = dec.ll_pcm_out[p_st..p_end];
        guard res_s.len >= slen && pcm_s.len >= slen else { return -1; }
        if is_16 {
            for j in slen {
                let rv: i32 = res_s[j];
                pcm_s[j] = (((rv as! i16) as! u32) << scale_sh) as! i32;
            }
        } else {
            for j in slen {
                let rv: i32 = res_s[j];
                pcm_s[j] = ((rv as! u32) << scale_sh) as! i32;
            }
        }
        pch.cur_subframe = csf + 1;
    }
    return 0;
}

fn wma_ll_decode_frame(dec: WmaDecoder&, out_f32: f32[:], out_frame_off: i64, written_frames: i64&) -> i32 {
    let nch:    i64 = dec.channels;
    let out_ch: i64 = if dec.downmix_stereo && nch > 2 { 2 } else { nch };
    let spf:    i64 = dec.pro_samples_per_frame;
    let src, r_in, base_bits, ok_fr = wma_init_frame_reader(dec.pro_frame_data[..], dec.pro_frame_offset, dec.pro_num_saved_bits);
    guard ok_fr else { return -1; }
    var r: BitReader = r_in;
    let max_bits: i64 = dec.pro_num_saved_bits;

    if dec.pro_len_prefix {
        let _fl, ok_fl = r.read_u32(src, dec.pro_log2_frame_size);
        guard ok_fl else { return -1; }
    }
    guard wma_ll_decode_tilehdr(dec, r, src) else { return -1; }
    if dec.pro_drc {
        let _dg, ok_dg = r.read_u32(src, 8);
        guard ok_dg else { return -1; }
    }

    var end_skip: i64 = 0;
    let has_sk, ok_hs = r.read_u32(src, 1);
    guard ok_hs else { return -1; }
    if has_sk != 0 {
        let sk_bits: i32 = wma_log2_u64(spf * 2) as! i32;
        let b1, ok1 = r.read_u32(src, 1);
        guard ok1 else { return -1; }
        if b1 != 0 {
            let _, ok_s = r.read_u32(src, sk_bits);
            guard ok_s else { return -1; }
        }
        let b2, ok2 = r.read_u32(src, 1);
        guard ok2 else { return -1; }
        if b2 != 0 {
            let es, ok_e = r.read_u32(src, sk_bits);
            guard ok_e else { return -1; }
            end_skip = es;
        }
    }

    dec.pro_parsed_all_sf = false;
    for c in nch {
        dec.pro_ch[c].decoded_samples = 0;
        dec.pro_ch[c].cur_subframe = 0;
        dec.ll_transient_cnt[c] = 0;
    }

    var need_seek_tile: bool = false;
    while !dec.pro_parsed_all_sf {
        let st: i32 = wma_ll_decode_subframe(dec, r, src);
        guard st >= 0 else { return -1; }
        if st == 1 {
            need_seek_tile = true;
            break;
        }
    }

    let out_samples: i64 = spf - end_skip;
    guard out_samples > 0 else { return -1; }
    if !need_seek_tile {
        let out_end: i64 = out_frame_off + out_samples * out_ch;
        guard out_frame_off >= 0 && out_samples <= WMA_LL_MAX_BLOCK_SIZE && nch >= 1 && nch <= WMA_MAX_CHANNELS &&
              out_end >= out_frame_off && out_end <= out_f32.len && nch * WMA_LL_MAX_BLOCK_SIZE <= dec.ll_pcm_out.len else {
            return -2;
        }
        let norm_mul: f64 = if dec.pro_bits_per_sample == 16 { 1.0 / 32768.0 } else { 1.0 / 2147483648.0 };
        let out_s = out_f32[out_frame_off..out_end];
        guard out_s.len >= out_samples * out_ch else { return -2; }
        if out_ch == 2 && nch == 2 {
            let p0 = dec.ll_pcm_out[0..out_samples];
            let p1 = dec.ll_pcm_out[WMA_LL_MAX_BLOCK_SIZE..WMA_LL_MAX_BLOCK_SIZE + out_samples];
            guard p0.len >= out_samples && p1.len >= out_samples else { return -2; }
            if dec.pro_bits_per_sample == 16 {
                let norm16: f32 = 1.0 / 32768.0;
                for i in out_samples {
                    let o2: i64 = i * 2;
                    guard o2 + 1 < out_s.len else { break; }
                    out_s[o2] = p0[i] * norm16;
                    out_s[o2 + 1] = p1[i] * norm16;
                }
            } else {
                for i in out_samples {
                    let o2: i64 = i * 2;
                    guard o2 + 1 < out_s.len else { break; }
                    out_s[o2] = (p0[i] * norm_mul) as f32;
                    out_s[o2 + 1] = (p1[i] * norm_mul) as f32;
                }
            }
        } else if out_ch == 2 && nch > 2 {
            let s0707: f32 = 0.70710678;
            let p0 = dec.ll_pcm_out[0..out_samples];
            let p1 = dec.ll_pcm_out[WMA_LL_MAX_BLOCK_SIZE..WMA_LL_MAX_BLOCK_SIZE + out_samples];
            let p2 = dec.ll_pcm_out[2 * WMA_LL_MAX_BLOCK_SIZE..2 * WMA_LL_MAX_BLOCK_SIZE + out_samples];
            if nch >= 6 {
                let p4 = dec.ll_pcm_out[4 * WMA_LL_MAX_BLOCK_SIZE..4 * WMA_LL_MAX_BLOCK_SIZE + out_samples];
                let p5 = dec.ll_pcm_out[5 * WMA_LL_MAX_BLOCK_SIZE..5 * WMA_LL_MAX_BLOCK_SIZE + out_samples];
                for i in out_samples {
                    let fl: f32 = (p0[i] * norm_mul) as f32;
                    let fr: f32 = (p1[i] * norm_mul) as f32;
                    let fc: f32 = (p2[i] * norm_mul) as f32;
                    let bl: f32 = (p4[i] * norm_mul) as f32;
                    let br: f32 = (p5[i] * norm_mul) as f32;
                    out_s[i * 2] = fl + s0707 * fc + s0707 * bl;
                    out_s[i * 2 + 1] = fr + s0707 * fc + s0707 * br;
                }
            } else {
                for i in out_samples {
                    let fl: f32 = (p0[i] * norm_mul) as f32;
                    let fr: f32 = (p1[i] * norm_mul) as f32;
                    let fc: f32 = (p2[i] * norm_mul) as f32;
                    out_s[i * 2] = fl + s0707 * fc;
                    out_s[i * 2 + 1] = fr + s0707 * fc;
                }
            }
        } else {
            for i in out_samples {
                for c in nch {
                    let s_i: i32 = dec.ll_pcm_out[c * WMA_LL_MAX_BLOCK_SIZE + i];
                    out_s[i * nch + c] = (s_i * norm_mul) as f32;
                }
            }
        }
        written_frames += out_samples;
    }

    var more: i32 = 0;
    let cur_b: i64 = base_bits + (src.len * 8) - r.bits_remaining(src);
    if cur_b < max_bits {
        let mb, ok_mb = r.read_u32(src, 1);
        if ok_mb && mb != 0 {
            more = 1;
        }
    }
    dec.pro_frame_offset = base_bits + (src.len * 8) - r.bits_remaining(src);
    return more;
}

fn wma_pkt_decode_one_frame(dec: WmaDecoder&, out_f32: f32[:], out_frame_off: i64, written_frames: i64&) -> i32 {
    if dec.kind == WmaCodecKind.Lossless {
        return wma_ll_decode_frame(dec, out_f32, out_frame_off, written_frames);
    }
    return wma_pro_decode_frame(dec, out_f32, out_frame_off, written_frames);
}

fn wma_pkt_shift_tail(dec: WmaDecoder&) {
    if dec.pro_frame_offset >= 8 {
        // Shift consumed full bytes out so pro_frame_data never overflows across packets.
        let keep_bytes_off: i64 = dec.pro_frame_offset >> 3;
        let total_b:        i64 = (dec.pro_num_saved_bits + 7) >> 3;
        let rem_b:          i64 = total_b - keep_bytes_off;
        for i in rem_b {
            dec.pro_frame_data[i] = dec.pro_frame_data[keep_bytes_off + i];
        }
        dec.pro_frame_offset -= keep_bytes_off * 8;
        dec.pro_num_saved_bits -= keep_bytes_off * 8;
    }
}

fn wma_pkt_decode_shared(dec: WmaDecoder&, pkt: const u8[:], out_f32: f32[:]) -> DecodeResult {
    var res: DecodeResult = DecodeResult {};
    let nch:    i64 = dec.channels;
    let out_ch: i64 = if dec.downmix_stereo && nch > 2 { 2 } else { nch };
    let spf:    i64 = dec.pro_samples_per_frame;

    if pkt.len == 0 {
        dec.pro_pkt_active = false;
        dec.pro_pkt_in_tail = false;
        dec.pro_pkt_bit_pos = 0;
        if dec.eof_done {
            return res;
        }
        if dec.kind == WmaCodecKind.Lossless {
            dec.eof_done = true;
            return res;
        }
        guard out_f32.len >= spf * out_ch else {
            res.err = CodecError.OutputBufferTooSmall;
            return res;
        }
        let half_spf: i64 = spf >> 1;
        for c in nch {
            let cbase: i64 = c * WMA_MAX_FRAME_OUT_LEN * 2;
            for i in half_spf..spf {
                dec.frame_out[cbase + i] = 0.0;
            }
        }
        let w: i64 = wma_pro_write_interleaved(dec, 0, spf, out_f32, 0);
        dec.eof_done = true;
        res.frames_written = w;
        return res;
    }

    let ba: i64 = dec.block_align;
    guard pkt.len >= ba else {
        res.err = CodecError.NeedMoreInput;
        return res;
    }
    guard out_f32.len >= spf * out_ch else {
        res.err = CodecError.OutputBufferTooSmall;
        return res;
    }

    let buf: const u8[:] = pkt[0..ba];
    var pg:            BitReader = BitReader {};
    var total_written: i64       = 0;

    if !dec.pro_pkt_active {
        let seq_raw, ok_seq = pg.read_u32(buf, 4);
        let _skip2, ok_sk2 = pg.read_u32(buf, 2);
        let nbpf_raw, ok_nb = pg.read_u32(buf, dec.pro_log2_frame_size);
        guard ok_seq && ok_sk2 && ok_nb else {
            dec.pro_packet_loss = true;
            dec.pro_num_saved_bits = 0;
            res.err = CodecError.CorruptedBitstream;
            return res;
        }

        let seq_u8: u8 = seq_raw as! u8;
        if !dec.pro_packet_loss && (((dec.pro_pkt_seq + 1) & 0xF) != seq_u8) {
            dec.pro_packet_loss = true;
        }
        dec.pro_pkt_seq = seq_u8;

        var num_bits_prev: i64 = nbpf_raw;
        if num_bits_prev > 0 {
            let rem_pkt: i64 = pg.bits_remaining(buf);
            if num_bits_prev > rem_pkt {
                num_bits_prev = rem_pkt;
            }
            guard wma_pro_copy_bits_append(dec.pro_frame_data[..], dec.pro_num_saved_bits, pg, buf, num_bits_prev) else {
                dec.pro_num_saved_bits = 0;
                dec.pro_packet_loss = true;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
            if !dec.pro_packet_loss && dec.pro_num_saved_bits > dec.pro_frame_offset {
                let st: i32 = wma_pkt_decode_one_frame(dec, out_f32, total_written * out_ch, total_written);
                if st < 0 {
                    dec.pro_num_saved_bits = 0;
                    dec.pro_packet_loss = true;
                    res.err = CodecError.CorruptedBitstream;
                    return res;
                }
            }
        }
        if dec.pro_packet_loss {
            dec.pro_num_saved_bits = 0;
            dec.pro_frame_offset = 0;
            dec.pro_packet_loss = false;
        }
    } else if !dec.pro_pkt_in_tail {
        var rem_skip: i64 = dec.pro_pkt_bit_pos;
        while rem_skip > 0 {
            let chunk: i32 = if rem_skip > 24 { 24 } else { rem_skip as! i32 };
            let _, ok_sk = pg.read_u32(buf, chunk);
            guard ok_sk else {
                dec.pro_pkt_active = false;
                dec.pro_num_saved_bits = 0;
                dec.pro_packet_loss = true;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
            rem_skip -= chunk;
        }
    }

    if !dec.pro_pkt_in_tail {
        if dec.pro_len_prefix {
            while pg.bits_remaining(buf) > dec.pro_log2_frame_size {
                if (total_written + spf) * out_ch > out_f32.len {
                    dec.pro_pkt_active = true;
                    dec.pro_pkt_in_tail = false;
                    dec.pro_pkt_bit_pos = ba * 8 - pg.bits_remaining(buf);
                    res.frames_written = total_written;
                    return res;
                }
                if pg.bit_count < dec.pro_log2_frame_size {
                    pg.refill(buf);
                }
                let fsize: i64 = pg.peek_u32(dec.pro_log2_frame_size);
                if fsize <= 0 || fsize > pg.bits_remaining(buf) {
                    break;
                }
                dec.pro_frame_offset = 0;
                dec.pro_num_saved_bits = 0;
                guard wma_pro_copy_bits_append(dec.pro_frame_data[..], dec.pro_num_saved_bits, pg, buf, fsize) else {
                    dec.pro_pkt_active = false;
                    dec.pro_num_saved_bits = 0;
                    dec.pro_packet_loss = true;
                    res.err = CodecError.CorruptedBitstream;
                    return res;
                }
                let st: i32 = wma_pkt_decode_one_frame(dec, out_f32, total_written * out_ch, total_written);
                if st < 0 {
                    dec.pro_pkt_active = false;
                    dec.pro_num_saved_bits = 0;
                    dec.pro_packet_loss = true;
                    res.err = CodecError.CorruptedBitstream;
                    return res;
                }
            }
        }

        let tail_bits: i64 = pg.bits_remaining(buf);
        dec.pro_frame_offset = 0;
        dec.pro_num_saved_bits = 0;
        if tail_bits > 0 {
            guard wma_pro_copy_bits_append(dec.pro_frame_data[..], dec.pro_num_saved_bits, pg, buf, tail_bits) else {
                dec.pro_pkt_active = false;
                dec.pro_num_saved_bits = 0;
                res.err = CodecError.CorruptedBitstream;
                return res;
            }
        }
    }

    if !dec.pro_len_prefix && dec.pro_num_saved_bits > dec.pro_frame_offset {
        while dec.pro_num_saved_bits > dec.pro_frame_offset {
            if (total_written + spf) * out_ch > out_f32.len {
                wma_pkt_shift_tail(dec);
                dec.pro_pkt_active = true;
                dec.pro_pkt_in_tail = true;
                dec.pro_pkt_bit_pos = 0;
                res.frames_written = total_written;
                return res;
            }
            let saved_off: i64 = dec.pro_frame_offset;
            let st:        i32 = wma_pkt_decode_one_frame(dec, out_f32, total_written * out_ch, total_written);
            if st <= 0 {
                if st < 0 {
                    dec.pro_frame_offset = saved_off;
                }
                break;
            }
        }
        wma_pkt_shift_tail(dec);
    }

    dec.pro_pkt_active = false;
    dec.pro_pkt_in_tail = false;
    dec.pro_pkt_bit_pos = 0;
    res.bytes_consumed = ba;
    res.frames_written = total_written;
    return res;
}

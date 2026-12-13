// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation ADPCM audio decoders:
// - WAV IMA/DVI ADPCM (0x0011, 1..8 ch)
// - WAV Microsoft ADPCM (0x0002, 1..8 ch, standard + custom predictor coefficients)
// - Apple/QuickTime `ima4` IMA ADPCM (1..8 ch, 34 bytes/ch -> 64 frames/packet)
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero C shims, zero libm.
namespace kometa_codec;

import std;
import .types;

const ADPCM_MAX_CHANNELS:                i64 = 8;
const ADPCM_IMA_MAX_INDEX:               i32 = 88;
const ADPCM_MS_STD_COEF_COUNT:           i64 = 7;
const ADPCM_MS_MAX_COEFS:                i64 = 64;
const ADPCM_MS_MIN_DELTA:                i64 = 16;
const ADPCM_MS_MAX_DELTA:                i64 = 0x0FFF_FFFF;
const ADPCM_QT_IMA4_PACKET_BYTES_PER_CH: i64 = 34;
const ADPCM_QT_IMA4_SAMPLES_PER_PACKET:  i64 = 64;
const ADPCM_INV_I16:                     f32 = 1.0 / 32768.0;

// Standard IMA/DVI ADPCM step-index adjustment table indexed by 4-bit nibble.
const ADPCM_IMA_INDEX_TABLE: i8[16] = [
    -1, -1, -1, -1, 2, 4, 6, 8,
    -1, -1, -1, -1, 2, 4, 6, 8,
];

// Standard 89-entry IMA/DVI ADPCM quantizer step table.
const ADPCM_IMA_STEP_TABLE: u16[89] = [
    7, 8, 9, 10, 11, 12, 13, 14,
    16, 17, 19, 21, 23, 25, 28, 31,
    34, 37, 41, 45, 50, 55, 60, 66,
    73, 80, 88, 97, 107, 118, 130, 143,
    157, 173, 190, 209, 230, 253, 279, 307,
    337, 371, 408, 449, 494, 544, 598, 658,
    724, 796, 876, 963, 1060, 1166, 1282, 1411,
    1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
    3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484,
    7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794,
    32767,
];

// Standard Microsoft ADPCM delta adaptation table (fixed-point Q8) indexed by 4-bit nibble.
const ADPCM_MS_ADAPT_TABLE: i32[16] = [
    230, 230, 230, 230, 307, 409, 512, 614,
    768, 614, 512, 409, 307, 230, 230, 230,
];

// Standard 7 Microsoft ADPCM predictor coefficient pairs (`coeff1`, `coeff2` in Q8).
const ADPCM_MS_STD_COEFF1: i16[7] = [256, 512, 0, 192, 240, 460, 392];
const ADPCM_MS_STD_COEFF2: i16[7] = [0, -256, 0, 64, 0, -208, -232];

// Predictor coefficient pairs parsed from MS-ADPCM `fmt ` extra bytes (or standard defaults).
struct AdpcmMsCoefTable {
    count:  u16                     = 7,
    coeff1: i16[ADPCM_MS_MAX_COEFS] = [0; ADPCM_MS_MAX_COEFS],
    coeff2: i16[ADPCM_MS_MAX_COEFS] = [0; ADPCM_MS_MAX_COEFS],
}

// Continuous per-channel predictor/step state for QuickTime `ima4` packet streaming.
struct AdpcmImaQtState {
    predictor:  i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS],
    step_index: i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS],
    has_state:  bool                    = false,
}

// Resets QuickTime `ima4` predictor continuity state (call before decoding from start or after seek).
fn reset(st: AdpcmImaQtState&) {
    for c in 0..ADPCM_MAX_CHANNELS {
        st.predictor[c] = 0;
        st.step_index[c] = 0;
    }
    st.has_state = false;
}

// Returns the standard 7-entry Microsoft ADPCM predictor coefficient table.
fn adpcm_ms_default_coeffs() -> AdpcmMsCoefTable {
    var tbl = AdpcmMsCoefTable { count: ADPCM_MS_STD_COEF_COUNT as! u16, .. };
    for i in 0..ADPCM_MS_STD_COEF_COUNT {
        tbl.coeff1[i] = ADPCM_MS_STD_COEFF1[i];
        tbl.coeff2[i] = ADPCM_MS_STD_COEFF2[i];
    }
    return tbl;
}

// Parses `nNumCoef` and `(iCoeff1, iCoeff2)` pairs from `coef_bytes` into `AdpcmMsCoefTable`.
fn adpcm_ms_parse_coef_pairs(coef_bytes: const u8[:]) -> AdpcmMsCoefTable, CodecError {
    guard coef_bytes.len >= 2 else {
        return AdpcmMsCoefTable { .. }, CodecError.InvalidHeader;
    }
    let num_coef_u16 = codec_read_le_u16(coef_bytes, 0);
    let num_coef: i64 = num_coef_u16;
    guard num_coef >= 1 && num_coef <= ADPCM_MS_MAX_COEFS else {
        return AdpcmMsCoefTable { .. }, CodecError.InvalidHeader;
    }
    guard coef_bytes.len >= 2 + num_coef * 4 else {
        return AdpcmMsCoefTable { .. }, CodecError.InvalidHeader;
    }
    var tbl = AdpcmMsCoefTable { count: num_coef_u16, .. };
    for i in 0..num_coef {
        let off = 2 + i * 4;
        tbl.coeff1[i] = codec_read_le_u16(coef_bytes, off) as! i16;
        tbl.coeff2[i] = codec_read_le_u16(coef_bytes, off + 2) as! i16;
    }
    return tbl, CodecError.None;
}

// Parses MS-ADPCM `fmt ` extra bytes (`wSamplesPerBlock`, `wNumCoef`, and coefficient pairs).
//
// Example:
//   let coeffs, spb, err = adpcm_ms_parse_fmt_extra(fmt_extra_32b);
fn adpcm_ms_parse_fmt_extra(extra: const u8[:]) -> AdpcmMsCoefTable, u16, CodecError {
    guard extra.len >= 4 else {
        return AdpcmMsCoefTable { .. }, 0, CodecError.InvalidHeader;
    }
    let samples_per_block = codec_read_le_u16(extra, 0);
    guard samples_per_block >= 2 else {
        return AdpcmMsCoefTable { .. }, 0, CodecError.InvalidHeader;
    }
    let tbl, err = adpcm_ms_parse_coef_pairs(extra[2..]);
    guard err.ok() else {
        return AdpcmMsCoefTable { .. }, 0, err;
    }
    return tbl, samples_per_block, CodecError.None;
}

inline fn adpcm_clamp_i16(v: i32) -> i32 {
    if v < -32768 { return -32768; }
    if v > 32767 { return 32767; }
    return v;
}

inline fn adpcm_clamp_i64_to_i16(v: i64) -> i32 {
    if v < -32768 { return -32768; }
    if v > 32767 { return 32767; }
    return v as! i32;
}

inline fn adpcm_clamp_ima_index(idx: i32) -> i32 {
    if idx < 0 { return 0; }
    if idx > ADPCM_IMA_MAX_INDEX { return ADPCM_IMA_MAX_INDEX; }
    return idx;
}

inline fn adpcm_ima_step(predictor: i32&, step_index: i32&, nibble: u8) -> i16 {
    var idx = step_index;
    if idx < 0 { idx = 0; }
    if idx > ADPCM_IMA_MAX_INDEX { idx = ADPCM_IMA_MAX_INDEX; }
    let step: i32 = ADPCM_IMA_STEP_TABLE[idx];
    var diff: i32 = step >> 3;
    if (nibble & 4) != 0 { diff += step; }
    if (nibble & 2) != 0 { diff += step >> 1; }
    if (nibble & 1) != 0 { diff += step >> 2; }
    var pred = predictor;
    if (nibble & 8) != 0 {
        pred -= diff;
    } else {
        pred += diff;
    }
    pred = adpcm_clamp_i16(pred);
    let nib4 = nibble & 0x0F;
    let next_idx = idx + ADPCM_IMA_INDEX_TABLE[nib4];
    predictor = pred;
    step_index = adpcm_clamp_ima_index(next_idx);
    return pred as! i16;
}

inline fn adpcm_ms_step(
    s1:     i32&,
    s2:     i32&,
    delta:  i64&,
    coeff1: i32,
    coeff2: i32,
    nibble: u8,
) -> i16 {
    let nib4 = nibble & 0x0F;
    let num:        i64 = (s1 as i64) * coeff1 + (s2 as i64) * coeff2;
    let pred:       i64 = num / 256;
    let err_nibble: i64 = if nib4 >= 8 { (nib4 as i64) - 16 } else { nib4 };
    let cur = adpcm_clamp_i64_to_i16(pred + err_nibble * delta);
    s2 = s1;
    s1 = cur;
    var next_delta = (delta * ADPCM_MS_ADAPT_TABLE[nib4]) >> 8;
    if next_delta < ADPCM_MS_MIN_DELTA {
        next_delta = ADPCM_MS_MIN_DELTA;
    } else if next_delta > ADPCM_MS_MAX_DELTA {
        next_delta = ADPCM_MS_MAX_DELTA;
    }
    delta = next_delta;
    return cur as! i16;
}

// Computes maximum frames decodable from `blk_len` bytes of a WAV IMA ADPCM block (`0x0011`).
fn adpcm_ima_wav_block_frames(blk_len: i64, channels: i64, samples_per_block: i64) -> i64 {
    guard channels >= 1 && channels <= ADPCM_MAX_CHANNELS && samples_per_block >= 1 else { return 0; }
    let hdr_bytes = 4 * channels;
    guard blk_len >= hdr_bytes else { return 0; }
    let rem = blk_len - hdr_bytes;
    let raw_frames = if channels == 1 {
        1 + rem * 2
    } else {
        1 + (rem / (4 * channels)) * 8
    };
    return if raw_frames < samples_per_block { raw_frames } else { samples_per_block };
}

// Computes maximum frames decodable from `blk_len` bytes of a WAV MS-ADPCM block (`0x0002`).
fn adpcm_ms_block_frames(blk_len: i64, channels: i64, samples_per_block: i64) -> i64 {
    guard channels >= 1 && channels <= ADPCM_MAX_CHANNELS && samples_per_block >= 2 else { return 0; }
    let hdr_bytes = 7 * channels;
    guard blk_len >= hdr_bytes else { return 0; }
    let rem = blk_len - hdr_bytes;
    let raw_frames = 2 + (rem * 2) / channels;
    return if raw_frames < samples_per_block { raw_frames } else { samples_per_block };
}

checkfree fn adpcm_ima_wav_mono_kernel(
    blk:          const u8[:],
    total_frames: i64,
    start_frame:  i64,
    out_f32:      f32[:],
) {
    guard total_frames >= 1 && start_frame >= 0 && start_frame < total_frames else { return; }
    let frames_out = total_frames - start_frame;
    guard blk.len >= 4 && out_f32.len >= frames_out else { return; }

    var pred: i32 = codec_read_le_u16(blk, 0) as! i16;
    var idx:  i32 = adpcm_clamp_ima_index(blk[2]);

    if start_frame == 0 {
        guard out_f32.len >= 1 else { return; }
        out_f32[0] = pred * ADPCM_INV_I16;
    }

    var f:       i64 = 1;
    var pos:     i64 = 4;
    var out_pos: i64 = if start_frame == 0 { 1 } else { 0 };
    let blen = blk.len;
    while f < total_frames && pos < blen {
        let b = blk[pos];
        for half in 0..2 {
            if f >= total_frames {
                break;
            }
            let nib: u8 = if half == 0 { b & 0x0F } else { (b >> 4) & 0x0F };
            let s = adpcm_ima_step(pred, idx, nib);
            if f >= start_frame {
                guard out_pos >= 0 && out_pos < out_f32.len else { return; }
                out_f32[out_pos] = s * ADPCM_INV_I16;
                out_pos += 1;
            }
            f += 1;
        }
        pos += 1;
    }
}

checkfree fn adpcm_ima_wav_multi_kernel(
    blk:          const u8[:],
    channels:     i64,
    total_frames: i64,
    start_frame:  i64,
    out_f32:      f32[:],
) {
    guard channels >= 2 && channels <= ADPCM_MAX_CHANNELS else { return; }
    guard total_frames >= 1 && start_frame >= 0 && start_frame < total_frames else { return; }
    let frames_out = total_frames - start_frame;
    let hdr_bytes = 4 * channels;
    guard blk.len >= hdr_bytes && out_f32.len >= frames_out * channels else { return; }

    var pred: i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS];
    var idx:  i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS];
    for c in 0..channels {
        let off = c * 4;
        pred[c] = codec_read_le_u16(blk, off) as! i16;
        idx[c] = adpcm_clamp_ima_index(blk[off + 2]);
        if start_frame == 0 {
            guard c >= 0 && c < out_f32.len else { return; }
            out_f32[c] = pred[c] * ADPCM_INV_I16;
        }
    }

    var f:   i64 = 1;
    var pos: i64 = hdr_bytes;
    let blen = blk.len;
    while f < total_frames && pos + hdr_bytes <= blen {
        let take = if total_frames - f < 8 { total_frames - f } else { 8 };
        for c in 0..channels {
            let ch_off = pos + c * 4;
            var p = pred[c];
            var ix = idx[c];
            for j in 0..4 {
                let k = j * 2;
                if k >= take {
                    break;
                }
                let bi = ch_off + j;
                guard bi >= 0 && bi < blk.len else { return; }
                let b = blk[bi];
                let s0 = adpcm_ima_step(p, ix, b & 0x0F);
                let f0 = f + k;
                if f0 >= start_frame {
                    let oi0 = (f0 - start_frame) * channels + c;
                    guard oi0 >= 0 && oi0 < out_f32.len else { return; }
                    out_f32[oi0] = s0 * ADPCM_INV_I16;
                }
                let k1 = k + 1;
                if k1 < take {
                    let s1 = adpcm_ima_step(p, ix, (b >> 4) & 0x0F);
                    let f1 = f + k1;
                    if f1 >= start_frame {
                        let oi1 = (f1 - start_frame) * channels + c;
                        guard oi1 >= 0 && oi1 < out_f32.len else { return; }
                        out_f32[oi1] = s1 * ADPCM_INV_I16;
                    }
                }
            }
            pred[c] = p;
            idx[c] = ix;
        }
        f += take;
        pos += hdr_bytes;
    }
}

// Decodes up to `max_frames` frames starting at `start_frame` within one WAV IMA/DVI ADPCM (`0x0011`) block.
// Returns `(frames_written, err)`.
//
// Example:
//   let nf, err = adpcm_ima_wav_decode_block(blk, 2, 1017, 0, 1017, out_f32);
fn adpcm_ima_wav_decode_block(
    blk:               const u8[:],
    channels:          i64,
    samples_per_block: i64,
    start_frame:       i64,
    max_frames:        i64,
    out_f32:           f32[:],
) -> i64, CodecError {
    guard channels >= 1 && channels <= ADPCM_MAX_CHANNELS else {
        return 0, CodecError.UnsupportedChannelLayout;
    }
    guard samples_per_block >= 1 && start_frame >= 0 && max_frames >= 0 else {
        return 0, CodecError.InvalidHeader;
    }
    let hdr_bytes = 4 * channels;
    guard blk.len >= hdr_bytes else {
        return 0, CodecError.NeedMoreInput;
    }
    if max_frames == 0 {
        return 0, CodecError.None;
    }

    let blk_frames = adpcm_ima_wav_block_frames(blk.len, channels, samples_per_block);
    if start_frame >= blk_frames {
        return 0, CodecError.None;
    }
    let rem = blk_frames - start_frame;
    let take = if rem < max_frames { rem } else { max_frames };
    let total_to = start_frame + take;
    guard out_f32.len >= take * channels else {
        return 0, CodecError.OutputBufferTooSmall;
    }

    if channels == 1 {
        adpcm_ima_wav_mono_kernel(blk, total_to, start_frame, out_f32);
    } else {
        adpcm_ima_wav_multi_kernel(blk, channels, total_to, start_frame, out_f32);
    }
    return take, CodecError.None;
}

// Decodes one complete WAV IMA/DVI ADPCM (`0x0011`) block into interleaved `f32` samples.
fn adpcm_ima_wav_decode_block_f32(
    blk:               const u8[:],
    channels:          i64,
    samples_per_block: i64,
    out_f32:           f32[:],
) -> i64, CodecError {
    return adpcm_ima_wav_decode_block(blk, channels, samples_per_block, 0, samples_per_block, out_f32);
}

checkfree fn adpcm_ms_mono_kernel(
    blk:          const u8[:],
    c1:           i32,
    c2:           i32,
    delta_in:     i64,
    s1_in:        i32,
    s2_in:        i32,
    total_frames: i64,
    start_frame:  i64,
    out_f32:      f32[:],
) {
    guard total_frames >= 1 && start_frame >= 0 && start_frame < total_frames else { return; }
    let frames_out = total_frames - start_frame;
    guard blk.len >= 7 && out_f32.len >= frames_out else { return; }

    var delta = delta_in;
    var s1 = s1_in;
    var s2 = s2_in;

    if start_frame == 0 {
        guard out_f32.len >= 1 else { return; }
        out_f32[0] = s2 * ADPCM_INV_I16;
    }
    if start_frame <= 1 && total_frames >= 2 {
        let o1 = 1 - start_frame;
        guard o1 >= 0 && o1 < out_f32.len else { return; }
        out_f32[o1] = s1 * ADPCM_INV_I16;
    }

    var f:       i64 = 2;
    var pos:     i64 = 7;
    var out_pos: i64 = if start_frame == 0 { 2 } else if start_frame == 1 { 1 } else { 0 };
    let blen = blk.len;
    while f < total_frames && pos < blen {
        let b = blk[pos];
        for half in 0..2 {
            if f >= total_frames {
                break;
            }
            let nib: u8 = if half == 0 { (b >> 4) & 0x0F } else { b & 0x0F };
            let v = adpcm_ms_step(s1, s2, delta, c1, c2, nib);
            if f >= start_frame {
                guard out_pos >= 0 && out_pos < out_f32.len else { return; }
                out_f32[out_pos] = v * ADPCM_INV_I16;
                out_pos += 1;
            }
            f += 1;
        }
        pos += 1;
    }
}

checkfree fn adpcm_ms_stereo_kernel(
    blk:          const u8[:],
    c1_l:         i32,
    c2_l:         i32,
    c1_r:         i32,
    c2_r:         i32,
    delta_in_l:   i64,
    delta_in_r:   i64,
    s1_in_l:      i32,
    s1_in_r:      i32,
    s2_in_l:      i32,
    s2_in_r:      i32,
    total_frames: i64,
    start_frame:  i64,
    out_f32:      f32[:],
) {
    guard total_frames >= 1 && start_frame >= 0 && start_frame < total_frames else { return; }
    let frames_out = total_frames - start_frame;
    guard blk.len >= 14 && out_f32.len >= frames_out * 2 else { return; }

    var dl = delta_in_l;
    var dr = delta_in_r;
    var s1l = s1_in_l;
    var s1r = s1_in_r;
    var s2l = s2_in_l;
    var s2r = s2_in_r;

    if start_frame == 0 {
        guard out_f32.len >= 2 else { return; }
        out_f32[0] = s2l * ADPCM_INV_I16;
        out_f32[1] = s2r * ADPCM_INV_I16;
    }
    if start_frame <= 1 && total_frames >= 2 {
        let base = (1 - start_frame) * 2;
        guard base >= 0 && base + 1 < out_f32.len else { return; }
        out_f32[base] = s1l * ADPCM_INV_I16;
        out_f32[base + 1] = s1r * ADPCM_INV_I16;
    }

    var f:       i64 = 2;
    var pos:     i64 = 14;
    var out_pos: i64 = if start_frame == 0 { 4 } else if start_frame == 1 { 2 } else { 0 };
    let blen = blk.len;
    while f < total_frames && pos < blen {
        let b = blk[pos];
        let vl = adpcm_ms_step(s1l, s2l, dl, c1_l, c2_l, (b >> 4) & 0x0F);
        let vr = adpcm_ms_step(s1r, s2r, dr, c1_r, c2_r, b & 0x0F);
        if f >= start_frame {
            guard out_pos >= 0 && out_pos + 1 < out_f32.len else { return; }
            out_f32[out_pos] = vl * ADPCM_INV_I16;
            out_f32[out_pos + 1] = vr * ADPCM_INV_I16;
            out_pos += 2;
        }
        f += 1;
        pos += 1;
    }
}

checkfree fn adpcm_ms_multi_kernel(
    blk:          const u8[:],
    channels:     i64,
    coeffs:       const AdpcmMsCoefTable&,
    total_frames: i64,
    start_frame:  i64,
    out_f32:      f32[:],
) {
    guard channels >= 3 && channels <= ADPCM_MAX_CHANNELS else { return; }
    guard total_frames >= 1 && start_frame >= 0 && start_frame < total_frames else { return; }
    let frames_out = total_frames - start_frame;
    let hdr_bytes = 7 * channels;
    guard blk.len >= hdr_bytes && out_f32.len >= frames_out * channels else { return; }

    var c1:    i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS];
    var c2:    i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS];
    var delta: i64[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS];
    var s1:    i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS];
    var s2:    i32[ADPCM_MAX_CHANNELS] = [0; ADPCM_MAX_CHANNELS];
    let n_coef: i64 = coeffs.count;
    guard n_coef >= 1 && n_coef <= ADPCM_MS_MAX_COEFS else { return; }

    for c in 0..channels {
        let pidx: i64 = blk[c];
        guard pidx >= 0 && pidx < n_coef else { return; }
        c1[c] = coeffs.coeff1[pidx];
        c2[c] = coeffs.coeff2[pidx];
        let od = channels + c * 2;
        let o1 = channels * 3 + c * 2;
        let o2 = channels * 5 + c * 2;
        guard od >= 0 && od + 1 < blk.len && o1 >= 0 && o1 + 1 < blk.len && o2 >= 0 && o2 + 1 < blk.len else {
            return;
        }
        let d_lo:   u16 = blk[od];
        let d_hi:   u16 = blk[od + 1];
        let s1_lo:  u16 = blk[o1];
        let s1_hi:  u16 = blk[o1 + 1];
        let s2_lo:  u16 = blk[o2];
        let s2_hi:  u16 = blk[o2 + 1];
        let d_u16:  u16 = d_lo | (d_hi << 8);
        let s1_u16: u16 = s1_lo | (s1_hi << 8);
        let s2_u16: u16 = s2_lo | (s2_hi << 8);
        delta[c] = d_u16 as! i16;
        s1[c] = s1_u16 as! i16;
        s2[c] = s2_u16 as! i16;
        if start_frame == 0 {
            guard c >= 0 && c < out_f32.len else { return; }
            out_f32[c] = s2[c] * ADPCM_INV_I16;
        }
        if start_frame <= 1 && total_frames >= 2 {
            let out_i = (1 - start_frame) * channels + c;
            guard out_i >= 0 && out_i < out_f32.len else { return; }
            out_f32[out_i] = s1[c] * ADPCM_INV_I16;
        }
    }

    var f:       i64 = 2;
    var ch_cur:  i64 = 0;
    var pos:     i64 = hdr_bytes;
    var out_pos: i64 = if start_frame == 0 { channels * 2 } else if start_frame == 1 { channels } else { 0 };
    let blen = blk.len;
    while f < total_frames && pos < blen {
        let b = blk[pos];
        for half in 0..2 {
            if f >= total_frames {
                break;
            }
            guard ch_cur >= 0 && ch_cur < ADPCM_MAX_CHANNELS else { return; }
            let nib: u8 = if half == 0 { (b >> 4) & 0x0F } else { b & 0x0F };
            let v = adpcm_ms_step(s1[ch_cur], s2[ch_cur], delta[ch_cur], c1[ch_cur], c2[ch_cur], nib);
            if f >= start_frame {
                guard out_pos >= 0 && out_pos < out_f32.len else { return; }
                out_f32[out_pos] = v * ADPCM_INV_I16;
                out_pos += 1;
            }
            ch_cur += 1;
            if ch_cur == channels {
                ch_cur = 0;
                f += 1;
            }
        }
        pos += 1;
    }
}

// Decodes up to `max_frames` frames starting at `start_frame` within one WAV Microsoft ADPCM (`0x0002`) block.
// Rejects out-of-range `blockPredictor` indices fail-closed with `CodecError.CorruptedBitstream`.
//
// Example:
//   let nf, err = adpcm_ms_decode_block(blk, 2, 1012, coeffs, 0, 1012, out_f32);
fn adpcm_ms_decode_block(
    blk:               const u8[:],
    channels:          i64,
    samples_per_block: i64,
    coeffs:            const AdpcmMsCoefTable&,
    start_frame:       i64,
    max_frames:        i64,
    out_f32:           f32[:],
) -> i64, CodecError {
    guard channels >= 1 && channels <= ADPCM_MAX_CHANNELS else {
        return 0, CodecError.UnsupportedChannelLayout;
    }
    guard samples_per_block >= 2 && start_frame >= 0 && max_frames >= 0 else {
        return 0, CodecError.InvalidHeader;
    }
    let n_coef: i64 = coeffs.count;
    guard n_coef >= 1 && n_coef <= ADPCM_MS_MAX_COEFS else {
        return 0, CodecError.InvalidHeader;
    }
    let hdr_bytes = 7 * channels;
    guard blk.len >= hdr_bytes else {
        return 0, CodecError.NeedMoreInput;
    }
    for c in 0..channels {
        guard blk[c] < n_coef else {
            return 0, CodecError.CorruptedBitstream;
        }
    }
    if max_frames == 0 {
        return 0, CodecError.None;
    }

    let blk_frames = adpcm_ms_block_frames(blk.len, channels, samples_per_block);
    if start_frame >= blk_frames {
        return 0, CodecError.None;
    }
    let rem = blk_frames - start_frame;
    let take = if rem < max_frames { rem } else { max_frames };
    let total_to = start_frame + take;
    guard out_f32.len >= take * channels else {
        return 0, CodecError.OutputBufferTooSmall;
    }

    if channels == 1 {
        let p0:     i64 = blk[0];
        let delta0: i64 = codec_read_le_u16(blk, 1) as! i16;
        let s1_0:   i32 = codec_read_le_u16(blk, 3) as! i16;
        let s2_0:   i32 = codec_read_le_u16(blk, 5) as! i16;
        adpcm_ms_mono_kernel(
            blk,
            coeffs.coeff1[p0],
            coeffs.coeff2[p0],
            delta0,
            s1_0,
            s2_0,
            total_to,
            start_frame,
            out_f32,
        );
    } else if channels == 2 {
        let pl:  i64 = blk[0];
        let pr:  i64 = blk[1];
        let dl:  i64 = codec_read_le_u16(blk, 2) as! i16;
        let dr:  i64 = codec_read_le_u16(blk, 4) as! i16;
        let s1l: i32 = codec_read_le_u16(blk, 6) as! i16;
        let s1r: i32 = codec_read_le_u16(blk, 8) as! i16;
        let s2l: i32 = codec_read_le_u16(blk, 10) as! i16;
        let s2r: i32 = codec_read_le_u16(blk, 12) as! i16;
        adpcm_ms_stereo_kernel(
            blk,
            coeffs.coeff1[pl],
            coeffs.coeff2[pl],
            coeffs.coeff1[pr],
            coeffs.coeff2[pr],
            dl,
            dr,
            s1l,
            s1r,
            s2l,
            s2r,
            total_to,
            start_frame,
            out_f32,
        );
    } else {
        adpcm_ms_multi_kernel(blk, channels, coeffs, total_to, start_frame, out_f32);
    }
    return take, CodecError.None;
}

// Decodes one complete WAV Microsoft ADPCM (`0x0002`) block into interleaved `f32` samples.
fn adpcm_ms_decode_block_f32(
    blk:               const u8[:],
    channels:          i64,
    samples_per_block: i64,
    coeffs:            const AdpcmMsCoefTable&,
    out_f32:           f32[:],
) -> i64, CodecError {
    return adpcm_ms_decode_block(blk, channels, samples_per_block, coeffs, 0, samples_per_block, out_f32);
}

checkfree fn adpcm_ima_qt_kernel(
    st:       AdpcmImaQtState&,
    pkt:      const u8[:],
    channels: i64,
    out_f32:  f32[:],
) {
    guard channels >= 1 && channels <= ADPCM_MAX_CHANNELS else { return; }
    guard pkt.len >= channels * ADPCM_QT_IMA4_PACKET_BYTES_PER_CH else { return; }
    guard out_f32.len >= channels * ADPCM_QT_IMA4_SAMPLES_PER_PACKET else { return; }

    for c in 0..channels {
        let ch_off = c * ADPCM_QT_IMA4_PACKET_BYTES_PER_CH;
        let hdr = codec_read_be_u16(pkt, ch_off);
        let raw_idx:  i32 = hdr & 0x007F;
        let pred_hdr: i32 = (hdr & 0xFF80) as! i16;

        var pred = if st.has_state { st.predictor[c] } else { pred_hdr };
        let diff = pred_hdr - pred;
        if !st.has_state || diff < -0x7F || diff > 0x7F {
            pred = pred_hdr;
        }
        var idx = adpcm_clamp_ima_index(raw_idx);

        var out_pos = c;
        let stride = channels * 2;
        for j in 0..32 {
            let b = pkt[ch_off + 2 + j];
            let s0 = adpcm_ima_step(pred, idx, b & 0x0F);
            let s1 = adpcm_ima_step(pred, idx, (b >> 4) & 0x0F);
            let p1 = out_pos + channels;
            guard out_pos >= 0 && out_pos < out_f32.len && p1 >= 0 && p1 < out_f32.len else { return; }
            out_f32[out_pos] = s0 * ADPCM_INV_I16;
            out_f32[p1] = s1 * ADPCM_INV_I16;
            out_pos += stride;
        }
        st.predictor[c] = pred;
        st.step_index[c] = idx;
    }
    st.has_state = true;
}

// Decodes one Apple/QuickTime `ima4` packet (`34 * channels` bytes -> `64` interleaved `f32` frames).
// Maintains 7-bit sub-LSB predictor continuity in `st` across sequential packets.
//
// Example:
//   var st = AdpcmImaQtState { .. };
//   let nf, err = adpcm_ima_qt_decode_packet(st, pkt, 2, out_f32);
fn adpcm_ima_qt_decode_packet(
    st:       AdpcmImaQtState&,
    pkt:      const u8[:],
    channels: i64,
    out_f32:  f32[:],
) -> i64, CodecError {
    guard channels >= 1 && channels <= ADPCM_MAX_CHANNELS else {
        return 0, CodecError.UnsupportedChannelLayout;
    }
    guard pkt.len >= channels * ADPCM_QT_IMA4_PACKET_BYTES_PER_CH else {
        return 0, CodecError.NeedMoreInput;
    }
    guard out_f32.len >= channels * ADPCM_QT_IMA4_SAMPLES_PER_PACKET else {
        return 0, CodecError.OutputBufferTooSmall;
    }
    adpcm_ima_qt_kernel(st, pkt, channels, out_f32);
    return ADPCM_QT_IMA4_SAMPLES_PER_PACKET, CodecError.None;
}

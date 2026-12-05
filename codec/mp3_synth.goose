// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose MP3 Layer III signal reconstruction: requantization, MS/IS stereo,
// short-block reordering, antialiasing, 36/12-point IMDCT, and 32-subband polyphase synthesis.
// Zero heap allocations, zero libm, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .mp3_tables;

const MP3_GRANULE_SAMPLES: i64 = 576;
const MP3_SUBBANDS:        i64 = 32;
const MP3_SLOTS:           i64 = 18;
const MP3_SYNTH_RING_LEN:  i64 = 1024;
const MP3_SYNTH_RING_MASK: i64 = 1023;
const MP3_INV_SQRT2:       f32 = 0.7071067811865475;

// Granule requantization and window parameters passed into synthesis helpers.
struct Mp3GranuleSpec {
    sr_idx:         i64   = 0,
    global_gain:    i32   = 0,
    block_type:     u8    = 0,
    mixed_block:    bool  = false,
    preflag:        bool  = false,
    scalefac_scale: u8    = 0,
    subblock_gain:  u8[3] = [0; 3],
}

// Joint-stereo decoding parameters for one granule pair.
struct Mp3StereoSpec {
    sr_idx:          i64  = 0,
    is_mpeg1:        bool = true,
    ms_stereo:       bool = false,
    is_stereo:       bool = false,
    intensity_scale: u8   = 0,
    block_type:      u8   = 0,
    mixed_block:     bool = false,
    rzero_ch1:       i64  = 0,
}

// Computes exact `|v|^(4/3)` with sign preservation.
// Uses the static `MP3_POW43` LUT for `0..512` (>99.5% of lines) and 4 Halley cube-root steps above 512.
inline fn mp3_pow43_signed(v: i32) -> f32 {
    if v == 0 {
        return 0.0;
    }
    let neg = v < 0;
    let a = if neg { -v } else { v };
    var mag: f32 = 0.0;
    if a <= 512 {
        mag = MP3_POW43[a];
    } else {
        let x: f64 = a;
        var y: f64 = if a < 2048 { 10.0 } else { 16.0 };
        for _ in 4 {
            let y3 = y * y * y;
            y = y * (y3 + 2.0 * x) / (2.0 * y3 + x);
        }
        mag = (x * y) as f32;
    }
    return if neg { -mag } else { mag };
}

// Looks up `2^(0.25 * exp_quarter)` from `MP3_GAIN_POW2`, clamping safely on extreme underflow/overflow.
inline fn mp3_gain_pow2(exp_quarter: i32) -> f32 {
    let idx = exp_quarter + MP3_GAIN_BIAS;
    if idx < 0 {
        return 0.0;
    }
    if idx >= 449 {
        return MP3_GAIN_POW2[448];
    }
    return MP3_GAIN_POW2[idx];
}

// Returns the number of long scalefactor bands before the 36-line mixed-block switch point.
inline fn mp3_mixed_long_sfb_count(sr_idx: i64) -> i64 {
    if sr_idx < 3 {
        return 8;
    }
    if sr_idx == 8 {
        return 3;
    }
    return 6;
}

// Returns the starting short-block sfb index for mixed blocks (`3` for all rates except 8 kHz -> `1`).
inline fn mp3_mixed_short_sfb_start(sr_idx: i64) -> i64 {
    if sr_idx == 8 {
        return 1;
    }
    return 3;
}

// Requantizes 576 decoded Huffman integers `is_buf` into floating-point spectral lines `xr`.
fn mp3_requantize_granule(
    spec:     const Mp3GranuleSpec&,
    sf_long:  const u8[:],
    sf_short: const u8[:],
    is_buf:   const i32[:],
    rzero:    i64,
    xr:       f32[:],
) {
    guard is_buf.len >= MP3_GRANULE_SAMPLES && xr.len >= MP3_GRANULE_SAMPLES else { return; }
    guard sf_long.len >= 23 && sf_short.len >= 39 else { return; }
    let sr = clamp(spec.sr_idx, 0, 8);
    let sf_shift: i32 = if spec.scalefac_scale != 0 { 4 } else { 2 };
    let base_exp: i32 = spec.global_gain - 210;
    let limit = clamp(rzero, 0, MP3_GRANULE_SAMPLES);

    for i in MP3_GRANULE_SAMPLES {
        xr[i] = 0.0;
    }

    if spec.block_type != 2 {
        // Pure long block (normal, start, or stop).
        let long_base = sr * 23;
        for sfb in 22 {
            let s0: i64 = MP3_SFB_LONG[long_base + sfb];
            let s1: i64 = MP3_SFB_LONG[long_base + sfb + 1];
            if s0 >= limit {
                break;
            }
            let end = min(s1, limit);
            var sf_val: i32 = sf_long[sfb];
            if spec.preflag {
                sf_val += MP3_PRETAB[sfb];
            }
            let gain = mp3_gain_pow2(base_exp - sf_shift * sf_val);
            for i in s0..end {
                let q = is_buf[i];
                if q != 0 {
                    xr[i] = mp3_pow43_signed(q) * gain;
                }
            }
        }
        return;
    }

    // Short or mixed block (`block_type == 2`).
    var line:      i64 = 0;
    var sfb_start: i64 = 0;

    if spec.mixed_block {
        let long_base = sr * 23;
        let long_bands = mp3_mixed_long_sfb_count(sr);
        for sfb in long_bands {
            let s0: i64 = MP3_SFB_LONG[long_base + sfb];
            let s1: i64 = MP3_SFB_LONG[long_base + sfb + 1];
            if s0 >= limit {
                line = 36;
                break;
            }
            let end = min(s1, limit);
            var sf_val: i32 = sf_long[sfb];
            if spec.preflag {
                sf_val += MP3_PRETAB[sfb];
            }
            let gain = mp3_gain_pow2(base_exp - sf_shift * sf_val);
            for i in s0..end {
                let q = is_buf[i];
                if q != 0 {
                    xr[i] = mp3_pow43_signed(q) * gain;
                }
            }
            line = s1;
        }
        sfb_start = mp3_mixed_short_sfb_start(sr);
    }

    let short_base = sr * 14;
    for sfb in sfb_start..13 {
        var b0: i64 = MP3_SFB_SHORT[short_base + sfb];
        let b1: i64 = MP3_SFB_SHORT[short_base + sfb + 1];
        // MPEG-2.5 8 kHz mixed block switches at 12 lines/window, splitting short sfb 1 (8..16 -> 12..16).
        if spec.mixed_block && sr == 8 && sfb == 1 {
            b0 = 12;
        }
        let width = b1 - b0;
        for win in 3 {
            let sub_g: i32 = spec.subblock_gain[win];
            let sf_v:  i32 = sf_short[win * 13 + sfb];
            let gain = mp3_gain_pow2(base_exp - 8 * sub_g - sf_shift * sf_v);
            for k in width {
                if line >= limit {
                    return;
                }
                let q = is_buf[line];
                if q != 0 {
                    xr[line] = mp3_pow43_signed(q) * gain;
                }
                line += 1;
            }
        }
    }
}

// Applies intensity stereo scaling to one contiguous spectral range `[s0, s1)`.
fn mp3_apply_is_band(
    spec:    const Mp3StereoSpec&,
    pos:     u8,
    illegal: u8,
    s0:      i64,
    s1:      i64,
    xr0:     f32[:],
    xr1:     f32[:],
) {
    if spec.is_mpeg1 {
        if pos < 7 {
            let p: i64 = pos;
            let kl = MP3_IS_RATIO_V1[p * 2];
            let kr = MP3_IS_RATIO_V1[p * 2 + 1];
            for i in s0..s1 {
                let v = xr0[i];
                xr0[i] = v * kl;
                xr1[i] = v * kr;
            }
            return;
        }
    } else if pos != illegal {
        let p: i64 = pos;
        if p == 0 {
            for i in s0..s1 {
                xr1[i] = xr0[i];
            }
            return;
        }
        let k = min((p + 1) >> 1, 31);
        let tbl_off: i64 = if spec.intensity_scale != 0 { 32 } else { 0 };
        let g = MP3_IS_POW_V2[tbl_off + k];
        if (p & 1) == 1 {
            for i in s0..s1 {
                let v = xr0[i];
                xr0[i] = v * g;
                xr1[i] = v;
            }
        } else {
            for i in s0..s1 {
                let v = xr0[i];
                xr0[i] = v;
                xr1[i] = v * g;
            }
        }
        return;
    }

    // Illegal intensity position falls back to MS stereo (if enabled) or untouched L/R.
    if spec.ms_stereo {
        for i in s0..s1 {
            let m = xr0[i];
            let s = xr1[i];
            xr0[i] = (m + s) * MP3_INV_SQRT2;
            xr1[i] = (m - s) * MP3_INV_SQRT2;
        }
    }
}

// Applies Joint Stereo (MS and/or MPEG-1/MPEG-2 Intensity Stereo) in-place before short-block reordering.
fn mp3_stereo_process(
    spec:            const Mp3StereoSpec&,
    sf_long_ch1:     const u8[:],
    sf_short_ch1:    const u8[:],
    sf_illegal_long: const u8[:],
    sf_illegal_sh:   const u8[:],
    xr0:             f32[:],
    xr1:             f32[:],
) {
    guard spec.ms_stereo || spec.is_stereo else { return; }
    guard xr0.len >= MP3_GRANULE_SAMPLES && xr1.len >= MP3_GRANULE_SAMPLES else { return; }
    guard sf_long_ch1.len >= 23 && sf_short_ch1.len >= 39 else { return; }
    guard sf_illegal_long.len >= 23 && sf_illegal_sh.len >= 39 else { return; }

    let sr = clamp(spec.sr_idx, 0, 8);

    // Fast path: MS stereo only, no intensity stereo.
    if !spec.is_stereo {
        for i in MP3_GRANULE_SAMPLES {
            let m = xr0[i];
            let s = xr1[i];
            xr0[i] = (m + s) * MP3_INV_SQRT2;
            xr1[i] = (m - s) * MP3_INV_SQRT2;
        }
        return;
    }

    if spec.block_type != 2 {
        let long_base = sr * 23;
        // Find the first long sfb where channel 1 has no coded lines (`s0 >= rzero_ch1`).
        var is_sfb: i64 = 22;
        for sfb in 22 {
            let s0: i64 = MP3_SFB_LONG[long_base + sfb];
            if s0 >= spec.rzero_ch1 {
                is_sfb = sfb;
                break;
            }
        }
        let ms_end: i64 = MP3_SFB_LONG[long_base + is_sfb];
        if spec.ms_stereo {
            for i in ms_end {
                let m = xr0[i];
                let s = xr1[i];
                xr0[i] = (m + s) * MP3_INV_SQRT2;
                xr1[i] = (m - s) * MP3_INV_SQRT2;
            }
        }
        for sfb in is_sfb..22 {
            let s0: i64 = MP3_SFB_LONG[long_base + sfb];
            let s1: i64 = MP3_SFB_LONG[long_base + sfb + 1];
            mp3_apply_is_band(spec, sf_long_ch1[sfb], sf_illegal_long[sfb], s0, s1, xr0, xr1);
        }
        return;
    }

    // Short or mixed block with Intensity Stereo: each of the 3 short windows has its own IS bound.
    var win_last_sfb: i64[3] = [-1, -1, -1];
    var line:         i64    = if spec.mixed_block { 36 } else { 0 };
    let sfb_start = if spec.mixed_block { mp3_mixed_short_sfb_start(sr) } else { 0 };
    let short_base = sr * 14;

    // Pass 1: find the highest short sfb containing a non-zero ch1 line for each window.
    var scan_line = line;
    for sfb in sfb_start..13 {
        var b0: i64 = MP3_SFB_SHORT[short_base + sfb];
        let b1: i64 = MP3_SFB_SHORT[short_base + sfb + 1];
        if spec.mixed_block && sr == 8 && sfb == 1 {
            b0 = 12;
        }
        let width = b1 - b0;
        for win in 3 {
            for k in width {
                if scan_line < spec.rzero_ch1 && xr1[scan_line] != 0.0 {
                    win_last_sfb[win] = sfb;
                }
                scan_line += 1;
            }
        }
    }

    // Handle long portion of mixed blocks (lines 0..36).
    if spec.mixed_block {
        let any_short_nz = win_last_sfb[0] >= 0 || win_last_sfb[1] >= 0 || win_last_sfb[2] >= 0;
        let long_base = sr * 23;
        let long_bands = mp3_mixed_long_sfb_count(sr);
        var is_long_sfb = long_bands;
        if !any_short_nz {
            for sfb in long_bands {
                let s0: i64 = MP3_SFB_LONG[long_base + sfb];
                if s0 >= spec.rzero_ch1 {
                    is_long_sfb = sfb;
                    break;
                }
            }
        }
        let ms_end: i64 = MP3_SFB_LONG[long_base + is_long_sfb];
        if spec.ms_stereo {
            for i in ms_end {
                let m = xr0[i];
                let s = xr1[i];
                xr0[i] = (m + s) * MP3_INV_SQRT2;
                xr1[i] = (m - s) * MP3_INV_SQRT2;
            }
        }
        for sfb in is_long_sfb..long_bands {
            let s0: i64 = MP3_SFB_LONG[long_base + sfb];
            let s1: i64 = MP3_SFB_LONG[long_base + sfb + 1];
            mp3_apply_is_band(spec, sf_long_ch1[sfb], sf_illegal_long[sfb], s0, s1, xr0, xr1);
        }
    }

    // Pass 2: apply MS or IS to each `(sfb, win)` in the short region.
    for sfb in sfb_start..13 {
        var b0: i64 = MP3_SFB_SHORT[short_base + sfb];
        let b1: i64 = MP3_SFB_SHORT[short_base + sfb + 1];
        if spec.mixed_block && sr == 8 && sfb == 1 {
            b0 = 12;
        }
        let width = b1 - b0;
        for win in 3 {
            let s0 = line;
            let s1 = line + width;
            line = s1;
            if sfb > win_last_sfb[win] {
                let idx = win * 13 + sfb;
                mp3_apply_is_band(spec, sf_short_ch1[idx], sf_illegal_sh[idx], s0, s1, xr0, xr1);
            } else if spec.ms_stereo {
                for i in s0..s1 {
                    let m = xr0[i];
                    let s = xr1[i];
                    xr0[i] = (m + s) * MP3_INV_SQRT2;
                    xr1[i] = (m - s) * MP3_INV_SQRT2;
                }
            }
        }
    }
}

// Reorders short-block lines from `(sfb, win, k)` Huffman order into `(subband, win*6 + offset)` IMDCT order.
fn mp3_reorder_short(sr_idx: i64, mixed_block: bool, xr: f32[:]) {
    guard xr.len >= MP3_GRANULE_SAMPLES else { return; }
    let sr = clamp(sr_idx, 0, 8);
    var tmp: f32[576] = [0.0; 576];
    let short_base = sr * 14;

    var src_idx:   i64 = 0;
    var sfb_start: i64 = 0;
    if mixed_block {
        for i in 36 {
            tmp[i] = xr[i];
        }
        src_idx = 36;
        sfb_start = mp3_mixed_short_sfb_start(sr);
    }

    for sfb in sfb_start..13 {
        var b0: i64 = MP3_SFB_SHORT[short_base + sfb];
        let b1: i64 = MP3_SFB_SHORT[short_base + sfb + 1];
        if mixed_block && sr == 8 && sfb == 1 {
            b0 = 12;
        }
        let width = b1 - b0;
        for win in 3 {
            for k in width {
                let freq = b0 + k;
                let sb = freq / 6;
                let pos = freq - sb * 6;
                let dst = sb * 18 + win * 6 + pos;
                tmp[dst] = xr[src_idx];
                src_idx += 1;
            }
        }
    }

    for i in MP3_GRANULE_SAMPLES {
        xr[i] = tmp[i];
    }
}

// Applies ISO 11172-3 antialiasing butterflies across `num_subbands` adjacent subbands (32 for long, 2 for mixed).
checkfree fn mp3_antialias(xr: f32[:], num_subbands: i64) {
    guard xr.len >= MP3_GRANULE_SAMPLES else { return; }
    let pairs = clamp(num_subbands - 1, 0, 31);
    for sb in pairs {
        let base = (sb + 1) * 18;
        for i in 8 {
            let lo = base - 1 - i;
            let hi = base + i;
            let a = xr[lo];
            let b = xr[hi];
            let cs = MP3_AA_CS[i];
            let ca = MP3_AA_CA[i];
            xr[lo] = a * cs - b * ca;
            xr[hi] = b * cs + a * ca;
        }
    }
}

// Runs the 36-point IMDCT (normal/start/stop) on one 18-sample subband, applying window and overlap-add.
checkfree fn mp3_imdct36_subband(
    in_sb:   const f32[:],
    in_off:  i64,
    win_idx: i64,
    overlap: f32[:],
    ov_off:  i64,
    out_sb:  f32[:],
    out_off: i64,
    invert:  bool,
) {
    guard in_off >= 0 && in_off + 18 <= in_sb.len else { return; }
    guard ov_off >= 0 && ov_off + 18 <= overlap.len else { return; }
    guard out_off >= 0 && out_off + 18 <= out_sb.len else { return; }
    let w_off = clamp(win_idx, 0, 3) * 36;

    var raw: f32[36] = [0.0; 36];
    // Compute first quadrant (0..8) and mirror to (9..17) via x[9+j] = -x[8-j].
    for r in 9 {
        let row_off = r * 18;
        var sum: f32 = 0.0;
        for k in 18 {
            sum += in_sb[in_off + k] * MP3_IMDCT_COS36[row_off + k];
        }
        raw[r] = sum;
        raw[17 - r] = -sum;
    }
    // Compute third quadrant (18..26) and mirror to (27..35) via x[27+j] = +x[26-j].
    for r in 9 {
        let row_off = (9 + r) * 18;
        var sum: f32 = 0.0;
        for k in 18 {
            sum += in_sb[in_off + k] * MP3_IMDCT_COS36[row_off + k];
        }
        raw[18 + r] = sum;
        raw[35 - r] = sum;
    }

    for i in 18 {
        var sample = raw[i] * MP3_IMDCT_WIN[w_off + i] + overlap[ov_off + i];
        if invert && (i & 1) == 1 {
            sample = -sample;
        }
        out_sb[out_off + i] = sample;
        overlap[ov_off + i] = raw[18 + i] * MP3_IMDCT_WIN[w_off + 18 + i];
    }
}

// Runs 3 overlapped 12-point short-block IMDCTs on one 18-sample subband, applying overlap-add.
checkfree fn mp3_imdct12_subband(
    in_sb:   const f32[:],
    in_off:  i64,
    overlap: f32[:],
    ov_off:  i64,
    out_sb:  f32[:],
    out_off: i64,
    invert:  bool,
) {
    guard in_off >= 0 && in_off + 18 <= in_sb.len else { return; }
    guard ov_off >= 0 && ov_off + 18 <= overlap.len else { return; }
    guard out_off >= 0 && out_off + 18 <= out_sb.len else { return; }

    var acc: f32[36] = [0.0; 36];
    for win in 3 {
        let win_in = in_off + win * 6;
        let win_dst = 6 + win * 6;
        var raw: f32[12] = [0.0; 12];
        for r in 3 {
            let row_off = r * 6;
            var sum: f32 = 0.0;
            for k in 6 {
                sum += in_sb[win_in + k] * MP3_IMDCT_COS12[row_off + k];
            }
            raw[r] = sum;
            raw[5 - r] = -sum;
        }
        for r in 3 {
            let row_off = (3 + r) * 6;
            var sum: f32 = 0.0;
            for k in 6 {
                sum += in_sb[win_in + k] * MP3_IMDCT_COS12[row_off + k];
            }
            raw[6 + r] = sum;
            raw[11 - r] = sum;
        }
        for i in 12 {
            acc[win_dst + i] += raw[i] * MP3_IMDCT_WIN[72 + i];
        }
    }

    for i in 18 {
        var sample = acc[i] + overlap[ov_off + i];
        if invert && (i & 1) == 1 {
            sample = -sample;
        }
        out_sb[out_off + i] = sample;
        overlap[ov_off + i] = acc[18 + i];
    }
}

// Runs hybrid IMDCT + overlap-add + frequency inversion across all 32 subbands of one granule channel.
checkfree fn mp3_hybrid_imdct(
    block_type:  u8,
    mixed_block: bool,
    xr:          const f32[:],
    overlap:     f32[:],
    out_sb:      f32[:],
) {
    guard xr.len >= MP3_GRANULE_SAMPLES && overlap.len >= MP3_GRANULE_SAMPLES && out_sb.len >= MP3_GRANULE_SAMPLES else {
        return;
    }
    let bt: i64 = block_type;
    for sb in MP3_SUBBANDS {
        let off = sb * MP3_SLOTS;
        let invert = (sb & 1) == 1;
        if bt == 2 && (!mixed_block || sb >= 2) {
            mp3_imdct12_subband(xr, off, overlap, off, out_sb, off, invert);
        } else {
            let win_idx: i64 = if bt == 2 { 0 } else { bt };
            mp3_imdct36_subband(xr, off, win_idx, overlap, off, out_sb, off, invert);
        }
    }
}

// Runs the ISO 11172-3 32-subband polyphase synthesis filterbank across 18 time slots (576 output samples).
// Writes channel `ch_idx` directly into interleaved `out_pcm` with stride `ch_stride` (1 = mono, 2 = stereo).
checkfree fn mp3_synth_polyphase(
    sb_buf:    const f32[:],
    v_buf:     f32[:],
    v_pos:     i64&,
    out_pcm:   f32[:],
    ch_idx:    i64,
    ch_stride: i64,
) {
    guard sb_buf.len >= MP3_GRANULE_SAMPLES && v_buf.len >= MP3_SYNTH_RING_LEN else { return; }
    guard ch_stride == 1 || ch_stride == 2 else { return; }
    guard ch_idx == 0 || (ch_stride == 2 && ch_idx == 1) else { return; }

    var pos = v_pos & MP3_SYNTH_RING_MASK;
    var slot_in:  f32[32];
    var mono_out: f32[576];

    for ss in MP3_SLOTS {
        for sb in MP3_SUBBANDS {
            slot_in[sb] = sb_buf[sb * MP3_SLOTS + ss];
        }

        // Shift ring buffer backwards by 64 samples with zero memmove.
        pos = (pos - 64) & MP3_SYNTH_RING_MASK;
        let base = pos & 960;

        // V[16] is always zero; compute V[17..48] via symmetry-reduced 32x32 matrix.
        v_buf[base + 16] = 0.0;
        for r in 32 {
            let row_off = r * 32;
            var sum: f32 = 0.0;
            for k in 32 {
                sum += slot_in[k] * MP3_SYNTH_COS[row_off + k];
            }
            v_buf[base + 17 + r] = sum;
        }
        // Mirror V[0..15] = -V[32..17] and V[49..63] = +V[47..33].
        for j in 1..17 {
            v_buf[base + 16 - j] = -v_buf[base + 16 + j];
        }
        for j in 1..16 {
            v_buf[base + 48 + j] = v_buf[base + 48 - j];
        }

        // 16-tap polyphase window dot product producing 32 PCM samples.
        let sample_off = ss * 32;
        for j in 32 {
            var acc: f32 = 0.0;
            for i in 8 {
                let v_even = (base + (i << 7) + j) & MP3_SYNTH_RING_MASK;
                let v_odd = (base + (i << 7) + 96 + j) & MP3_SYNTH_RING_MASK;
                acc += v_buf[v_even] * MP3_SYNTH_WIN[(i << 6) + j];
                acc += v_buf[v_odd] * MP3_SYNTH_WIN[(i << 6) + 32 + j];
            }
            mono_out[sample_off + j] = acc;
        }
    }

    v_pos = pos;

    if ch_stride == 1 {
        guard out_pcm.len >= MP3_GRANULE_SAMPLES else { return; }
        for i in MP3_GRANULE_SAMPLES {
            out_pcm[i] = mono_out[i];
        }
    } else if ch_idx == 0 {
        guard out_pcm.len >= MP3_GRANULE_SAMPLES * 2 else { return; }
        for i in MP3_GRANULE_SAMPLES {
            out_pcm[i * 2] = mono_out[i];
        }
    } else {
        guard out_pcm.len >= MP3_GRANULE_SAMPLES * 2 else { return; }
        for i in MP3_GRANULE_SAMPLES {
            out_pcm[i * 2 + 1] = mono_out[i];
        }
    }
}

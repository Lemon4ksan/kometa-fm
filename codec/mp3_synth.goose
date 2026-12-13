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
    if a >= 0 && a <= 512 {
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
checkfree fn mp3_requantize_granule(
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
    guard limit >= 0 && limit <= MP3_GRANULE_SAMPLES else { return; }

    for i in limit..MP3_GRANULE_SAMPLES {
        xr[i] = 0.0;
    }

    if spec.block_type != 2 {
        // Pure long block (normal, start, or stop).
        let long_base = sr * 23;
        for sfb in 22 {
            let l_idx = long_base + sfb;
            let l_next = l_idx + 1;
            guard l_idx >= 0 && l_idx < 207 && l_next >= 0 && l_next < 207 else { break; }
            let s0: i64 = MP3_SFB_LONG[l_idx];
            let s1: i64 = MP3_SFB_LONG[l_next];
            if s0 >= limit {
                break;
            }
            let end = min(s1, limit);
            guard s0 >= 0 && s0 <= end && end <= MP3_GRANULE_SAMPLES else { break; }
            var sf_val: i32 = sf_long[sfb];
            if spec.preflag {
                sf_val += MP3_PRETAB[sfb];
            }
            let gain = mp3_gain_pow2(base_exp - sf_shift * sf_val);
            for i in s0..end {
                let q = is_buf[i];
                xr[i] = if q != 0 { mp3_pow43_signed(q) * gain } else { 0.0 };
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
        guard long_bands >= 0 && long_bands <= 22 else { return; }
        for sfb in long_bands {
            let l_idx = long_base + sfb;
            let l_next = l_idx + 1;
            guard l_idx >= 0 && l_idx < 207 && l_next >= 0 && l_next < 207 else { break; }
            let s0: i64 = MP3_SFB_LONG[l_idx];
            let s1: i64 = MP3_SFB_LONG[l_next];
            if s0 >= limit {
                line = 36;
                break;
            }
            let end = min(s1, limit);
            guard s0 >= 0 && s0 <= end && end <= MP3_GRANULE_SAMPLES else { break; }
            var sf_val: i32 = sf_long[sfb];
            if spec.preflag {
                sf_val += MP3_PRETAB[sfb];
            }
            let gain = mp3_gain_pow2(base_exp - sf_shift * sf_val);
            for i in s0..end {
                let q = is_buf[i];
                xr[i] = if q != 0 { mp3_pow43_signed(q) * gain } else { 0.0 };
            }
            line = s1;
        }
        sfb_start = mp3_mixed_short_sfb_start(sr);
    }

    guard sfb_start >= 0 && sfb_start <= 13 else { return; }
    let short_base = sr * 14;
    for sfb in sfb_start..13 {
        let s_idx = short_base + sfb;
        let s_next = s_idx + 1;
        guard s_idx >= 0 && s_idx < 126 && s_next >= 0 && s_next < 126 else { break; }
        var b0: i64 = MP3_SFB_SHORT[s_idx];
        let b1: i64 = MP3_SFB_SHORT[s_next];
        if spec.mixed_block && sr == 8 && sfb == 1 {
            b0 = 12;
        }
        let width = b1 - b0;
        guard width >= 0 else { return; }
        for win in 3 {
            let sub_g: i32 = spec.subblock_gain[win];
            let sf_v:  i32 = sf_short[win * 13 + sfb];
            let gain = mp3_gain_pow2(base_exp - 8 * sub_g - sf_shift * sf_v);
            for _ in width {
                if line >= limit {
                    return;
                }
                guard line >= 0 && line < MP3_GRANULE_SAMPLES else { return; }
                let q = is_buf[line];
                xr[line] = if q != 0 { mp3_pow43_signed(q) * gain } else { 0.0 };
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
            guard lo >= 0 && lo < xr.len && hi >= 0 && hi < xr.len else { return; }
            let a = xr[lo];
            let b = xr[hi];
            let cs = MP3_AA_CS[i];
            let ca = MP3_AA_CA[i];
            xr[lo] = a * cs - b * ca;
            xr[hi] = b * cs + a * ca;
        }
    }
}

// Lee Fast DCT-II scaling constants: `0.5 / cos(pi*(2*i+1)/(2*N))` for N = 32, 16, 8, 4, 2.
const MP3_DCT_C32: f32[16] = [
    0.500602998, 0.50547096, 0.51544731, 0.531042591, 0.553103896, 0.582934968, 0.622504123, 0.674808341,
    0.744536271, 0.839349645, 0.972568238, 1.16943993, 1.48416462, 2.05778101, 3.40760842, 10.1900081,
];
const MP3_DCT_C16: f32[8] = [
    0.502419286, 0.522498615, 0.566944035, 0.646821783, 0.788154623, 1.06067769, 1.7224471, 5.10114862,
];
const MP3_DCT_C8: f32[4] = [0.509795579, 0.601344887, 0.899976223, 2.56291545];
const MP3_DCT_C4: f32[2] = [0.5411961, 1.30656296];
const MP3_DCT_C2: f32    = 0.707106781;

// Fused 18-point DCT-IV post-rotation and 9-point recurrence factors for fast 36-point IMDCT.
const MP3_IMDCT36_UC0: f32[9] = [
    0.501432212, 0.513209625, 0.538611728, 0.582136709, 0.653281482, 0.773228097, 0.997817087, 1.53264096, 4.22965437,
];
const MP3_IMDCT36_VS0: f32[9] = [
    0.0218930032, -0.0675653289, 0.119407345, -0.183546999, 0.27059805, -0.40251707, 0.635679592, -1.17603677, 3.87576416,
];
const MP3_IMDCT36_UC1: f32[9] = [
    -0.0218930032, -0.0675653289, -0.119407345, -0.183546999, -0.27059805, -0.40251707, -0.635679592, -1.17603677, -3.87576416,
];
const MP3_IMDCT36_VS1: f32[9] = [
    0.501432212, -0.513209625, 0.538611728, -0.582136709, 0.653281482, -0.773228097, 0.997817087, -1.53264096, 4.22965437,
];

// Fast 9-point unscaled DCT-III on recurrence-folded inputs `y[0..9]` (20 multiplies).
inline fn mp3_imdct36_dct9(y: const f32[9]&, d: f32[9]&) {
    let z0 = y[0];
    let z1 = y[1] + y[0];
    let z2 = y[2] + y[1];
    let z3 = y[3] + y[2];
    let z4 = y[4] + y[3];
    let z5 = y[5] + y[4];
    let z6 = y[6] + y[5];
    let z7 = y[7] + y[6];
    let z8 = y[8] + y[7];

    let c1:  f32 = 0.939692621;
    let c2:  f32 = 0.766044443;
    let c4:  f32 = 0.173648178;
    let d1:  f32 = 0.984807753;
    let d5:  f32 = 0.64278761;
    let d7:  f32 = 0.342020143;
    let s32: f32 = 0.866025404;

    d[4] = z0 - z2 + z4 - z6 + z8;

    let e1 = (z0 - z6) + 0.5 * (z2 - z4 - z8);
    let o1 = s32 * (z1 - z5 - z7);
    d[1] = e1 + o1;
    d[7] = e1 - o1;

    let z06 = z0 + 0.5 * z6;
    let z3s = s32 * z3;

    let e0 = z06 + z2 * c1 + z4 * c2 + z8 * c4;
    let o0 = z3s + z1 * d1 + z5 * d5 + z7 * d7;
    d[0] = e0 + o0;
    d[8] = e0 - o0;

    let e2 = z06 - z2 * c4 - z4 * c1 + z8 * c2;
    let o2 = -z3s + z1 * d5 - z5 * d7 + z7 * d1;
    d[2] = e2 + o2;
    d[6] = e2 - o2;

    let e3 = z06 - z2 * c2 + z4 * c4 - z8 * c1;
    let o3 = -z3s + z1 * d7 + z5 * d1 - z7 * d5;
    d[3] = e3 + o3;
    d[5] = e3 - o3;
}

// Runs the fast 36-point IMDCT (normal/start/stop) on one 18-sample subband, applying window and overlap-add.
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
    let win = if win_idx == 1 {
        MP3_IMDCT_WIN[36..72]
    } else if win_idx == 2 {
        MP3_IMDCT_WIN[72..108]
    } else if win_idx == 3 {
        MP3_IMDCT_WIN[108..144]
    } else {
        MP3_IMDCT_WIN[0..36]
    };
    guard win.len >= 36 else { return; }

    // Fast path for all-zero high-frequency subbands (~40% of subbands at 128 kbps).
    var any_nz = false;
    for k in 18 {
        if in_sb[in_off + k] != 0.0 {
            any_nz = true;
            break;
        }
    }
    if !any_nz {
        if invert {
            for i in 18 {
                let s = overlap[ov_off + i];
                out_sb[out_off + i] = if (i & 1) == 1 { -s } else { s };
                overlap[ov_off + i] = 0.0;
            }
        } else {
            for i in 18 {
                out_sb[out_off + i] = overlap[ov_off + i];
                overlap[ov_off + i] = 0.0;
            }
        }
        return;
    }

    var a9: f32[9] = [0.0; 9];
    var b9: f32[9] = [0.0; 9];
    for j in 9 {
        let x0 = in_sb[in_off + 2 * j];
        let x1 = in_sb[in_off + 2 * j + 1];
        a9[j] = x0 + x1;
        b9[8 - j] = x0 - x1;
    }

    var du: f32[9] = [0.0; 9];
    var dv: f32[9] = [0.0; 9];
    mp3_imdct36_dct9(a9, du);
    mp3_imdct36_dct9(b9, dv);

    var raw: f32[36] = [0.0; 36];
    for m in 9 {
        let u = du[m];
        let v = dv[m];
        let c_lo = u * MP3_IMDCT36_UC0[m] + v * MP3_IMDCT36_VS0[m];
        let c_hi = u * MP3_IMDCT36_UC1[m] + v * MP3_IMDCT36_VS1[m];
        // `raw[8-m] = C[17-m]`, `raw[9+m] = -raw[8-m]`; `raw[18+8-m] = -C[m]`, `raw[27+m] = raw[26-m]`.
        let r_q0 = 8 - m;
        raw[r_q0] = c_hi;
        raw[17 - r_q0] = -c_hi;
        raw[18 + r_q0] = -c_lo;
        raw[35 - r_q0] = -c_lo;
    }

    if invert {
        for i in 18 {
            let sample = raw[i] * win[i] + overlap[ov_off + i];
            out_sb[out_off + i] = if (i & 1) == 1 { -sample } else { sample };
            overlap[ov_off + i] = raw[18 + i] * win[18 + i];
        }
    } else {
        for i in 18 {
            out_sb[out_off + i] = raw[i] * win[i] + overlap[ov_off + i];
            overlap[ov_off + i] = raw[18 + i] * win[18 + i];
        }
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

// Fast Lee DCT-II helpers (sizes 4, 8, 16, 32): exact 80-multiply replacement for 1024-MAC MP3 synthesis matrix.
inline fn mp3_dct2_4(x0: f32, x1: f32, x2: f32, x3: f32, out: f32[:], off: i64) {
    let e0 = x0 + x3;
    let e1 = x1 + x2;
    let o0 = (x0 - x3) * MP3_DCT_C4[0];
    let o1 = (x1 - x2) * MP3_DCT_C4[1];
    let y0 = e0 + e1;
    let y2 = (e0 - e1) * MP3_DCT_C2;
    let z0 = o0 + o1;
    let z1 = (o0 - o1) * MP3_DCT_C2;
    out[off] = y0;
    out[off + 1] = z0 + z1;
    out[off + 2] = y2;
    out[off + 3] = z1;
}

inline fn mp3_dct2_8(x: const f32[:], x_off: i64, out: f32[:], o_off: i64) {
    var ev: f32[4] = [0.0; 4];
    var od: f32[4] = [0.0; 4];
    for i in 4 {
        let a = x[x_off + i];
        let b = x[x_off + 7 - i];
        ev[i] = a + b;
        od[i] = (a - b) * MP3_DCT_C8[i];
    }
    var e_out: f32[4] = [0.0; 4];
    var o_out: f32[4] = [0.0; 4];
    mp3_dct2_4(ev[0], ev[1], ev[2], ev[3], e_out[..], 0);
    mp3_dct2_4(od[0], od[1], od[2], od[3], o_out[..], 0);
    out[o_off] = e_out[0];
    out[o_off + 1] = o_out[0] + o_out[1];
    out[o_off + 2] = e_out[1];
    out[o_off + 3] = o_out[1] + o_out[2];
    out[o_off + 4] = e_out[2];
    out[o_off + 5] = o_out[2] + o_out[3];
    out[o_off + 6] = e_out[3];
    out[o_off + 7] = o_out[3];
}

inline fn mp3_dct2_16(x: const f32[:], x_off: i64, out: f32[:], o_off: i64) {
    var ev: f32[8] = [0.0; 8];
    var od: f32[8] = [0.0; 8];
    for i in 8 {
        let a = x[x_off + i];
        let b = x[x_off + 15 - i];
        ev[i] = a + b;
        od[i] = (a - b) * MP3_DCT_C16[i];
    }
    var e_out: f32[8] = [0.0; 8];
    var o_out: f32[8] = [0.0; 8];
    mp3_dct2_8(ev[..], 0, e_out[..], 0);
    mp3_dct2_8(od[..], 0, o_out[..], 0);
    for i in 7 {
        out[o_off + 2 * i] = e_out[i];
        out[o_off + 2 * i + 1] = o_out[i] + o_out[i + 1];
    }
    out[o_off + 14] = e_out[7];
    out[o_off + 15] = o_out[7];
}

inline fn mp3_dct2_32(x: const f32[32]&, out: f32[32]&) {
    var ev: f32[16] = [0.0; 16];
    var od: f32[16] = [0.0; 16];
    for i in 16 {
        let a = x[i];
        let b = x[31 - i];
        ev[i] = a + b;
        od[i] = (a - b) * MP3_DCT_C32[i];
    }
    var e_out: f32[16] = [0.0; 16];
    var o_out: f32[16] = [0.0; 16];
    mp3_dct2_16(ev[..], 0, e_out[..], 0);
    mp3_dct2_16(od[..], 0, o_out[..], 0);
    for i in 15 {
        out[2 * i] = e_out[i];
        out[2 * i + 1] = o_out[i] + o_out[i + 1];
    }
    out[30] = e_out[15];
    out[31] = o_out[15];
}

// Runs the ISO 11172-3 32-subband polyphase synthesis filterbank across 18 time slots (576 output samples).
// Uses Lee's 80-multiply fast 32-point DCT-II and writes directly into interleaved `out_pcm`.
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
    let needed_out = MP3_GRANULE_SAMPLES * ch_stride;
    guard out_pcm.len >= needed_out else { return; }

    var pos = v_pos & MP3_SYNTH_RING_MASK;
    var slot_in: f32[32] = [0.0; 32];
    var d32:     f32[32] = [0.0; 32];

    for ss in MP3_SLOTS {
        for sb in MP3_SUBBANDS {
            slot_in[sb] = sb_buf[sb * MP3_SLOTS + ss];
        }

        // Shift ring buffer backwards by 64 samples with zero memmove.
        pos = (pos - 64) & MP3_SYNTH_RING_MASK;
        let base = pos & 960;

        // V[16] is always zero; V[17 + r] = -DCT-II_32(slot_in)[31 - r].
        mp3_dct2_32(slot_in, d32);
        v_buf[base + 16] = 0.0;
        for r in 32 {
            v_buf[base + 17 + r] = -d32[31 - r];
        }
        // Mirror V[0..15] = -V[32..17] and V[49..63] = +V[47..33].
        for j in 1..17 {
            v_buf[base + 16 - j] = -v_buf[base + 16 + j];
        }
        for j in 1..16 {
            v_buf[base + 48 + j] = v_buf[base + 48 - j];
        }

        // Pre-slice the 16 wrapped 32-sample ring windows once per slot so the inner 32-sample loop is 100% checkfree.
        guard v_buf.len >= MP3_SYNTH_RING_LEN else { return; }
        let ve0 = v_buf[base..base + 32];
        let e1 = (base + 128) & 992; let ve1 = v_buf[e1..e1 + 32];
        let e2 = (base + 256) & 992; let ve2 = v_buf[e2..e2 + 32];
        let e3 = (base + 384) & 992; let ve3 = v_buf[e3..e3 + 32];
        let e4 = (base + 512) & 992; let ve4 = v_buf[e4..e4 + 32];
        let e5 = (base + 640) & 992; let ve5 = v_buf[e5..e5 + 32];
        let e6 = (base + 768) & 992; let ve6 = v_buf[e6..e6 + 32];
        let e7 = (base + 896) & 992; let ve7 = v_buf[e7..e7 + 32];
        let o0 = (base + 96) & 992;  let vo0 = v_buf[o0..o0 + 32];
        let o1 = (base + 224) & 992; let vo1 = v_buf[o1..o1 + 32];
        let o2 = (base + 352) & 992; let vo2 = v_buf[o2..o2 + 32];
        let o3 = (base + 480) & 992; let vo3 = v_buf[o3..o3 + 32];
        let o4 = (base + 608) & 992; let vo4 = v_buf[o4..o4 + 32];
        let o5 = (base + 736) & 992; let vo5 = v_buf[o5..o5 + 32];
        let o6 = (base + 864) & 992; let vo6 = v_buf[o6..o6 + 32];
        let o7 = (base + 992) & 992;
        guard o7 >= 0 && o7 + 32 <= v_buf.len else { return; }
        let vo7 = v_buf[o7..o7 + 32];

        // 16-tap polyphase window dot product producing 32 PCM samples directly into `out_pcm`.
        let sample_off = ss * 32;
        if ch_stride == 1 {
            guard out_pcm.len >= 576 else { return; }
            let dst = out_pcm[sample_off..sample_off + 32];
            for j in 32 {
                let acc = ve0[j] * MP3_SYNTH_WIN[j]
                    + vo0[j] * MP3_SYNTH_WIN[32 + j]
                    + ve1[j] * MP3_SYNTH_WIN[64 + j]
                    + vo1[j] * MP3_SYNTH_WIN[96 + j]
                    + ve2[j] * MP3_SYNTH_WIN[128 + j]
                    + vo2[j] * MP3_SYNTH_WIN[160 + j]
                    + ve3[j] * MP3_SYNTH_WIN[192 + j]
                    + vo3[j] * MP3_SYNTH_WIN[224 + j]
                    + ve4[j] * MP3_SYNTH_WIN[256 + j]
                    + vo4[j] * MP3_SYNTH_WIN[288 + j]
                    + ve5[j] * MP3_SYNTH_WIN[320 + j]
                    + vo5[j] * MP3_SYNTH_WIN[352 + j]
                    + ve6[j] * MP3_SYNTH_WIN[384 + j]
                    + vo6[j] * MP3_SYNTH_WIN[416 + j]
                    + ve7[j] * MP3_SYNTH_WIN[448 + j]
                    + vo7[j] * MP3_SYNTH_WIN[480 + j];
                dst[j] = acc;
            }
        } else {
            guard out_pcm.len >= 1152 else { return; }
            let dst = out_pcm[sample_off * 2..sample_off * 2 + 64];
            var tmp32: f32[32] = [0.0; 32];
            for j in 32 {
                tmp32[j] = ve0[j] * MP3_SYNTH_WIN[j]
                    + vo0[j] * MP3_SYNTH_WIN[32 + j]
                    + ve1[j] * MP3_SYNTH_WIN[64 + j]
                    + vo1[j] * MP3_SYNTH_WIN[96 + j]
                    + ve2[j] * MP3_SYNTH_WIN[128 + j]
                    + vo2[j] * MP3_SYNTH_WIN[160 + j]
                    + ve3[j] * MP3_SYNTH_WIN[192 + j]
                    + vo3[j] * MP3_SYNTH_WIN[224 + j]
                    + ve4[j] * MP3_SYNTH_WIN[256 + j]
                    + vo4[j] * MP3_SYNTH_WIN[288 + j]
                    + ve5[j] * MP3_SYNTH_WIN[320 + j]
                    + vo5[j] * MP3_SYNTH_WIN[352 + j]
                    + ve6[j] * MP3_SYNTH_WIN[384 + j]
                    + vo6[j] * MP3_SYNTH_WIN[416 + j]
                    + ve7[j] * MP3_SYNTH_WIN[448 + j]
                    + vo7[j] * MP3_SYNTH_WIN[480 + j];
            }
            if ch_idx == 0 {
                for j in 32 {
                    dst[j * 2] = tmp32[j];
                }
            } else {
                for j in 32 {
                    dst[j * 2 + 1] = tmp32[j];
                }
            }
        }
    }

    v_pos = pos;
}

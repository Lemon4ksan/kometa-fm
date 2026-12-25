// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 6716 Section 4.3 Opus CELT decoder (48 kHz, mono & stereo, 2.5/5/10/20 ms).
// Zero heap allocations, zero libm, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;
import .opus_ec;
import .opus_tables;

const CELT_NB_EBANDS:         i64 = 21;
const CELT_OVERLAP:           i64 = 120;
const CELT_HALF_OVERLAP:      i64 = 60;
const CELT_SHORT_MDCT_SIZE:   i64 = 120;
const CELT_MAX_FRAME_SIZE:    i64 = 960;
const CELT_MAX_LM:            i32 = 3;
const CELT_NB_ALLOC_VECTORS:  i32 = 11;
const CELT_BITRES:            i32 = 3;
const CELT_ALLOC_STEPS:       i32 = 6;
const CELT_MAX_FINE_BITS:     i32 = 8;
const CELT_FINE_OFFSET:       i32 = 21;
const CELT_QTHETA_OFFSET:     i32 = 4;
const CELT_QTHETA_TWOPHASE:   i32 = 16;
const CELT_LOG_MAX_PSEUDO:    i32 = 6;
const CELT_SPREAD_NONE:       i32 = 0;
const CELT_SPREAD_LIGHT:      i32 = 1;
const CELT_SPREAD_NORMAL:     i32 = 2;
const CELT_SPREAD_AGGRESSIVE: i32 = 3;
const CELT_COMBFILTER_MINPER: i32 = 15;
const CELT_COMBFILTER_MAXPER: i32 = 1022;
const CELT_POSTFILTER_HIST:   i64 = 1024;
const CELT_PF_STRIDE:         i64 = 2104; // 1024 hist + 960 max frame + 120 TDAC overlap tail
const CELT_PREEMPH_COEF:      f32 = 0.85000610;
const CELT_DEEMPH_A2:         f32 = 0.72251040;
const CELT_DEEMPH_A3:         f32 = 0.61413825;
const CELT_DEEMPH_A4:         f32 = 0.52202123;
const CELT_INV_SIG_SCALE:     f32 = 1.0 / 32768.0;
const CELT_INV_SQRT2:         f32 = 0.7071067811865475;
const CELT_EPSILON:           f32 = 1e-15;
const CELT_VERY_SMALL:        f32 = 1e-30;

// Stateful zero-allocation RFC 6716 CELT decoder state (~32 KiB inline).
// All fields have valid RFC 6716 initial defaults so `OpusCeltState { .. }` is ready to use.
struct OpusCeltState {
    old_band_e:            f32[42]   = [0.0; 42],
    old_log_e:             f32[42]   = [-28.0; 42],
    old_log_e2:            f32[42]   = [-28.0; 42],
    bg_e:                  f32[42]   = [0.0; 42],
    overlap_mem:           f32[240]  = [0.0; 240],
    postfilter_mem:        f32[4208] = [0.0; 4208], // 2 ch x (1024 hist + 960 frame + 120 overlap)
    x_buf:                 f32[1920] = [0.0; 1920],
    freq:                  f32[960]  = [0.0; 960],
    mdct_buf:              f32[960]  = [0.0; 960],
    norm_x:                f32[960]  = [0.0; 960],
    norm_y:                f32[960]  = [0.0; 960],
    band_scratch:          f32[256]  = [0.0; 256],
    pvq_iy:                i32[176]  = [0; 176],
    had_tmp:               f32[176]  = [0.0; 176],
    postfilter_period:     i32       = 0,
    postfilter_period_old: i32       = 0,
    postfilter_gain:       f32       = 0.0,
    postfilter_gain_old:   f32       = 0.0,
    postfilter_tapset:     i32       = 0,
    postfilter_tapset_old: i32       = 0,
    deemph_mem:            f32[2]    = [0.0; 2],
    rng:                   u32       = 22222,
}

// Resets all CELT decoder history (band energies, TDAC overlap, comb postfilter, de-emphasis).
fn reset(st: OpusCeltState&) {
    for i in 42 {
        st.old_band_e[i] = 0.0;
        st.old_log_e[i] = -28.0;
        st.old_log_e2[i] = -28.0;
        st.bg_e[i] = 0.0;
    }
    for i in 240 {
        st.overlap_mem[i] = 0.0;
    }
    for i in 4208 {
        st.postfilter_mem[i] = 0.0;
    }
    st.postfilter_period = 0;
    st.postfilter_period_old = 0;
    st.postfilter_gain = 0.0;
    st.postfilter_gain_old = 0.0;
    st.postfilter_tapset = 0;
    st.postfilter_tapset_old = 0;
    st.deemph_mem[0] = 0.0;
    st.deemph_mem[1] = 0.0;
    st.rng = 22222;
}

// Per-frame band decoding context passed through recursive partition decoding.
struct CeltBandCtx {
    band:           i64  = 0,
    intensity:      i64  = 0,
    spread:         i32  = CELT_SPREAD_NORMAL,
    tf_change:      i32  = 0,
    remaining_bits: i32  = 0,
    seed:           u32  = 0,
    disable_inv:    bool = false,
}

// Result of `celt_compute_theta` for a stereo or recursive band split.
struct CeltSplitCtx {
    inv:    bool = false,
    imid:   i32  = 32767,
    iside:  i32  = 0,
    delta:  i32  = 0,
    itheta: i32  = 0,
    qalloc: i32  = 0,
}

// ---- bit-exact integer helpers (rfc 6716 section 4.3) ----------------------

inline fn celt_lcg_rand(seed: u32) -> u32 {
    return 1664525 * seed + 1013904223;
}

inline fn celt_sudiv(n: i32, d: i32) -> i32 {
    guard d > 0 else { return 0; }
    if d == 1 {
        return n;
    }
    if d < 352 && n >= -200000 && n <= 200000 {
        let neg = n < 0;
        let an: u64 = (if neg { -n } else { n }) as! u64;
        let q:  i32 = ((an * CELT_SUDIV_MUL[d]) >> 32) as! i32;
        return if neg { -q } else { q };
    }
    if n < 0 {
        return -((-n) / d);
    }
    return n / d;
}

inline fn celt_frac_mul16(a: i32, b: i32) -> i32 {
    return (16384 + a * b) >> 15;
}

// RFC 6716 bit-exact Q15 cosine approximation for `x in [0, 16384]`.
inline fn celt_bitexact_cos(x: i32) -> i32 {
    let tmp = (4096 + x * x) >> 13;
    let x2 = if tmp < 0 { 0 } else if tmp > 32767 { 32767 } else { tmp };
    let inner: i32 = -626;
    let p1 = 8277 + celt_frac_mul16(inner, x2);
    let p2 = -7651 + celt_frac_mul16(x2, p1);
    let res = (32767 - x2) + celt_frac_mul16(x2, p2);
    return 1 + res;
}

// RFC 6716 bit-exact log2(tan(theta)) used for mid/side and split bit allocation.
inline fn celt_bitexact_log2tan(isin_in: i32, icos_in: i32) -> i32 {
    let lc = ec_ilog(icos_in as! u32);
    let ls = ec_ilog(isin_in as! u32);
    let icos = icos_in << (15 - lc);
    let isin = isin_in << (15 - ls);
    let t_sin = celt_frac_mul16(isin, celt_frac_mul16(isin, -2597) + 7932);
    let t_cos = celt_frac_mul16(icos, celt_frac_mul16(icos, -2597) + 7932);
    return ((ls - lc) << 11) + t_sin - t_cos;
}

// Exact integer floor(sqrt(val)) for `val > 0` (used by triangular theta PDF and PVQ n==3 / k==2).
checkfree inline fn celt_isqrt32(val_in: u32) -> u32 {
    guard val_in > 0 else { return 0; }
    if val_in < 256 {
        return CELT_ISQRT_256[val_in];
    }
    if val_in < 16777216 {
        let xf: f32 = val_in;
        var r: u32 = (xf * celt_rsqrt_pos_f32(xf)) as! u32;
        while r * r > val_in {
            r -= 1;
        }
        while (r + 1) * (r + 1) <= val_in {
            r += 1;
        }
        return r;
    }
    var val = val_in;
    var g:      u32 = 0;
    var bshift: i32 = (ec_ilog(val) - 1) >> 1;
    let one: u32 = 1;
    var b: u32 = one << (bshift as! u32);
    while bshift >= 0 {
        let t: u32 = ((g << 1) + b) << (bshift as! u32);
        if t <= val {
            g += b;
            val -= t;
        }
        b >>= 1;
        bshift -= 1;
    }
    return g;
}

inline fn celt_get_pulses(i: i32) -> i32 {
    if i < 8 {
        return i;
    }
    return (8 + (i & 7)) << ((i >> 3) - 1);
}

inline fn celt_pvq_u(n: i64, k: i64) -> u32 {
    let lo = min(n, k);
    let hi = max(n, k);
    guard lo >= 0 && lo < 15 else { return 0; }
    let idx: i64 = CELT_PVQ_U_ROW_OFF[lo] + hi;
    guard idx >= 0 && idx < 1272 else { return 0; }
    return CELT_PVQ_U_DATA[idx];
}

inline fn celt_pvq_v(n: i64, k: i64) -> u32 {
    return celt_pvq_u(n, k) + celt_pvq_u(n, k + 1);
}

// Looks up pseudo-pulse index `q` from pre-resolved cache `base` with zero inner bounds checks.
inline fn celt_bits2pulses_cached(base: i64, bits_in: i32) -> i32 {
    guard base >= 0 && base < 392 else { return 0; }
    var lo: i32 = 0;
    var hi: i32 = CELT_CACHE_BITS50[base];
    let bits = bits_in - 1;
    for _ in CELT_LOG_MAX_PSEUDO {
        let mid = (lo + hi + 1) >> 1;
        let cval: i32 = CELT_CACHE_BITS50[base + (mid & 63)];
        let ge = cval >= bits;
        hi = if ge { mid } else { hi };
        lo = if ge { lo } else { mid };
    }
    let lo_val: i32 = if lo == 0 { -1 } else { CELT_CACHE_BITS50[base + (lo & 63)] };
    let hi_val: i32 = CELT_CACHE_BITS50[base + (hi & 63)];
    if bits - lo_val <= hi_val - bits {
        return lo;
    }
    return hi;
}

// Returns the required 1/8-bit cost from pre-resolved cache `base` and pulse index `pulses`.
inline fn celt_pulses2bits_cached(base: i64, pulses: i32) -> i32 {
    if pulses == 0 {
        return 0;
    }
    guard base >= 0 && base < 392 else { return 0; }
    return (CELT_CACHE_BITS50[base + (pulses & 63)] as i32) + 1;
}

// ---- laplace & energy decoding (rfc 6716 section 4.3.2) --------------------

inline fn celt_laplace_get_freq1(fs0: u32, decay: i32) -> u32 {
    let ft: u32 = 32768 - 32 - fs0;
    return (ft * ((16384 - decay) as! u32)) >> 15;
}

fn celt_laplace_decode(dec: OpusRangeDec&, pkt: const u8[:], fs_in: u32, decay: i32) -> i32 {
    var val: i32 = 0;
    var fl:  u32 = 0;
    var fs:  u32 = fs_in;
    let fm: u32 = dec.ec_decode_bin(15);
    if fm >= fs {
        val += 1;
        fl = fs;
        fs = celt_laplace_get_freq1(fs, decay) + 1;
        while fs > 1 && fm >= fl + 2 * fs {
            fs *= 2;
            fl += fs;
            fs = (((fs - 2) * (decay as! u32)) >> 15) + 1;
            val += 1;
        }
        if fs <= 1 {
            let di: i32 = ((fm - fl) >> 1) as! i32;
            val += di;
            fl += (2 * di) as! u32;
        }
        if fm < fl + fs {
            val = -val;
        } else {
            fl += fs;
        }
    }
    let fh: u32 = min(fl + fs, 32768);
    dec.ec_update(pkt, fl, fh, 32768);
    return val;
}

fn celt_unquant_coarse_energy(
    start:      i64,
    end:        i64,
    old_band_e: f32[:],
    intra:      i32,
    ec:         OpusRangeDec&,
    pkt:        const u8[:],
    c_ch:       i64,
    lm:         i32,
) {
    let prob_base: i64 = ((lm as i64) * 2 + intra) * 42;
    var prev: f32[2] = [0.0; 2];
    let coef:   f32 = if intra != 0 { 0.0 } else { CELT_PRED_COEF[lm] };
    let beta:   f32 = if intra != 0 { CELT_BETA_INTRA } else { CELT_BETA_COEF[lm] };
    let budget: i32 = (ec.buf_len as! i32) * 8;

    for i in start..end {
        for c in c_ch {
            let tell = ec.ec_tell();
            var qi: i32 = -1;
            if budget - tell >= 15 {
                let pi:    i64 = 2 * min(i, 20);
                let p0:    u32 = (CELT_E_PROB_MODEL[prob_base + pi] as u32) << 7;
                let decay: i32 = (CELT_E_PROB_MODEL[prob_base + pi + 1] as i32) << 6;
                qi = celt_laplace_decode(ec, pkt, p0, decay);
            } else if budget - tell >= 2 {
                let sym = ec.ec_dec_icdf(pkt, CELT_SMALL_ENERGY_ICDF[..], 2);
                let neg_mask: i32 = -(sym & 1);
                qi = (sym >> 1) ^ neg_mask;
            } else if budget - tell >= 1 {
                qi = -ec.ec_dec_bit_logp(pkt, 1);
            } else {
                qi = -1;
            }
            let q: f32 = qi;
            let idx = i + c * CELT_NB_EBANDS;
            let old_e = max(-9.0, old_band_e[idx]);
            old_band_e[idx] = coef * old_e + prev[c] + q;
            prev[c] = prev[c] + q - beta * q;
        }
    }
}

fn celt_unquant_fine_energy(
    start:      i64,
    end:        i64,
    old_band_e: f32[:],
    fine_quant: const i32[:],
    ec:         OpusRangeDec&,
    pkt:        const u8[:],
    c_ch:       i64,
) {
    for i in start..end {
        let fq = fine_quant[i];
        if fq <= 0 {
            continue;
        }
        let scale: f32 = ((1 << (14 - fq))) * (1.0 / 16384.0);
        for c in c_ch {
            let q2:     i32 = ec.ec_dec_bits(pkt, fq as! u32) as! i32;
            let offset: f32 = (q2 + 0.5) * scale - 0.5;
            old_band_e[i + c * CELT_NB_EBANDS] += offset;
        }
    }
}

fn celt_unquant_energy_finalise(
    start:         i64,
    end:           i64,
    old_band_e:    f32[:],
    fine_quant:    const i32[:],
    fine_priority: const i32[:],
    bits_left_in:  i32,
    ec:            OpusRangeDec&,
    pkt:           const u8[:],
    c_ch:          i64,
) {
    var bits_left = bits_left_in;
    let c_i32 = c_ch as! i32;
    for prio in 2 {
        let prio_i32 = prio as! i32;
        for i in start..end {
            if bits_left < c_i32 {
                break;
            }
            let fq = fine_quant[i];
            if fq >= CELT_MAX_FINE_BITS || fine_priority[i] != prio_i32 {
                continue;
            }
            let scale: f32 = ((1 << (14 - fq - 1))) * (1.0 / 16384.0);
            for c in c_ch {
                let q2:     i32 = ec.ec_dec_bits(pkt, 1) as! i32;
                let offset: f32 = (q2 - 0.5) * scale;
                old_band_e[i + c * CELT_NB_EBANDS] += offset;
                bits_left -= 1;
            }
        }
    }
}

// ---- time-frequency resolution & bit allocation (rfc 6716 section 4.3.3) ---

fn celt_tf_decode(
    start:        i64,
    end:          i64,
    is_transient: i32,
    tf_res:       i32[:],
    lm:           i32,
    ec:           OpusRangeDec&,
    pkt:          const u8[:],
) {
    var budget: i32 = (ec.buf_len as! i32) * 8;
    var tell = ec.ec_tell();
    var logp: u32 = if is_transient != 0 { 2 } else { 4 };
    let tf_select_rsv: i32 = if lm > 0 && tell + (logp as! i32) + 1 <= budget { 1 } else { 0 };
    budget -= tf_select_rsv;

    var tf_changed: i32 = 0;
    var curr:       i32 = 0;
    for i in start..end {
        if tell + (logp as! i32) <= budget {
            curr ^= ec.ec_dec_bit_logp(pkt, logp);
            tell = ec.ec_tell();
            tf_changed |= curr;
        }
        tf_res[i] = curr;
        logp = if is_transient != 0 { 4 } else { 5 };
    }

    let lm_off: i64 = (lm as i64) * 8;
    var tf_select: i32 = 0;
    if tf_select_rsv != 0 {
        let idx0 = lm_off + ((4 * is_transient + tf_changed));
        let idx1 = lm_off + ((4 * is_transient + 2 + tf_changed));
        if CELT_TF_SELECT_TABLE[idx0] != CELT_TF_SELECT_TABLE[idx1] {
            tf_select = ec.ec_dec_bit_logp(pkt, 1);
        }
    }
    for i in start..end {
        let idx = lm_off + ((4 * is_transient + 2 * tf_select + tf_res[i]));
        tf_res[i] = CELT_TF_SELECT_TABLE[idx];
    }
}

fn celt_init_caps(cap: i32[:], lm: i32, c_ch: i64) {
    let c_i32 = c_ch as! i32;
    let base: i64 = CELT_NB_EBANDS * ((2 * lm + c_i32 - 1));
    for i in CELT_NB_EBANDS {
        let n: i32 = ((CELT_EBANDS_48K[i + 1] - CELT_EBANDS_48K[i]) as i32) << lm;
        cap[i] = (((CELT_CACHE_CAPS50[base + i] as i32) + 64) * c_i32 * n) >> 2;
    }
}

fn celt_compute_allocation(
    start:         i64,
    end:           i64,
    offsets:       const i32[:],
    cap:           const i32[:],
    alloc_trim:    i32,
    total_in:      i32,
    pulses:        i32[:],
    ebits:         i32[:],
    fine_priority: i32[:],
    c_ch:          i64,
    lm:            i32,
    ec:            OpusRangeDec&,
    pkt:           const u8[:],
) -> i64, i64, i32, i32 {
    // Returns: (coded_bands, intensity, dual_stereo, balance)
    let c_i32 = c_ch as! i32;
    let stereo: i32 = if c_ch > 1 { 1 } else { 0 };
    var total: i32 = max(total_in, 0);
    var skip_start = start;
    let skip_rsv: i32 = if total >= (1 << CELT_BITRES) { 1 << CELT_BITRES } else { 0 };
    total -= skip_rsv;

    var intensity_rsv:   i32 = 0;
    var dual_stereo_rsv: i32 = 0;
    if c_ch == 2 {
        intensity_rsv = CELT_LOG2_FRAC_TABLE[end - start];
        if intensity_rsv > total {
            intensity_rsv = 0;
        } else {
            total -= intensity_rsv;
            dual_stereo_rsv = if total >= (1 << CELT_BITRES) { 1 << CELT_BITRES } else { 0 };
            total -= dual_stereo_rsv;
        }
    }

    var bits1:       i32[21] = [0; 21];
    var bits2:       i32[21] = [0; 21];
    var thresh:      i32[21] = [0; 21];
    var trim_offset: i32[21] = [0; 21];

    for j in start..end {
        let width: i32 = (CELT_EBANDS_48K[j + 1] - CELT_EBANDS_48K[j]);
        thresh[j] = max(c_i32 << CELT_BITRES, (3 * width << (lm + CELT_BITRES)) >> 4);
        let end_rem: i32 = (end - j - 1) as! i32;
        trim_offset[j] = (c_i32 * width * (alloc_trim - 5 - lm) * end_rem * (1 << (lm + CELT_BITRES))) >> 6;
        if (width << lm) == 1 {
            trim_offset[j] -= c_i32 << CELT_BITRES;
        }
    }

    var lo: i32 = 1;
    var hi: i32 = CELT_NB_ALLOC_VECTORS - 1;
    while lo <= hi {
        var done = false;
        var psum: i32 = 0;
        let mid = (lo + hi) >> 1;
        var j = end;
        while j > start {
            j -= 1;
            let n:  i32 = (CELT_EBANDS_48K[j + 1] - CELT_EBANDS_48K[j]);
            let av: i32 = CELT_BAND_ALLOCATION[mid * CELT_NB_EBANDS + j];
            var bitsj: i32 = (c_i32 * n * av << lm) >> 2;
            if bitsj > 0 {
                bitsj = max(0, bitsj + trim_offset[j]);
            }
            bitsj += offsets[j];
            if bitsj >= thresh[j] || done {
                done = true;
                psum += min(bitsj, cap[j]);
            } else if bitsj >= (c_i32 << CELT_BITRES) {
                psum += c_i32 << CELT_BITRES;
            }
        }
        if psum > total {
            hi = mid - 1;
        } else {
            lo = mid + 1;
        }
    }
    hi = lo;
    lo -= 1;

    for j in start..end {
        let n:   i32 = (CELT_EBANDS_48K[j + 1] - CELT_EBANDS_48K[j]);
        let av1: i32 = CELT_BAND_ALLOCATION[lo * CELT_NB_EBANDS + j];
        var bits1j: i32 = (c_i32 * n * av1 << lm) >> 2;
        var bits2j: i32 = if hi >= CELT_NB_ALLOC_VECTORS {
            cap[j]
        } else {
            let av2: i32 = CELT_BAND_ALLOCATION[hi * CELT_NB_EBANDS + j];
            (c_i32 * n * av2 << lm) >> 2
        };
        if bits1j > 0 {
            bits1j = max(0, bits1j + trim_offset[j]);
        }
        if bits2j > 0 {
            bits2j = max(0, bits2j + trim_offset[j]);
        }
        if lo > 0 {
            bits1j += offsets[j];
        }
        bits2j += offsets[j];
        if offsets[j] > 0 {
            skip_start = j;
        }
        bits2j = max(0, bits2j - bits1j);
        bits1[j] = bits1j;
        bits2[j] = bits2j;
    }

    // Bisection interpolation (`interp_bits2pulses`)
    let alloc_floor: i32 = c_i32 << CELT_BITRES;
    let log_m:       i32 = lm << CELT_BITRES;
    var ilo: i32 = 0;
    var ihi: i32 = 1 << CELT_ALLOC_STEPS;
    for _ in CELT_ALLOC_STEPS {
        let mid = (ilo + ihi) >> 1;
        var psum: i32 = 0;
        var done = false;
        var j = end;
        while j > start {
            j -= 1;
            let tmp = bits1[j] + ((mid * bits2[j]) >> CELT_ALLOC_STEPS);
            if tmp >= thresh[j] || done {
                done = true;
                psum += min(tmp, cap[j]);
            } else if tmp >= alloc_floor {
                psum += alloc_floor;
            }
        }
        if psum > total {
            ihi = mid;
        } else {
            ilo = mid;
        }
    }

    var psum: i32 = 0;
    var done = false;
    var jj = end;
    while jj > start {
        jj -= 1;
        var tmp = bits1[jj] + ((ilo * bits2[jj]) >> CELT_ALLOC_STEPS);
        if tmp < thresh[jj] && !done {
            tmp = if tmp >= alloc_floor { alloc_floor } else { 0 };
        } else {
            done = true;
        }
        tmp = min(tmp, cap[jj]);
        pulses[jj] = tmp;
        psum += tmp;
    }

    // Decide which bands to skip, working backwards from `end`.
    var coded_bands = end;
    loop {
        let j = coded_bands - 1;
        if j <= skip_start {
            total += skip_rsv;
            break;
        }
        var left: i32 = total - psum;
        let span:     i32 = (CELT_EBANDS_48K[coded_bands] - CELT_EBANDS_48K[start]);
        let percoeff: i32 = if left > 0 && span > 0 { left / span } else { 0 };
        left -= span * percoeff;
        let rem:        i32 = max(left - ((CELT_EBANDS_48K[j] - CELT_EBANDS_48K[start])), 0);
        let band_width: i32 = (CELT_EBANDS_48K[coded_bands] - CELT_EBANDS_48K[j]);
        var band_bits: i32 = pulses[j] + percoeff * band_width + rem;
        if band_bits >= max(thresh[j], alloc_floor + (1 << CELT_BITRES)) {
            if ec.ec_dec_bit_logp(pkt, 1) != 0 {
                break;
            }
            psum += 1 << CELT_BITRES;
            band_bits -= 1 << CELT_BITRES;
        }
        psum -= pulses[j] + intensity_rsv;
        if intensity_rsv > 0 {
            intensity_rsv = CELT_LOG2_FRAC_TABLE[j - start];
        }
        psum += intensity_rsv;
        if band_bits >= alloc_floor {
            psum += alloc_floor;
            pulses[j] = alloc_floor;
        } else {
            pulses[j] = 0;
        }
        coded_bands -= 1;
    }

    var intensity: i64 = 0;
    if intensity_rsv > 0 {
        intensity = start + (ec.ec_dec_uint(pkt, (coded_bands + 1 - start) as! u32));
    }
    if intensity <= start {
        total += dual_stereo_rsv;
        dual_stereo_rsv = 0;
    }
    let dual_stereo: i32 = if dual_stereo_rsv > 0 { ec.ec_dec_bit_logp(pkt, 1) } else { 0 };

    // Distribute remaining bits across coded bands.
    var left: i32 = total - psum;
    let span:     i32 = (CELT_EBANDS_48K[coded_bands] - CELT_EBANDS_48K[start]);
    let percoeff: i32 = if left > 0 && span > 0 { left / span } else { 0 };
    left -= span * percoeff;
    for j in start..coded_bands {
        let bw: i32 = (CELT_EBANDS_48K[j + 1] - CELT_EBANDS_48K[j]);
        pulses[j] += percoeff * bw;
    }
    for j in start..coded_bands {
        let bw: i32 = (CELT_EBANDS_48K[j + 1] - CELT_EBANDS_48K[j]);
        let tmp = min(left, bw);
        pulses[j] += tmp;
        left -= tmp;
    }

    var balance: i32 = 0;
    for j in start..coded_bands {
        let n0:  i32 = (CELT_EBANDS_48K[j + 1] - CELT_EBANDS_48K[j]);
        let n:   i32 = n0 << lm;
        let bit: i32 = pulses[j] + balance;
        var excess: i32 = 0;

        if n > 1 {
            excess = max(bit - cap[j], 0);
            pulses[j] = bit - excess;

            let extra_dof: i32 = if c_ch == 2 && n > 2 && dual_stereo == 0 && j < intensity { 1 } else { 0 };
            let den:       i32 = c_i32 * n + extra_dof;
            let nc_log_n:  i32 = den * (CELT_LOGN[j] + log_m);
            var offset: i32 = (nc_log_n >> 1) - den * CELT_FINE_OFFSET;
            if n == 2 {
                offset += (den << CELT_BITRES) >> 2;
            }
            if pulses[j] + offset < ((den * 2) << CELT_BITRES) {
                offset += nc_log_n >> 2;
            } else if pulses[j] + offset < ((den * 3) << CELT_BITRES) {
                offset += nc_log_n >> 3;
            }
            var eb: i32 = max(0, pulses[j] + offset + (den << (CELT_BITRES - 1)));
            eb = (eb / den) >> CELT_BITRES;
            if c_i32 * eb > (pulses[j] >> CELT_BITRES) {
                eb = (pulses[j] >> stereo) >> CELT_BITRES;
            }
            eb = min(eb, CELT_MAX_FINE_BITS);
            ebits[j] = eb;
            fine_priority[j] = if eb * (den << CELT_BITRES) >= pulses[j] + offset { 1 } else { 0 };
            pulses[j] -= (c_i32 * eb) << CELT_BITRES;
        } else {
            excess = max(0, bit - (c_i32 << CELT_BITRES));
            pulses[j] = bit - excess;
            ebits[j] = 0;
            fine_priority[j] = 1;
        }

        if excess > 0 {
            let extra_fine = min(excess >> (stereo + CELT_BITRES), CELT_MAX_FINE_BITS - ebits[j]);
            ebits[j] += extra_fine;
            let extra_bits = (extra_fine * c_i32) << CELT_BITRES;
            fine_priority[j] = if extra_bits >= excess - balance { 1 } else { 0 };
            excess -= extra_bits;
        }
        balance = excess;
    }

    for j in coded_bands..end {
        ebits[j] = (pulses[j] >> stereo) >> CELT_BITRES;
        pulses[j] = 0;
        fine_priority[j] = if ebits[j] < 1 { 1 } else { 0 };
    }

    return coded_bands, intensity, dual_stereo, balance;
}

// ---- pvq & vq decoding (rfc 6716 section 4.3.4) ----------------------------

checkfree fn celt_cwrsi(n_in: i64, k_in: i64, idx_in: u32, y: i32[:]) -> f32 {
    guard n_in >= 2 && n_in <= y.len else { return 0.0; }
    var n = n_in;
    var k = k_in;
    var idx = idx_in;
    var pos:  i64 = 0;
    var yy_i: i64 = 0;

    while n > 3 || (n == 3 && k > 400) {
        if k == 0 {
            while pos >= 0 && pos < n_in {
                y[pos] = 0;
                pos += 1;
            }
            return yy_i;
        }
        if k == 1 {
            // Closed-form single-pulse placement for `k == 1` (`V(n, 1) = 2 * n`):
            // zero tail and place `+1` at `pos + idx` (if `idx < n`) or `-1` at `pos + (2*n - 1 - idx)`.
            let base = pos;
            while pos >= 0 && pos < n_in {
                y[pos] = 0;
                pos += 1;
            }
            let idx_i: i64 = idx;
            let dst = if idx_i < n { base + idx_i } else { base + (2 * n - 1 - idx_i) };
            let val: i32 = if idx_i < n { 1 } else { -1 };
            if dst >= 0 && dst < n_in {
                y[dst] = val;
            }
            return yy_i + 1;
        }
        guard pos >= 0 && pos < n_in else { return yy_i; }
        if k == 2 {
            while n > 2 {
                guard pos >= 0 && pos < n_in else { return yy_i; }
                let p: u32 = (2 * n - 1) as! u32;
                let q: u32 = (2 * n * (n - 1) + 1) as! u32;
                if p <= idx && idx < q {
                    idx -= p;
                    y[pos] = 0;
                    pos += 1;
                    n -= 1;
                    continue;
                }
                var neg = false;
                if idx >= q {
                    neg = true;
                    idx -= q;
                }
                if idx >= 1 {
                    idx -= 1;
                    y[pos] = if neg { -1 } else { 1 };
                    yy_i += 1;
                    pos += 1;
                    n -= 1;
                    let base = pos;
                    while pos >= 0 && pos < n_in {
                        y[pos] = 0;
                        pos += 1;
                    }
                    let idx_i: i64 = idx;
                    let dst = if idx_i < n { base + idx_i } else { base + (2 * n - 1 - idx_i) };
                    let val: i32 = if idx_i < n { 1 } else { -1 };
                    if dst >= 0 && dst < n_in {
                        y[dst] = val;
                    }
                    return yy_i + 1;
                }
                y[pos] = if neg { -2 } else { 2 };
                pos += 1;
                while pos >= 0 && pos < n_in {
                    y[pos] = 0;
                    pos += 1;
                }
                return yy_i + 4;
            }
            break;
        }
        if k >= n {
            guard n >= 0 && n < 15 else { return yy_i; }
            let row_off: i64 = CELT_PVQ_U_ROW_OFF[n];
            let p_idx = row_off + k + 1;
            let q_idx = row_off + n;
            guard p_idx >= 0 && p_idx < 1272 && q_idx >= 0 && q_idx < 1272 else { return yy_i; }
            var p: u32 = CELT_PVQ_U_DATA[p_idx];
            var neg = false;
            if idx >= p {
                neg = true;
                idx -= p;
            }
            let k0 = k;
            let q: u32 = CELT_PVQ_U_DATA[q_idx];
            if q > idx {
                k = n;
                loop {
                    k -= 1;
                    guard k >= 0 && k < 15 else { return yy_i; }
                    let ui = CELT_PVQ_U_ROW_OFF[k] + n;
                    guard ui >= 0 && ui < 1272 else { return yy_i; }
                    p = CELT_PVQ_U_DATA[ui];
                    if p <= idx {
                        break;
                    }
                }
            } else {
                let ui0 = row_off + k;
                guard ui0 >= 0 && ui0 < 1272 else { return yy_i; }
                p = CELT_PVQ_U_DATA[ui0];
                while p > idx {
                    k -= 1;
                    let ui = row_off + k;
                    guard ui >= 0 && ui < 1272 else { return yy_i; }
                    p = CELT_PVQ_U_DATA[ui];
                }
            }
            idx -= p;
            let mag: i64 = k0 - k;
            let val: i32 = if neg { -(mag as! i32) } else { mag as! i32 };
            y[pos] = val;
            pos += 1;
            yy_i += mag * mag;
        } else {
            let k1 = k + 1;
            guard k >= 0 && k < CELT_PVQ_U_ROW_OFF.len && k1 >= 0 && k1 < CELT_PVQ_U_ROW_OFF.len else { return yy_i; }
            let row_k:  i64 = CELT_PVQ_U_ROW_OFF[k];
            let row_k1: i64 = CELT_PVQ_U_ROW_OFF[k1];
            let n0 = n;
            let run_max = min(n0 - 3, n0 - k);
            let rk_end = row_k + n0 + 1;
            let rk1_end = row_k1 + n0 + 1;
            let y_end = pos + run_max;
            guard run_max >= 1 && row_k >= 0 && rk_end >= row_k && rk_end <= 1272 else { return yy_i; }
            guard row_k1 >= 0 && rk1_end >= row_k1 && rk1_end <= 1272 else { return yy_i; }
            guard pos >= 0 && y_end >= pos && y_end <= n_in && n_in <= y.len else { return yy_i; }
            let u_k = CELT_PVQ_U_DATA[row_k..rk_end];
            let u_k1 = CELT_PVQ_U_DATA[row_k1..rk1_end];
            let y_run = y[pos..y_end];
            guard u_k.len >= n0 + 1 && u_k1.len >= n0 + 1 && y_run.len >= run_max else { return yy_i; }
            var hit_pulse = false;
            for step in run_max {
                let n_cur = n0 - step;
                guard n_cur >= 0 && n_cur < u_k.len && n_cur < u_k1.len else { return yy_i; }
                var p: u32 = u_k[n_cur];
                let q: u32 = u_k1[n_cur];
                if p <= idx && idx < q {
                    idx -= p;
                    y_run[step] = 0;
                } else {
                    var neg = false;
                    if idx >= q {
                        neg = true;
                        idx -= q;
                    }
                    let k0 = k;
                    loop {
                        k -= 1;
                        guard k >= 0 && k < 15 else { return yy_i; }
                        let ui = CELT_PVQ_U_ROW_OFF[k] + n_cur;
                        guard ui >= 0 && ui < 1272 else { return yy_i; }
                        p = CELT_PVQ_U_DATA[ui];
                        if p <= idx {
                            break;
                        }
                    }
                    idx -= p;
                    let mag: i64 = k0 - k;
                    let val: i32 = if neg { -(mag as! i32) } else { mag as! i32 };
                    y_run[step] = val;
                    yy_i += mag * mag;
                    pos += step + 1;
                    n = n_cur - 1;
                    hit_pulse = true;
                    break;
                }
            }
            if !hit_pulse {
                pos += run_max;
                n -= run_max;
            }
            continue;
        }
        n -= 1;
    }

    if n == 3 {
        if k == 0 {
            while pos >= 0 && pos < n_in {
                y[pos] = 0;
                pos += 1;
            }
            return yy_i;
        }
        guard pos >= 0 && pos < y.len else { return yy_i; }
        let q3: u32 = ((2 * k * k + 2 * k + 1) as! u32);
        var neg3 = false;
        if idx >= q3 {
            neg3 = true;
            idx -= q3;
        }
        let k0_3 = k;
        let kp: i64 = if idx == 0 { 0 } else { (celt_isqrt32(2 * idx - 1) + 1) >> 1 };
        let p3: u32 = if kp == 0 { 0 } else { ((2 * kp * kp - 2 * kp + 1) as! u32) };
        idx -= p3;
        k = kp;
        let mag3: i64 = k0_3 - kp;
        let val3: i32 = if neg3 { -(mag3 as! i32) } else { mag3 as! i32 };
        y[pos] = val3;
        pos += 1;
        yy_i += mag3 * mag3;
    }

    let p2_idx = pos + 1;
    guard pos >= 0 && pos < y.len && p2_idx >= 0 && p2_idx < y.len else { return yy_i; }
    // n == 2
    let p2: u32 = ((2 * k + 1) as! u32);
    var neg2 = false;
    if idx >= p2 {
        neg2 = true;
        idx -= p2;
    }
    let k0_2 = k;
    k = ((idx + 1) >> 1);
    if k != 0 {
        idx -= (2 * k - 1) as! u32;
    }
    let mag2: i64 = k0_2 - k;
    let val2: i32 = if neg2 { -(mag2 as! i32) } else { mag2 as! i32 };
    y[pos] = val2;
    yy_i += mag2 * mag2;

    // n == 1
    let val1: i32 = if idx != 0 { -(k as! i32) } else { k as! i32 };
    y[p2_idx] = val1;
    yy_i += k * k;
    return yy_i;
}

checkfree fn celt_cwrsi_sparse(n_in: i64, k_in: i64, idx_in: u32, nz_pos: i32[:], nz_val: i32[:]) -> i64, i64 {
    guard n_in >= 2 && n_in <= 176 && k_in >= 1 && k_in <= 32 && nz_pos.len >= 32 && nz_val.len >= 32 else {
        return 0, 0;
    }
    var n = n_in;
    var k = k_in;
    var idx = idx_in;
    var pos:  i64 = 0;
    var yy_i: i64 = 0;
    var cnt:  i64 = 0;

    while n > 3 {
        if k == 0 {
            return cnt, yy_i;
        }
        if k == 1 {
            let idx_i: i64 = idx;
            let dst = if idx_i < n { pos + idx_i } else { pos + (2 * n - 1 - idx_i) };
            let val: i32 = if idx_i < n { 1 } else { -1 };
            if dst >= 0 && dst < n_in && cnt >= 0 && cnt < 32 {
                nz_pos[cnt] = dst as! i32;
                nz_val[cnt] = val;
                cnt += 1;
            }
            return cnt, yy_i + 1;
        }
        if k == 2 {
            let idx_i: i64 = idx;
            let n2 = n * n;
            guard idx_i >= 0 && idx_i < 2 * n2 else { return cnt, yy_i; }
            let neg1 = idx_i >= n2;
            let sq_arg: i64 = if !neg1 { n2 - 1 - idx_i } else { idx_i - n2 };
            let d:      i64 = (celt_isqrt32(sq_arg as! u32) as i64) + 1;
            let rem:    i64 = if !neg1 { idx_i - (n2 - d * d) } else { idx_i - (n2 + (d - 1) * (d - 1)) };
            let p1 = pos + (n - d);
            if rem == 0 {
                if p1 >= 0 && p1 < n_in && cnt >= 0 && cnt < 32 {
                    nz_pos[cnt] = p1 as! i32;
                    nz_val[cnt] = if neg1 { -2 } else { 2 };
                    cnt += 1;
                }
                return cnt, yy_i + 4;
            }
            if p1 >= 0 && p1 < n_in && cnt >= 0 && cnt < 32 {
                nz_pos[cnt] = p1 as! i32;
                nz_val[cnt] = if neg1 { -1 } else { 1 };
                cnt += 1;
            }
            let rem_d = d - 1;
            let idx2 = rem - 1;
            let p2 = if idx2 < rem_d { p1 + 1 + idx2 } else { p1 + 1 + (2 * rem_d - 1 - idx2) };
            let v2: i32 = if idx2 < rem_d { 1 } else { -1 };
            if p2 >= 0 && p2 < n_in && cnt >= 0 && cnt < 32 {
                nz_pos[cnt] = p2 as! i32;
                nz_val[cnt] = v2;
                cnt += 1;
            }
            return cnt, yy_i + 2;
        }
        guard pos >= 0 && pos < n_in else { return cnt, yy_i; }
        if k >= n {
            guard n >= 0 && n < 15 else { return cnt, yy_i; }
            let row_off: i64 = CELT_PVQ_U_ROW_OFF[n];
            let p_idx = row_off + k + 1;
            let q_idx = row_off + n;
            guard p_idx >= 0 && p_idx < 1272 && q_idx >= 0 && q_idx < 1272 else { return cnt, yy_i; }
            var p: u32 = CELT_PVQ_U_DATA[p_idx];
            var neg = false;
            if idx >= p {
                neg = true;
                idx -= p;
            }
            let k0 = k;
            let q: u32 = CELT_PVQ_U_DATA[q_idx];
            if q > idx {
                k = n;
                loop {
                    k -= 1;
                    guard k >= 0 && k < 15 else { return cnt, yy_i; }
                    let ui = CELT_PVQ_U_ROW_OFF[k] + n;
                    guard ui >= 0 && ui < 1272 else { return cnt, yy_i; }
                    p = CELT_PVQ_U_DATA[ui];
                    if p <= idx {
                        break;
                    }
                }
            } else {
                let ui0 = row_off + k;
                guard ui0 >= 0 && ui0 < 1272 else { return cnt, yy_i; }
                p = CELT_PVQ_U_DATA[ui0];
                while p > idx {
                    k -= 1;
                    let ui = row_off + k;
                    guard ui >= 0 && ui < 1272 else { return cnt, yy_i; }
                    p = CELT_PVQ_U_DATA[ui];
                }
            }
            idx -= p;
            let mag: i64 = k0 - k;
            if mag != 0 && cnt >= 0 && cnt < 32 {
                nz_pos[cnt] = pos as! i32;
                nz_val[cnt] = if neg { -(mag as! i32) } else { mag as! i32 };
                cnt += 1;
            }
            pos += 1;
            yy_i += mag * mag;
            n -= 1;
        } else {
            // Exact branchless binary search on precomputed `H(d, k) = (U(d, k) + U(d, k+1)) >> 1` for `3 <= k < n`.
            guard k >= 3 && k < 14 && n >= 0 && n <= n_in else { return cnt, yy_i; }
            let row_k: i64 = CELT_PVQ_U_ROW_OFF[k];
            let rk_end = row_k + n + 1;
            guard row_k >= 0 && rk_end >= row_k && rk_end <= 1272 else { return cnt, yy_i; }
            let h_row = CELT_PVQ_H_DATA[row_k..rk_end];
            guard h_row.len >= n + 1 && k < h_row.len && n < h_row.len else {
                return cnt, yy_i;
            }
            let h_n: u32 = h_row[n];
            guard h_n > 0 else { return cnt, yy_i; }
            let neg = idx >= h_n;
            let target: u32 = if neg { idx - h_n } else { h_n - 1 - idx };
            // First nonzero pulse in PVQ lies at `pos == 0` (`d == n`) ~61% of the time and `pos <= 3` ~91%.
            // Probe `h_row[n - 1]` (same cache line as `h_n`) BEFORE touching the cold `h_row[k]` entry.
            guard n - 1 >= k && n - 1 < h_row.len else { return cnt, yy_i; }
            var lo = k;
            var hi = n;
            var h_lo: u32 = 0;
            var h_hi: u32 = h_n;
            let h_m1 = h_row[n - 1];
            if target >= h_m1 {
                lo = n - 1;
                h_lo = h_m1;
            } else {
                let h_k: u32 = h_row[k];
                if target < h_k {
                    pos += n - k;
                    idx -= h_n - h_k;
                    n = k;
                    continue;
                }
                h_lo = h_k;
                hi = n - 1;
                h_hi = h_m1;
                var step: i64 = 1;
                while hi - lo > step {
                    let probe = hi - step;
                    guard probe >= 0 && probe < h_row.len else { return cnt, yy_i; }
                    let h_p = h_row[probe];
                    if target >= h_p {
                        lo = probe;
                        h_lo = h_p;
                        break;
                    }
                    hi = probe;
                    h_hi = h_p;
                    step <<= 1;
                }
                while hi - lo > 1 {
                    let mid = (lo + hi) >> 1;
                    guard mid >= 0 && mid < h_row.len else { return cnt, yy_i; }
                    let h_m = h_row[mid];
                    let lt = target < h_m;
                    hi = if lt { mid } else { hi };
                    lo = if lt { lo } else { mid };
                    h_hi = if lt { h_m } else { h_hi };
                    h_lo = if lt { h_lo } else { h_m };
                }
            }
            let d = hi;
            pos += n - d;
            idx = if neg { target - h_lo } else { h_hi - 1 - target };
            let k0 = k;
            var p: u32 = 0;
            let k1 = k - 1;
            guard k1 >= 0 && k1 < 15 else { return cnt, yy_i; }
            let ui1 = CELT_PVQ_U_ROW_OFF[k1] + d;
            guard ui1 >= 0 && ui1 < 1272 else { return cnt, yy_i; }
            p = CELT_PVQ_U_DATA[ui1];
            k = k1;
            if p > idx {
                loop {
                    k -= 1;
                    guard k >= 0 && k < 15 else { return cnt, yy_i; }
                    let ui = CELT_PVQ_U_ROW_OFF[k] + d;
                    guard ui >= 0 && ui < 1272 else { return cnt, yy_i; }
                    p = CELT_PVQ_U_DATA[ui];
                    if p <= idx {
                        break;
                    }
                }
            }
            idx -= p;
            let mag: i64 = k0 - k;
            if mag != 0 && pos >= 0 && pos < n_in && cnt >= 0 && cnt < 32 {
                nz_pos[cnt] = pos as! i32;
                nz_val[cnt] = if neg { -(mag as! i32) } else { mag as! i32 };
                cnt += 1;
            }
            yy_i += mag * mag;
            pos += 1;
            n = d - 1;
        }
    }

    if n == 3 {
        if k == 0 {
            return cnt, yy_i;
        }
        let q3: u32 = ((2 * k * k + 2 * k + 1) as! u32);
        var neg3 = false;
        if idx >= q3 {
            neg3 = true;
            idx -= q3;
        }
        let k0_3 = k;
        let kp: i64 = if idx == 0 { 0 } else { (celt_isqrt32(2 * idx - 1) + 1) >> 1 };
        let p3: u32 = if kp == 0 { 0 } else { ((2 * kp * kp - 2 * kp + 1) as! u32) };
        idx -= p3;
        k = kp;
        let mag3: i64 = k0_3 - kp;
        if mag3 != 0 && pos >= 0 && pos < n_in && cnt >= 0 && cnt < 32 {
            nz_pos[cnt] = pos as! i32;
            nz_val[cnt] = if neg3 { -(mag3 as! i32) } else { mag3 as! i32 };
            cnt += 1;
        }
        pos += 1;
        yy_i += mag3 * mag3;
    }

    let p2_idx = pos + 1;
    // n == 2
    let p2: u32 = ((2 * k + 1) as! u32);
    var neg2 = false;
    if idx >= p2 {
        neg2 = true;
        idx -= p2;
    }
    let k0_2 = k;
    k = ((idx + 1) >> 1);
    if k != 0 {
        idx -= (2 * k - 1) as! u32;
    }
    let mag2: i64 = k0_2 - k;
    if mag2 != 0 && pos >= 0 && pos < n_in && cnt >= 0 && cnt < 32 {
        nz_pos[cnt] = pos as! i32;
        nz_val[cnt] = if neg2 { -(mag2 as! i32) } else { mag2 as! i32 };
        cnt += 1;
    }
    yy_i += mag2 * mag2;

    // n == 1
    if k != 0 && p2_idx >= 0 && p2_idx < n_in && cnt >= 0 && cnt < 32 {
        nz_pos[cnt] = p2_idx as! i32;
        nz_val[cnt] = if idx != 0 { -(k as! i32) } else { k as! i32 };
        cnt += 1;
    }
    yy_i += k * k;
    return cnt, yy_i;
}

inline fn celt_decode_pulses(y: i32[:], n: i64, k: i64, ec: OpusRangeDec&, pkt: const u8[:]) -> f32 {
    let v = celt_pvq_v(n, k);
    let idx = ec.ec_dec_uint(pkt, v);
    return celt_cwrsi(n, k, idx, y);
}

checkfree fn celt_renormalise_vector(x: f32[:], n: i64, gain: f32) {
    guard n >= 0 && n <= x.len else { return; }
    var energy: f32 = CELT_EPSILON;
    for i in n {
        energy += x[i] * x[i];
    }
    let g: f32 = gain * celt_rsqrt_pos_f32(energy);
    for i in n {
        x[i] *= g;
    }
}

checkfree fn celt_exp_rotation1(x: f32[:], len: i64, stride: i64, c: f32, s: f32) {
    guard stride >= 1 && len >= 0 && len <= x.len && stride <= len else { return; }
    let ms = -s;
    let lim = len - stride;
    let x_hi = x[stride..len];
    guard x_hi.len >= lim else { return; }
    let b_lim = len - 2 * stride;
    if stride >= 4 {
        let fg = lim >> 2;
        for g in fg {
            let base = g * 4;
            let be = base + 4;
            guard base >= 0 && be >= base && be <= lim else { break; }
            let x0 = x[base..be];
            let x1 = x_hi[base..be];
            for ch in 4 {
                let v1 = x0[ch];
                let v2 = x1[ch];
                x1[ch] = c * v2 + s * v1;
                x0[ch] = c * v1 + ms * v2;
            }
        }
        let f_tail = fg * 4;
        guard f_tail >= 0 && f_tail <= lim else { return; }
        for i in f_tail..lim {
            let v1 = x[i];
            let v2 = x_hi[i];
            x_hi[i] = c * v2 + s * v1;
            x[i] = c * v1 + ms * v2;
        }
        if b_lim > 0 {
            let bg = b_lim >> 2;
            let b_tail = b_lim - bg * 4;
            var k: i64 = b_lim - 4;
            for _ in bg {
                guard k >= 0 && k < lim - 3 else { break; }
                let x0 = x[k..k + 4];
                let x1 = x_hi[k..k + 4];
                for ch in 4 {
                    let v1 = x0[ch];
                    let v2 = x1[ch];
                    x1[ch] = c * v2 + s * v1;
                    x0[ch] = c * v1 + ms * v2;
                }
                k -= 4;
            }
            for t in b_tail {
                let i = b_tail - 1 - t;
                guard i >= 0 && i < lim else { break; }
                let v1 = x[i];
                let v2 = x_hi[i];
                x_hi[i] = c * v2 + s * v1;
                x[i] = c * v1 + ms * v2;
            }
        }
        return;
    }
    for i in lim {
        let x1 = x[i];
        let x2 = x_hi[i];
        x_hi[i] = c * x2 + s * x1;
        x[i] = c * x1 + ms * x2;
    }
    if b_lim > 0 {
        for k in b_lim {
            let i = b_lim - 1 - k;
            guard i >= 0 && i < lim else { break; }
            let x1 = x[i];
            let x2 = x_hi[i];
            x_hi[i] = c * x2 + s * x1;
            x[i] = c * x1 + ms * x2;
        }
    }
}

// Specialized stride-1 Givens rotation using 2-step fused matrix updates to halve
// the serial FP recurrence latency in both forward and backward sweeps.
checkfree fn celt_exp_rotation1_s1(x: f32[:], len: i64, c: f32, s: f32) {
    guard len >= 2 && len <= x.len else { return; }
    let ms = -s;
    let cc = c * c;
    let cs = c * s;
    let ss = s * s;
    let cms = -cs;
    let lim = len - 1;
    let x_hi = x[1..len];
    guard x_hi.len >= lim else { return; }
    var prev = x[0];
    var i: i64 = 0;
    while i >= 0 && i + 2 <= lim {
        let i1 = i + 1;
        let x1 = x_hi[i];
        let x2 = x_hi[i1];
        x[i] = c * prev + ms * x1;
        x[i1] = cs * prev + cc * x1 + ms * x2;
        prev = ss * prev + (cs * x1 + c * x2);
        i += 2;
    }
    if i >= 0 && i < lim {
        let x2 = x_hi[i];
        x[i] = c * prev + ms * x2;
        prev = c * x2 + s * prev;
    }
    x[lim] = prev;
    if len >= 3 {
        let b_cnt = len - 2;
        var next = x[len - 2];
        var j: i64 = b_cnt - 1;
        while j >= 1 && j < lim {
            let j0 = j - 1;
            let x1 = x[j];
            let x0 = x[j0];
            x_hi[j] = c * next + s * x1;
            x_hi[j0] = cms * next + cc * x1 + s * x0;
            next = ss * next + (c * x0 + cms * x1);
            j -= 2;
        }
        if j == 0 {
            let x1 = x[0];
            x_hi[0] = c * next + s * x1;
            next = c * x1 + ms * next;
        }
        x[0] = next;
    }
}

checkfree fn celt_exp_rotation(x: f32[:], len_in: i64, dir: i32, stride: i64, k: i64, spread: i32) {
    guard len_in >= 0 && len_in <= x.len && stride > 0 && k >= 0 else { return; }
    if 2 * k >= len_in || spread == CELT_SPREAD_NONE {
        return;
    }
    let factor: i64 = if spread == CELT_SPREAD_LIGHT {
        15
    } else if spread == CELT_SPREAD_NORMAL {
        10
    } else {
        5
    };
    let gain:  f32 = (len_in as f32) / ((len_in + factor * k));
    let theta: f32 = 0.5 * gain * gain;
    // `a = (pi/2) * theta` is in `[0, pi/4]`; degree-6/7 Horner gives exact `f32` cos & sin with zero divisions.
    let a:  f32 = 1.5707963267948966 * theta;
    let a2: f32 = a * a;
    let c:  f32 = 1.0 + a2 * (-0.5 + a2 * (0.041666668 - a2 * 0.0013888889));
    let s:  f32 = a * (1.0 + a2 * (-0.16666667 + a2 * (0.0083333338 - a2 * 0.0001984127)));

    var stride2: i64 = 0;
    if len_in >= 8 * stride {
        stride2 = 1;
        while (stride2 * stride2 + stride2) * stride + (stride >> 2) < len_in {
            stride2 += 1;
        }
    }
    if stride == 1 {
        if dir < 0 {
            if stride2 != 0 {
                celt_exp_rotation1(x[..len_in], len_in, stride2, s, c);
            }
            celt_exp_rotation1_s1(x[..len_in], len_in, c, s);
        } else {
            celt_exp_rotation1_s1(x[..len_in], len_in, c, -s);
            if stride2 != 0 {
                celt_exp_rotation1(x[..len_in], len_in, stride2, s, -c);
            }
        }
        return;
    }
    let sub_len: i64 = if stride == 2 {
        len_in >> 1
    } else if stride == 4 {
        len_in >> 2
    } else if stride == 8 {
        len_in >> 3
    } else if stride == 16 {
        len_in >> 4
    } else if stride > 0 {
        celt_sudiv(len_in as! i32, stride as! i32)
    } else {
        0
    };
    guard sub_len > 0 else { return; }
    for i in stride {
        let off = i * sub_len;
        let off_e = off + sub_len;
        guard off >= 0 && off <= off_e && off_e <= x.len else { break; }
        let x_sub = x[off..off_e];
        if dir < 0 {
            if stride2 != 0 {
                celt_exp_rotation1(x_sub, sub_len, stride2, s, c);
            }
            celt_exp_rotation1_s1(x_sub, sub_len, c, s);
        } else {
            celt_exp_rotation1_s1(x_sub, sub_len, c, -s);
            if stride2 != 0 {
                celt_exp_rotation1(x_sub, sub_len, stride2, s, -c);
            }
        }
    }
}

checkfree fn celt_zero_f32(x: f32[:], n: i64) {
    guard n >= 0 && n <= x.len else { return; }
    for i in n {
        x[i] = 0.0;
    }
}

checkfree inline fn celt_zero_small(x: f32[:], n: i64) {
    guard n >= 0 && n <= x.len else { return; }
    if n <= 16 {
        let groups = n >> 2;
        for g in groups {
            let i = g * 4;
            guard i >= 0 && i + 3 < n else { break; }
            x[i] = 0.0;
            x[i + 1] = 0.0;
            x[i + 2] = 0.0;
            x[i + 3] = 0.0;
        }
        let tail = groups * 4;
        guard tail >= 0 && tail <= n else { return; }
        for i in tail..n {
            x[i] = 0.0;
        }
        return;
    }
    celt_zero_f32(x, n);
}

checkfree fn celt_scale_i32_to_f32(dst: f32[:], src: const i32[:], n: i64, g: f32) {
    guard n >= 0 && n <= dst.len && n <= src.len else { return; }
    for i in n {
        dst[i] = g * src[i];
    }
}

checkfree fn celt_scale_copy_f32(dst: f32[:], src: const f32[:], n: i64, scale: f32) {
    guard n >= 0 && n <= dst.len && n <= src.len else { return; }
    for i in n {
        dst[i] = scale * src[i];
    }
}

checkfree fn celt_extract_collapse_mask(iy: const i32[:], n: i64, b_blocks: i64) -> u32 {
    if b_blocks <= 1 {
        return 1;
    }
    guard n >= 0 && n <= iy.len else { return 0; }
    let n0 = if b_blocks == 2 {
        n >> 1
    } else if b_blocks == 4 {
        n >> 2
    } else if b_blocks == 8 {
        n >> 3
    } else if b_blocks > 0 {
        n / b_blocks
    } else {
        n
    };
    guard n0 >= 0 else { return 0; }
    var mask: u32 = 0;
    let one: u32 = 1;
    for i in b_blocks {
        let base = i * n0;
        var tmp: i32 = 0;
        for j in n0 {
            let idx = base + j;
            guard idx >= 0 && idx < n else { break; }
            tmp |= iy[idx];
        }
        if tmp != 0 {
            mask |= one << (i as! u32);
        }
    }
    return mask;
}

inline fn celt_block_idx(p: i64, n0: i64, b_blocks: i64) -> i64 {
    if b_blocks == 2 {
        return if p < n0 { 0 } else { 1 };
    }
    if b_blocks == 4 {
        let n2 = n0 << 1;
        return if p < n2 {
            if p < n0 { 0 } else { 1 }
        } else {
            if p < n2 + n0 { 2 } else { 3 }
        };
    }
    if b_blocks == 8 {
        let n4 = n0 << 2;
        if p < n4 {
            let n2 = n0 << 1;
            return if p < n2 {
                if p < n0 { 0 } else { 1 }
            } else {
                if p < n2 + n0 { 2 } else { 3 }
            };
        } else {
            let q = p - n4;
            let n2 = n0 << 1;
            let off = if q < n2 {
                if q < n0 { 0 } else { 1 }
            } else {
                if q < n2 + n0 { 2 } else { 3 }
            };
            return 4 + off;
        }
    }
    return if n0 > 0 { celt_sudiv(p as! i32, n0 as! i32) } else { 0 };
}

checkfree fn celt_alg_unquant(
    x:        f32[:],
    n:        i64,
    k:        i64,
    spread:   i32,
    b_blocks: i64,
    iy:       i32[:],
    ec:       OpusRangeDec&,
    pkt:      const u8[:],
    gain:     f32,
) -> u32 {
    guard n >= 2 && n <= 176 && n <= iy.len && n <= x.len && k > 0 else { return 0; }
    if n == 2 && k <= 1073741823 {
        let idx: i64 = ec.ec_dec_uint(pkt, (4 * k) as! u32);
        let p2 = 2 * k + 1;
        var rem = idx;
        var neg2 = false;
        if rem >= p2 {
            neg2 = true;
            rem -= p2;
        }
        let k1 = (rem + 1) >> 1;
        if k1 != 0 {
            rem -= 2 * k1 - 1;
        }
        let m0 = k - k1;
        let v0: i64 = if neg2 { -m0 } else { m0 };
        let v1: i64 = if rem != 0 { -k1 } else { k1 };
        let yy_i = m0 * m0 + k1 * k1;
        let inv_r: f32 = if yy_i >= 0 && yy_i <= 256 { CELT_INV_SQRT_INT[yy_i] } else { celt_rsqrt_pos_f32(yy_i) };
        let g:     f32 = gain * inv_r;
        x[0] = g * v0;
        x[1] = g * v1;
        if b_blocks <= 1 {
            return 1;
        }
        let m0_b: u32 = if v0 != 0 { 1 } else { 0 };
        let m1_b: u32 = if v1 != 0 { 2 } else { 0 };
        return m0_b | m1_b;
    }
    if n == 3 && k >= 2 && k <= 400 && x.len >= 3 {
        var idx: u32 = ec.ec_dec_uint(pkt, (4 * k * k + 2) as! u32);
        let q3: u32 = (2 * k * k + 2 * k + 1) as! u32;
        var neg3 = false;
        if idx >= q3 {
            neg3 = true;
            idx -= q3;
        }
        let kp: i64 = if idx == 0 { 0 } else { (celt_isqrt32(2 * idx - 1) + 1) >> 1 };
        let p3: u32 = if kp == 0 { 0 } else { (2 * kp * kp - 2 * kp + 1) as! u32 };
        idx -= p3;
        let m0 = k - kp;
        let v0: i64 = if neg3 { -m0 } else { m0 };

        let p2: u32 = (2 * kp + 1) as! u32;
        var neg2 = false;
        if idx >= p2 {
            neg2 = true;
            idx -= p2;
        }
        let k1: i64 = (idx + 1) >> 1;
        if k1 != 0 {
            idx -= (2 * k1 - 1) as! u32;
        }
        let m1 = kp - k1;
        let v1: i64 = if neg2 { -m1 } else { m1 };
        let v2: i64 = if idx != 0 { -k1 } else { k1 };
        let yy_i = m0 * m0 + m1 * m1 + k1 * k1;
        let inv_r: f32 = if yy_i >= 0 && yy_i <= 256 { CELT_INV_SQRT_INT[yy_i] } else { celt_rsqrt_pos_f32(yy_i) };
        let g:     f32 = gain * inv_r;
        x[0] = g * v0;
        x[1] = g * v1;
        x[2] = g * v2;
        return 1;
    }
    if k == 1 {
        // Fast path for single-pulse PVQ (`V(n, 1) = 2 * n`): skip `iy`, `rsqrt`, and collapse scan.
        let idx: i64 = ec.ec_dec_uint(pkt, (2 * n) as! u32);
        celt_zero_small(x, n);
        let dst = if idx < n { idx } else { 2 * n - 1 - idx };
        let val = if idx < n { gain } else { -gain };
        if dst >= 0 && dst < n {
            x[dst] = val;
        }
        if spread != CELT_SPREAD_NONE && 2 < n {
            celt_exp_rotation(x[..n], n, -1, b_blocks, 1, spread);
        }
        if b_blocks <= 1 {
            return 1;
        }
        let n0: i64 = if b_blocks == 2 {
            n >> 1
        } else if b_blocks == 4 {
            n >> 2
        } else if b_blocks == 8 {
            n >> 3
        } else if b_blocks == 16 {
            n >> 4
        } else {
            celt_sudiv(n as! i32, b_blocks as! i32)
        };
        if n0 <= 0 {
            return 1;
        }
        let one: u32 = 1;
        let blk = celt_block_idx(dst, n0, b_blocks);
        return if blk >= 0 && blk < 32 { one << (blk as! u32) } else { 1 };
    }
    if k == 2 {
        // Closed-form 2-pulse PVQ (`V(n, 2) = 2 * n * n`): exact energy norms (`1` or `1/sqrt(2)`), zero `iy`/`rsqrt`.
        let idx: i64 = ec.ec_dec_uint(pkt, (2 * n * n) as! u32);
        celt_zero_small(x, n);
        let n2 = n * n;
        guard idx >= 0 && idx < 2 * n2 else { return 1; }
        let neg1 = idx >= n2;
        let sq_arg: i64 = if !neg1 { n2 - 1 - idx } else { idx - n2 };
        let d:      i64 = (celt_isqrt32(sq_arg as! u32) as i64) + 1;
        let rem:    i64 = if !neg1 { idx - (n2 - d * d) } else { idx - (n2 + (d - 1) * (d - 1)) };
        let pos1 = n - d;
        var pos2 = pos1;
        if rem == 0 {
            if pos1 >= 0 && pos1 < n {
                x[pos1] = if neg1 { -gain } else { gain };
            }
        } else {
            let g2 = gain * CELT_INV_SQRT2;
            if pos1 >= 0 && pos1 < n {
                x[pos1] = if neg1 { -g2 } else { g2 };
            }
            let rem_d = d - 1;
            let idx2 = rem - 1;
            pos2 = if idx2 < rem_d { pos1 + 1 + idx2 } else { pos1 + 1 + (2 * rem_d - 1 - idx2) };
            if pos2 >= 0 && pos2 < n {
                x[pos2] = if idx2 < rem_d { g2 } else { -g2 };
            }
        }
        if spread != CELT_SPREAD_NONE && 4 < n {
            celt_exp_rotation(x[..n], n, -1, b_blocks, 2, spread);
        }
        if b_blocks <= 1 {
            return 1;
        }
        let n0: i64 = if b_blocks == 2 {
            n >> 1
        } else if b_blocks == 4 {
            n >> 2
        } else if b_blocks == 8 {
            n >> 3
        } else if b_blocks == 16 {
            n >> 4
        } else {
            celt_sudiv(n as! i32, b_blocks as! i32)
        };
        if n0 <= 0 {
            return 1;
        }
        let one: u32 = 1;
        let b1 = celt_block_idx(pos1, n0, b_blocks);
        var cm: u32 = if b1 >= 0 && b1 < 32 { one << (b1 as! u32) } else { 0 };
        if rem != 0 {
            let b2 = celt_block_idx(pos2, n0, b_blocks);
            if b2 >= 0 && b2 < 32 {
                cm |= one << (b2 as! u32);
            }
        }
        return cm;
    }
    if k <= 32 && iy.len >= 64 {
        let v = celt_pvq_v(n, k);
        let idx = ec.ec_dec_uint(pkt, v);
        let nz_pos = iy[0..32];
        let nz_val = iy[32..64];
        let cnt, yy_i = celt_cwrsi_sparse(n, k, idx, nz_pos, nz_val);
        celt_zero_small(x, n);
        var cm: u32 = 0;
        if yy_i > 0 {
            let inv_r: f32 = if yy_i <= 256 { CELT_INV_SQRT_INT[yy_i] } else { celt_rsqrt_pos_f32(yy_i) };
            let g:     f32 = gain * inv_r;
            guard cnt >= 0 && cnt <= 32 else { return 1; }
            if b_blocks <= 1 {
                for i in cnt {
                    let p: i64 = nz_pos[i];
                    if p >= 0 && p < n {
                        x[p] = g * nz_val[i];
                    }
                }
            } else {
                let n0: i64 = if b_blocks == 2 {
                    n >> 1
                } else if b_blocks == 4 {
                    n >> 2
                } else if b_blocks == 8 {
                    n >> 3
                } else if b_blocks == 16 {
                    n >> 4
                } else {
                    celt_sudiv(n as! i32, b_blocks as! i32)
                };
                let one: u32 = 1;
                for i in cnt {
                    let p: i64 = nz_pos[i];
                    if p >= 0 && p < n {
                        x[p] = g * nz_val[i];
                        if n0 > 0 {
                            let blk = celt_block_idx(p, n0, b_blocks);
                            if blk >= 0 && blk < b_blocks && blk < 32 {
                                cm |= one << (blk as! u32);
                            }
                        }
                    }
                }
            }
        }
        if spread != CELT_SPREAD_NONE && 2 * k < n {
            celt_exp_rotation(x[..n], n, -1, b_blocks, k, spread);
        }
        return if b_blocks <= 1 { 1 } else { cm };
    }
    let ryy = celt_decode_pulses(iy[..n], n, k, ec, pkt);
    let g: f32 = gain * celt_rsqrt_pos_f32(ryy);
    celt_scale_i32_to_f32(x, iy, n, g);
    if spread != CELT_SPREAD_NONE && 2 * k < n {
        celt_exp_rotation(x[..n], n, -1, b_blocks, k, spread);
    }
    if b_blocks <= 1 {
        return 1;
    }
    return celt_extract_collapse_mask(iy[..n], n, b_blocks);
}

// ---- hadamard, stereo merge, & band recursion ------------------------------

checkfree fn celt_haar1(x: f32[:], n0_in: i64, stride: i64) {
    let n0 = n0_in >> 1;
    guard stride >= 1 && n0 >= 0 && stride * 2 * n0 <= x.len else { return; }
    // 98%+ of CELT Haar calls use `stride == 1` or `stride == 2`.
    if stride == 1 {
        let len2 = n0 * 2;
        guard len2 >= 0 && len2 <= x.len else { return; }
        var i0: i64 = 0;
        while i0 >= 0 && i0 + 2 <= len2 {
            let x0 = x[i0];
            let x1 = x[i0 + 1];
            x[i0] = CELT_INV_SQRT2 * (x0 + x1);
            x[i0 + 1] = CELT_INV_SQRT2 * (x0 - x1);
            i0 += 2;
        }
        return;
    }
    if stride == 2 {
        let len4 = n0 * 4;
        guard len4 >= 0 && len4 <= x.len else { return; }
        var b: i64 = 0;
        while b >= 0 && b + 4 <= len4 {
            let a0 = x[b];
            let a1 = x[b + 1];
            let b0 = x[b + 2];
            let b1 = x[b + 3];
            x[b] = CELT_INV_SQRT2 * (a0 + b0);
            x[b + 1] = CELT_INV_SQRT2 * (a1 + b1);
            x[b + 2] = CELT_INV_SQRT2 * (a0 - b0);
            x[b + 3] = CELT_INV_SQRT2 * (a1 - b1);
            b += 4;
        }
        return;
    }
    if stride >= 4 {
        for j in n0 {
            let base = j * stride * 2;
            let b1 = base + stride;
            let b2 = b1 + stride;
            guard base >= 0 && b1 >= base && b2 >= b1 && b2 <= x.len else { return; }
            let s0 = x[base..b1];
            let s1 = x[b1..b2];
            guard s0.len >= stride && s1.len >= stride else { return; }
            for i in stride {
                let t1 = CELT_INV_SQRT2 * s0[i];
                let t2 = CELT_INV_SQRT2 * s1[i];
                s0[i] = t1 + t2;
                s1[i] = t1 - t2;
            }
        }
        return;
    }
    for i in stride {
        for j in n0 {
            let idx0 = stride * 2 * j + i;
            let idx1 = idx0 + stride;
            guard idx0 >= 0 && idx0 < x.len && idx1 >= 0 && idx1 < x.len else { return; }
            let t1 = CELT_INV_SQRT2 * x[idx0];
            let t2 = CELT_INV_SQRT2 * x[idx1];
            x[idx0] = t1 + t2;
            x[idx1] = t1 - t2;
        }
    }
}

checkfree fn celt_deinterleave_hadamard(x: f32[:], n0: i64, stride: i64, hadamard: bool, tmp: f32[:]) {
    let n = n0 * stride;
    guard stride >= 1 && n0 >= 0 && n >= 0 && n <= 176 && n <= x.len && n <= tmp.len else { return; }
    if hadamard {
        let ord_base = stride - 2;
        for i in stride {
            let oi = ord_base + i;
            guard oi >= 0 && oi < 18 else { return; }
            let dst_row: i64 = CELT_ORDERY_TABLE[oi];
            let d_off = dst_row * n0;
            for j in n0 {
                let d_idx = d_off + j;
                let s_idx = j * stride + i;
                guard d_idx >= 0 && d_idx < n && s_idx >= 0 && s_idx < n else { return; }
                tmp[d_idx] = x[s_idx];
            }
        }
    } else {
        for i in stride {
            let d_off = i * n0;
            for j in n0 {
                let d_idx = d_off + j;
                let s_idx = j * stride + i;
                guard d_idx >= 0 && d_idx < n && s_idx >= 0 && s_idx < n else { return; }
                tmp[d_idx] = x[s_idx];
            }
        }
    }
    for i in n {
        x[i] = tmp[i];
    }
}

checkfree fn celt_interleave_hadamard(x: f32[:], n0: i64, stride: i64, hadamard: bool, tmp: f32[:]) {
    let n = n0 * stride;
    guard stride >= 1 && n0 >= 0 && n >= 0 && n <= 176 && n <= x.len && n <= tmp.len else { return; }
    if hadamard {
        let ord_base = stride - 2;
        for i in stride {
            let oi = ord_base + i;
            guard oi >= 0 && oi < 18 else { return; }
            let src_row: i64 = CELT_ORDERY_TABLE[oi];
            let s_off = src_row * n0;
            for j in n0 {
                let d_idx = j * stride + i;
                let s_idx = s_off + j;
                guard d_idx >= 0 && d_idx < n && s_idx >= 0 && s_idx < n else { return; }
                tmp[d_idx] = x[s_idx];
            }
        }
    } else {
        for i in stride {
            let s_off = i * n0;
            for j in n0 {
                let d_idx = j * stride + i;
                let s_idx = s_off + j;
                guard d_idx >= 0 && d_idx < n && s_idx >= 0 && s_idx < n else { return; }
                tmp[d_idx] = x[s_idx];
            }
        }
    }
    for i in n {
        x[i] = tmp[i];
    }
}

checkfree fn celt_stereo_merge(x: f32[:], y: f32[:], mid: f32, n: i64) {
    guard n >= 0 && n <= x.len && n <= y.len else { return; }
    var xp:   f32 = 0.0;
    var side: f32 = 0.0;
    for j in n {
        xp += y[j] * x[j];
        side += y[j] * y[j];
    }
    xp *= mid;
    let m2 = mid * mid;
    let el = m2 + side - 2.0 * xp;
    let er = m2 + side + 2.0 * xp;
    if er < 6e-4 || el < 6e-4 {
        for j in n {
            y[j] = x[j];
        }
        return;
    }
    let lgain: f32 = celt_rsqrt_pos_f32(el);
    let rgain: f32 = celt_rsqrt_pos_f32(er);
    for j in n {
        let l = mid * x[j];
        let r = y[j];
        x[j] = lgain * (l - r);
        y[j] = rgain * (l + r);
    }
}

inline fn celt_compute_qn(n: i32, b: i32, offset: i32, pulse_cap: i32, stereo: bool) -> i32 {
    var n2: i32 = 2 * n - 1;
    if stereo && n == 2 {
        n2 -= 1;
    }
    var qb = celt_sudiv(b + n2 * offset, n2);
    qb = min(b - pulse_cap - (4 << CELT_BITRES), qb);
    qb = min(8 << CELT_BITRES, qb);
    if qb < (1 << (CELT_BITRES - 1)) {
        return 1;
    }
    let shift = 14 - (qb >> CELT_BITRES);
    var qn = CELT_EXP2_TABLE8[qb & 7] >> shift;
    qn = ((qn + 1) >> 1) << 1;
    return qn;
}

fn celt_compute_theta(
    ctx:     CeltBandCtx&,
    sctx:    CeltSplitCtx&,
    n:       i64,
    b_in:    i32,
    b_blk:   i64,
    b0:      i64,
    lm:      i32,
    stereo:  bool,
    fill_in: u32,
    ec:      OpusRangeDec&,
    pkt:     const u8[:],
) -> i32, u32 {
    // Returns updated `(b, fill)`.
    guard ctx.band >= 0 && ctx.band < CELT_NB_EBANDS else { return b_in, fill_in; }
    var b = b_in;
    var fill = fill_in;
    let n_i32 = n as! i32;
    let pulse_cap: i32 = CELT_LOGN[ctx.band] + (lm << CELT_BITRES);
    let off_sub:   i32 = if stereo && n == 2 { CELT_QTHETA_TWOPHASE } else { CELT_QTHETA_OFFSET };
    let offset:    i32 = (pulse_cap >> 1) - off_sub;
    var qn = celt_compute_qn(n_i32, b, offset, pulse_cap, stereo);
    if stereo && ctx.band >= ctx.intensity {
        qn = 1;
    }

    var itheta: i32 = 0;
    var inv = false;
    let tell: i32 = ec.ec_tell_frac() as! i32;
    if qn != 1 {
        if stereo && n > 2 {
            let p0: i32 = 3;
            let x0: i32 = qn >> 1;
            let ft: i32 = p0 * (x0 + 1) + x0;
            let fs: i32 = ec.ec_decode(ft as! u32) as! i32;
            let x: i32 = if fs < (x0 + 1) * p0 {
                celt_sudiv(fs, p0)
            } else {
                x0 + 1 + (fs - (x0 + 1) * p0)
            };
            let fl: i32 = if x <= x0 { p0 * x } else { (x - 1 - x0) + (x0 + 1) * p0 };
            let fh: i32 = if x <= x0 { p0 * (x + 1) } else { (x - x0) + (x0 + 1) * p0 };
            ec.ec_update(pkt, fl as! u32, fh as! u32, ft as! u32);
            itheta = x;
        } else if b0 > 1 || stereo {
            itheta = ec.ec_dec_uint(pkt, (qn + 1) as! u32) as! i32;
        } else {
            let half = qn >> 1;
            let ft: i32 = (half + 1) * (half + 1);
            let fm: i32 = ec.ec_decode(ft as! u32) as! i32;
            var fl: i32 = 0;
            var fs: i32 = 1;
            if fm < ((half * (half + 1)) >> 1) {
                let sq = celt_isqrt32(((8 * fm + 1) as! u32)) as! i32;
                itheta = (sq - 1) >> 1;
                fs = itheta + 1;
                fl = (itheta * (itheta + 1)) >> 1;
            } else {
                let sq = celt_isqrt32(((8 * (ft - fm - 1) + 1) as! u32)) as! i32;
                itheta = (2 * (qn + 1) - sq) >> 1;
                fs = qn + 1 - itheta;
                fl = ft - (((qn + 1 - itheta) * (qn + 2 - itheta)) >> 1);
            }
            ec.ec_update(pkt, fl as! u32, (fl + fs) as! u32, ft as! u32);
        }
        if qn >= 2 {
            let qh: i64 = qn >> 1;
            if (qn & 1) == 0 && qh >= 1 && qh <= 128 && itheta >= 0 && itheta <= qn {
                itheta = (((itheta as! u64) * CELT_THETA_DIV_MUL[qh]) >> 16) as! i32;
            } else {
                itheta = (itheta * 16384) / qn;
            }
        }
    } else if stereo {
        if b > (2 << CELT_BITRES) && ctx.remaining_bits > (2 << CELT_BITRES) {
            inv = ec.ec_dec_bit_logp(pkt, 2) != 0;
        }
        if ctx.disable_inv {
            inv = false;
        }
        itheta = 0;
    }

    let qalloc: i32 = (ec.ec_tell_frac() as! i32) - tell;
    b -= qalloc;

    var imid:  i32 = 0;
    var iside: i32 = 0;
    var delta: i32 = 0;
    let one: u32 = 1;
    let b_u32 = b_blk as! u32;
    if itheta == 0 {
        imid = 32767;
        iside = 0;
        fill &= (one << b_u32) - 1;
        delta = -16384;
    } else if itheta == 16384 {
        imid = 0;
        iside = 32767;
        fill &= ((one << b_u32) - 1) << b_u32;
        delta = 16384;
    } else {
        imid = celt_bitexact_cos(itheta);
        iside = celt_bitexact_cos(16384 - itheta);
        delta = celt_frac_mul16((n_i32 - 1) << 7, celt_bitexact_log2tan(iside, imid));
    }

    sctx.inv = inv;
    sctx.imid = imid;
    sctx.iside = iside;
    sctx.delta = delta;
    sctx.itheta = itheta;
    sctx.qalloc = qalloc;
    return b, fill;
}

fn celt_quant_band_n1(
    ctx:             CeltBandCtx&,
    x:               f32[:],
    y:               f32[:],
    stereo:          bool,
    lowband_out:     f32[:],
    has_lowband_out: bool,
    ec:              OpusRangeDec&,
    pkt:             const u8[:],
) -> u32 {
    let ch_count: i64 = if stereo { 2 } else { 1 };
    guard x.len >= 1 && (!stereo || y.len >= 1) && (!has_lowband_out || lowband_out.len >= 1) else {
        return 0;
    }
    for c in ch_count {
        var sign: u32 = 0;
        if ctx.remaining_bits >= (1 << CELT_BITRES) {
            sign = ec.ec_dec_bits(pkt, 1);
            ctx.remaining_bits -= 1 << CELT_BITRES;
        }
        let val: f32 = if sign != 0 { -1.0 } else { 1.0 };
        if c == 0 {
            x[0] = val;
        } else {
            y[0] = val;
        }
    }
    if has_lowband_out {
        lowband_out[0] = x[0];
    }
    return 1;
}

recursive fn celt_quant_partition(
    ctx:         CeltBandCtx&,
    x:           f32[:],
    n_in:        i64,
    b_in:        i32,
    b_blk_in:    i64,
    lowband:     f32[:],
    has_lowband: bool,
    lm_in:       i32,
    gain:        f32,
    fill_in:     u32,
    pvq_iy:      i32[:],
    ec:          OpusRangeDec&,
    pkt:         const u8[:],
) -> u32 {
    var n = n_in;
    var b = b_in;
    var b_blk = b_blk_in;
    let b0 = b_blk_in;
    var lm = lm_in;
    var fill = fill_in;
    var cm: u32 = 0;

    let row_idx: i64 = ((lm + 1)) * CELT_NB_EBANDS + ctx.band;
    guard row_idx >= 0 && row_idx < CELT_CACHE_INDEX50.len else { return 0; }
    let cache_base: i64 = CELT_CACHE_INDEX50[row_idx];
    guard cache_base >= 0 && cache_base + 64 <= CELT_CACHE_BITS50.len else { return 0; }
    let row = CELT_CACHE_BITS50[cache_base..cache_base + 64];
    guard row.len >= 64 else { return 0; }
    let max_idx: i64 = row[0];
    guard max_idx >= 0 && max_idx < 64 else { return 0; }
    let max_cache_bits: i32 = row[max_idx];

    if lm != -1 && b > max_cache_bits + 12 && n > 2 {
        n >>= 1;
        lm -= 1;
        let n2 = n * 2;
        guard lm >= -1 && n > 0 && n <= n2 && n2 <= x.len && (!has_lowband || n2 <= lowband.len) else {
            return 0;
        }
        if b_blk == 1 {
            fill = (fill & 1) | (fill << 1);
        }
        b_blk = (b_blk + 1) >> 1;

        var sctx = CeltSplitCtx {};
        b, fill = celt_compute_theta(ctx, sctx, n, b, b_blk, b0, lm, false, fill, ec, pkt);
        let mid:  f32 = sctx.imid * (1.0 / 32768.0);
        let side: f32 = sctx.iside * (1.0 / 32768.0);
        var delta = sctx.delta;

        if b0 > 1 && (sctx.itheta & 0x3FFF) != 0 {
            if sctx.itheta > 8192 {
                delta -= delta >> (4 - lm);
            } else {
                let d_step = delta + (((n as! i32) << CELT_BITRES) >> (5 - lm));
                delta = if d_step < 0 { d_step } else { 0 };
            }
        }
        let bd = b - delta;
        let sd = if bd < 0 { -((-bd) >> 1) } else { bd >> 1 };
        let mb_lim = if sd < b { sd } else { b };
        var mbits = if mb_lim > 0 { mb_lim } else { 0 };
        var sbits = b - mbits;
        ctx.remaining_bits -= sctx.qalloc;

        let x_lo = x[0..n];
        let x_hi = x[n..n2];
        let lb_lo = if has_lowband { lowband[0..n] } else { lowband };
        let lb_hi = if has_lowband { lowband[n..n2] } else { lowband };
        let b_u32 = b_blk as! u32;
        let b0_half_u32 = (b0 >> 1) as! u32;

        var rebalance = ctx.remaining_bits;
        if mbits >= sbits {
            cm = celt_quant_partition(ctx, x_lo, n, mbits, b_blk, lb_lo, has_lowband, lm, gain * mid, fill, pvq_iy, ec, pkt);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 0 {
                sbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_partition(
                ctx, x_hi, n, sbits, b_blk, lb_hi, has_lowband, lm, gain * side, fill >> b_u32, pvq_iy, ec, pkt,
            ) << b0_half_u32;
        } else {
            cm = celt_quant_partition(
                ctx, x_hi, n, sbits, b_blk, lb_hi, has_lowband, lm, gain * side, fill >> b_u32, pvq_iy, ec, pkt,
            ) << b0_half_u32;
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 16384 {
                mbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_partition(ctx, x_lo, n, mbits, b_blk, lb_lo, has_lowband, lm, gain * mid, fill, pvq_iy, ec, pkt);
        }
    } else {
        // Inline unrolled 6-step branchless `bits2pulses` lookup over `row[0..64]`.
        var lo: i32 = 0;
        var hi: i32 = row[0];
        let bits = b - 1;
        let m0 = (lo + hi + 1) >> 1; let g0 = row[m0 & 63] >= bits; hi = if g0 { m0 } else { hi }; lo = if g0 { lo } else { m0 };
        let m1 = (lo + hi + 1) >> 1; let g1 = row[m1 & 63] >= bits; hi = if g1 { m1 } else { hi }; lo = if g1 { lo } else { m1 };
        let m2 = (lo + hi + 1) >> 1; let g2 = row[m2 & 63] >= bits; hi = if g2 { m2 } else { hi }; lo = if g2 { lo } else { m2 };
        let m3 = (lo + hi + 1) >> 1; let g3 = row[m3 & 63] >= bits; hi = if g3 { m3 } else { hi }; lo = if g3 { lo } else { m3 };
        let m4 = (lo + hi + 1) >> 1; let g4 = row[m4 & 63] >= bits; hi = if g4 { m4 } else { hi }; lo = if g4 { lo } else { m4 };
        let m5 = (lo + hi + 1) >> 1; let g5 = row[m5 & 63] >= bits; hi = if g5 { m5 } else { hi }; lo = if g5 { lo } else { m5 };
        let lo_val: i32 = if lo == 0 { -1 } else { row[lo & 63] };
        let hi_val: i32 = row[hi & 63];
        var q:         i32 = if bits - lo_val <= hi_val - bits { lo } else { hi };
        var curr_bits: i32 = if q == 0 { 0 } else { (row[q & 63] as i32) + 1 };
        ctx.remaining_bits -= curr_bits;

        while ctx.remaining_bits < 0 && q > 0 {
            ctx.remaining_bits += curr_bits;
            q -= 1;
            curr_bits = if q == 0 { 0 } else { (row[q & 63] as i32) + 1 };
            ctx.remaining_bits -= curr_bits;
        }

        if q != 0 {
            let k: i64 = if q < 8 { q } else { (8 + (q & 7)) << ((q >> 3) - 1) };
            cm = celt_alg_unquant(x, n, k, ctx.spread, b_blk, pvq_iy, ec, pkt, gain);
        } else {
            let one:     u32 = 1;
            let cm_mask: u32 = (one << (b_blk as! u32)) - 1;
            fill &= cm_mask;
            if fill == 0 {
                celt_zero_f32(x, n);
            } else {
                guard n >= 0 && n <= x.len && (!has_lowband || n <= lowband.len) else { return 0; }
                var seed = ctx.seed;
                if !has_lowband {
                    for j in n {
                        seed = 1664525 * seed + 1013904223;
                        let rv: i32 = (seed as! i32) >> 20;
                        x[j] = rv;
                    }
                    cm = cm_mask;
                } else {
                    for j in n {
                        seed = 1664525 * seed + 1013904223;
                        let tmp: f32 = if (seed & 0x8000) != 0 { 1.0 / 256.0 } else { -1.0 / 256.0 };
                        x[j] = lowband[j] + tmp;
                    }
                    cm = fill;
                }
                ctx.seed = seed;
                celt_renormalise_vector(x, n, gain);
            }
        }
    }
    return cm;
}

checkfree fn celt_wht2_deint_fwd(src: const f32[:], dst: f32[:], n0: i64) {
    let n = n0 * 2;
    guard n0 >= 0 && n >= n0 && n <= src.len && n <= dst.len else { return; }
    let d0 = dst[0..n0];
    let d1 = dst[n0..n];
    guard d0.len >= n0 && d1.len >= n0 else { return; }
    var s: i64 = 0;
    for j in n0 {
        guard s >= 0 && s + 2 <= n else { break; }
        let a = src[s];
        let b = src[s + 1];
        d0[j] = CELT_INV_SQRT2 * (a - b);
        d1[j] = CELT_INV_SQRT2 * (a + b);
        s += 2;
    }
}

checkfree fn celt_wht2_int_inv(src: const f32[:], dst: f32[:], n0: i64) {
    let n = n0 * 2;
    guard n0 >= 0 && n >= n0 && n <= src.len && n <= dst.len else { return; }
    let s0 = src[0..n0];
    let s1 = src[n0..n];
    guard s0.len >= n0 && s1.len >= n0 else { return; }
    var d: i64 = 0;
    for j in n0 {
        guard d >= 0 && d + 2 <= n else { break; }
        let v0 = s1[j];
        let v1 = s0[j];
        dst[d] = CELT_INV_SQRT2 * (v0 + v1);
        dst[d + 1] = CELT_INV_SQRT2 * (v0 - v1);
        d += 2;
    }
}

checkfree fn celt_wht4_deint_fwd(src: const f32[:], dst: f32[:], n0: i64) {
    let n2 = n0 * 2;
    let n3 = n0 * 3;
    let n = n0 * 4;
    guard n0 >= 0 && n2 >= n0 && n3 >= n2 && n >= n3 && n <= src.len && n <= dst.len else { return; }
    let d0 = dst[0..n0];
    let d1 = dst[n0..n2];
    let d2 = dst[n2..n3];
    let d3 = dst[n3..n];
    guard d0.len >= n0 && d1.len >= n0 && d2.len >= n0 && d3.len >= n0 else { return; }
    var s: i64 = 0;
    for j in n0 {
        guard s >= 0 && s + 4 <= n else { break; }
        let x0 = src[s];
        let x1 = src[s + 1];
        let x2 = src[s + 2];
        let x3 = src[s + 3];
        let sum01 = x0 + x1;
        let dif01 = x0 - x1;
        let sum23 = x2 + x3;
        let dif23 = x2 - x3;
        d0[j] = 0.5 * (dif01 + dif23);
        d1[j] = 0.5 * (dif01 - dif23);
        d2[j] = 0.5 * (sum01 - sum23);
        d3[j] = 0.5 * (sum01 + sum23);
        s += 4;
    }
}

checkfree fn celt_wht4_int_inv(src: const f32[:], dst: f32[:], n0: i64) {
    let n2 = n0 * 2;
    let n3 = n0 * 3;
    let n = n0 * 4;
    guard n0 >= 0 && n2 >= n0 && n3 >= n2 && n >= n3 && n <= src.len && n <= dst.len else { return; }
    let s0 = src[0..n0];
    let s1 = src[n0..n2];
    let s2 = src[n2..n3];
    let s3 = src[n3..n];
    guard s0.len >= n0 && s1.len >= n0 && s2.len >= n0 && s3.len >= n0 else { return; }
    var d: i64 = 0;
    for j in n0 {
        guard d >= 0 && d + 4 <= n else { break; }
        let v0 = s3[j];
        let v1 = s0[j];
        let v2 = s2[j];
        let v3 = s1[j];
        let s02 = v0 + v2;
        let d02 = v0 - v2;
        let s13 = v1 + v3;
        let d13 = v1 - v3;
        dst[d] = 0.5 * (s02 + s13);
        dst[d + 1] = 0.5 * (s02 - s13);
        dst[d + 2] = 0.5 * (d02 + d13);
        dst[d + 3] = 0.5 * (d02 - d13);
        d += 4;
    }
}

fn celt_quant_band(
    ctx:                 CeltBandCtx&,
    x:                   f32[:],
    n:                   i64,
    b:                   i32,
    b_blk_in:            i64,
    lowband_in:          f32[:],
    has_lowband:         bool,
    lm:                  i32,
    lowband_out:         f32[:],
    has_lowband_out:     bool,
    gain:                f32,
    lowband_scratch:     f32[:],
    has_lowband_scratch: bool,
    fill_in:             u32,
    pvq_iy:              i32[:],
    had_tmp:             f32[:],
    ec:                  OpusRangeDec&,
    pkt:                 const u8[:],
) -> u32 {
    if n == 1 {
        return celt_quant_band_n1(ctx, x, x, false, lowband_out, has_lowband_out, ec, pkt);
    }
    if b_blk_in == 1 && ctx.tf_change == 0 {
        let cm = celt_quant_partition(ctx, x, n, b, 1, lowband_in, has_lowband, lm, gain, fill_in, pvq_iy, ec, pkt);
        if has_lowband_out && n >= 0 && n <= 176 {
            celt_scale_copy_f32(lowband_out, x, n, CELT_SQRT_N[n]);
        }
        return cm & 1;
    }
    // Fused WHT + deinterleave/interleave fast paths for the dominant `b_blk == 1`, `tf_change in {-1, -2}` cases.
    if b_blk_in == 1 && n >= 0 && n <= had_tmp.len && n <= x.len && (!has_lowband || (has_lowband_scratch && n <= lowband_scratch.len && n <= lowband_in.len)) {
        if ctx.tf_change == -1 && (n & 1) == 0 {
            let n0 = n >> 1;
            let lb = if has_lowband {
                guard n <= lowband_scratch.len else { return 0; }
                celt_wht2_deint_fwd(lowband_in, lowband_scratch, n0);
                lowband_scratch[..n]
            } else {
                lowband_in
            };
            let fill2 = fill_in | (fill_in << 1);
            var cm = celt_quant_partition(ctx, had_tmp[..n], n, b, 2, lb, has_lowband, lm, gain, fill2, pvq_iy, ec, pkt);
            celt_wht2_int_inv(had_tmp, x, n0);
            if has_lowband_out && n >= 0 && n <= 176 {
                celt_scale_copy_f32(lowband_out, x, n, CELT_SQRT_N[n]);
            }
            cm |= cm >> 1;
            return cm & 1;
        }
        if ctx.tf_change == -2 && (n & 3) == 0 {
            let n0 = n >> 2;
            let lb = if has_lowband {
                guard n <= lowband_scratch.len else { return 0; }
                celt_wht4_deint_fwd(lowband_in, lowband_scratch, n0);
                lowband_scratch[..n]
            } else {
                lowband_in
            };
            var fill4 = fill_in | (fill_in << 1);
            fill4 |= fill4 << 2;
            var cm = celt_quant_partition(ctx, had_tmp[..n], n, b, 4, lb, has_lowband, lm, gain, fill4, pvq_iy, ec, pkt);
            celt_wht4_int_inv(had_tmp, x, n0);
            if has_lowband_out && n >= 0 && n <= 176 {
                celt_scale_copy_f32(lowband_out, x, n, CELT_SQRT_N[n]);
            }
            cm |= cm >> 2;
            cm |= cm >> 1;
            return cm & 1;
        }
    }

    let n0 = n;
    var b_blk = b_blk_in;
    var b0 = b_blk_in;
    let long_blocks = b0 == 1;
    var n_b: i64 = if b_blk == 1 {
        n
    } else if b_blk == 2 {
        n >> 1
    } else if b_blk == 4 {
        n >> 2
    } else if b_blk == 8 {
        n >> 3
    } else if b_blk == 16 {
        n >> 4
    } else {
        celt_sudiv(n as! i32, b_blk as! i32)
    };
    var tf_change = ctx.tf_change;
    var recombine:   i64 = if tf_change > 0 { tf_change } else { 0 };
    var time_divide: i64 = 0;
    var fill = fill_in;

    var use_scratch = false;
    if has_lowband_scratch && has_lowband && (recombine != 0 || ((n_b & 1) == 0 && tf_change < 0) || b0 > 1) {
        if n >= 0 && n <= lowband_scratch.len && n <= lowband_in.len {
            lowband_scratch[..n].copy_from(lowband_in[..n]);
        }
        use_scratch = true;
    }
    let lb = if use_scratch { lowband_scratch } else { lowband_in };

    for k in recombine {
        if has_lowband {
            celt_haar1(lb, n >> k, 1 << k);
        }
        let lo: u32 = CELT_BIT_INTERLEAVE_TABLE[fill & 0xF];
        let hi: u32 = CELT_BIT_INTERLEAVE_TABLE[(fill >> 4) & 0xF];
        fill = lo | (hi << 2);
    }
    b_blk >>= recombine;
    n_b <<= recombine;

    while (n_b & 1) == 0 && tf_change < 0 {
        if has_lowband {
            celt_haar1(lb, n_b, b_blk);
        }
        fill |= fill << (b_blk as! u32);
        b_blk <<= 1;
        n_b >>= 1;
        time_divide += 1;
        tf_change += 1;
    }
    b0 = b_blk;
    let n_b0 = n_b;

    if b0 > 1 && has_lowband {
        celt_deinterleave_hadamard(lb, n_b >> recombine, b0 << recombine, long_blocks, had_tmp);
    }

    var cm = celt_quant_partition(ctx, x, n, b, b_blk, lb, has_lowband, lm, gain, fill, pvq_iy, ec, pkt);

    if b0 > 1 {
        celt_interleave_hadamard(x, n_b >> recombine, b0 << recombine, long_blocks, had_tmp);
    }

    n_b = n_b0;
    b_blk = b0;
    for _ in time_divide {
        b_blk >>= 1;
        n_b <<= 1;
        cm |= cm >> (b_blk as! u32);
        celt_haar1(x, n_b, b_blk);
    }

    var rk = recombine;
    while rk > 0 {
        rk -= 1;
        cm = CELT_BIT_DEINTERLEAVE_TABLE[cm & 0xF];
        celt_haar1(x, n0 >> rk, 1 << rk);
    }
    b_blk <<= recombine;

    if has_lowband_out {
        let scale: f32 = if n0 >= 0 && n0 <= 176 { CELT_SQRT_N[n0] } else { n0 * celt_rsqrt_pos_f32(n0) };
        celt_scale_copy_f32(lowband_out, x, n0, scale);
    }
    let one: u32 = 1;
    return cm & ((one << (b_blk as! u32)) - 1);
}

fn celt_quant_band_stereo(
    ctx:                 CeltBandCtx&,
    x:                   f32[:],
    y:                   f32[:],
    n:                   i64,
    b_in:                i32,
    b_blk:               i64,
    lowband:             f32[:],
    has_lowband:         bool,
    lm:                  i32,
    lowband_out:         f32[:],
    has_lowband_out:     bool,
    lowband_scratch:     f32[:],
    has_lowband_scratch: bool,
    fill_in:             u32,
    pvq_iy:              i32[:],
    had_tmp:             f32[:],
    ec:                  OpusRangeDec&,
    pkt:                 const u8[:],
) -> u32 {
    if n == 1 {
        return celt_quant_band_n1(ctx, x, y, true, lowband_out, has_lowband_out, ec, pkt);
    }

    let orig_fill = fill_in;
    var sctx = CeltSplitCtx {};
    let b, fill = celt_compute_theta(ctx, sctx, n, b_in, b_blk, b_blk, lm, true, fill_in, ec, pkt);
    let mid:  f32 = sctx.imid * (1.0 / 32768.0);
    let side: f32 = sctx.iside * (1.0 / 32768.0);
    var cm: u32 = 0;

    if n == 2 {
        guard x.len >= 2 && y.len >= 2 else { return 0; }
        var mbits = b;
        var sbits: i32 = 0;
        if sctx.itheta != 0 && sctx.itheta != 16384 {
            sbits = 1 << CELT_BITRES;
        }
        mbits -= sbits;
        let swap_xy = sctx.itheta > 8192;
        ctx.remaining_bits -= sctx.qalloc + sbits;

        var sign_bit: i32 = 0;
        if sbits != 0 {
            sign_bit = ec.ec_dec_bits(pkt, 1) as! i32;
        }
        let sign: f32 = (1 - 2 * sign_bit);

        if swap_xy {
            cm = celt_quant_band(
                ctx, y, n, mbits, b_blk, lowband, has_lowband, lm,
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, orig_fill, pvq_iy, had_tmp, ec, pkt,
            );
            x[0] = -sign * y[1];
            x[1] = sign * y[0];
        } else {
            cm = celt_quant_band(
                ctx, x, n, mbits, b_blk, lowband, has_lowband, lm,
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, orig_fill, pvq_iy, had_tmp, ec, pkt,
            );
            y[0] = -sign * x[1];
            y[1] = sign * x[0];
        }

        x[0] *= mid;
        x[1] *= mid;
        y[0] *= side;
        y[1] *= side;
        let t0 = x[0];
        x[0] = t0 - y[0];
        y[0] = t0 + y[0];
        let t1 = x[1];
        x[1] = t1 - y[1];
        y[1] = t1 + y[1];
    } else {
        var mbits = max(0, min(b, celt_sudiv(b - sctx.delta, 2)));
        var sbits = b - mbits;
        ctx.remaining_bits -= sctx.qalloc;

        let b_u32 = b_blk as! u32;
        var rebalance = ctx.remaining_bits;
        if mbits >= sbits {
            cm = celt_quant_band(
                ctx, x, n, mbits, b_blk, lowband, has_lowband, lm,
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, fill, pvq_iy, had_tmp, ec, pkt,
            );
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 0 {
                sbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_band(
                ctx, y, n, sbits, b_blk, y, false, lm,
                y, false, side, y, false, fill >> b_u32, pvq_iy, had_tmp, ec, pkt,
            );
        } else {
            cm = celt_quant_band(
                ctx, y, n, sbits, b_blk, y, false, lm,
                y, false, side, y, false, fill >> b_u32, pvq_iy, had_tmp, ec, pkt,
            );
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 16384 {
                mbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_band(
                ctx, x, n, mbits, b_blk, lowband, has_lowband, lm,
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, fill, pvq_iy, had_tmp, ec, pkt,
            );
        }
        celt_stereo_merge(x, y, mid, n);
    }

    if sctx.inv {
        guard n >= 0 && n <= y.len else { return cm; }
        for j in n {
            y[j] = -y[j];
        }
    }
    return cm;
}

// Decodes all PVQ spectral bands across `start..end`, handling mono, dual-stereo, intensity, and folding.
fn celt_quant_all_bands(
    start:          i64,
    end:            i64,
    x_buf:          f32[:],
    y_buf:          f32[:],
    norm_x:         f32[:],
    norm_y:         f32[:],
    scratch:        f32[:],
    pvq_iy:         i32[:],
    had_tmp:        f32[:],
    has_y:          bool,
    collapse_masks: u8[:],
    pulses:         const i32[:],
    short_blocks:   i64,
    spread:         i32,
    dual_stereo:    i32,
    intensity:      i64,
    tf_res:         const i32[:],
    total_bits:     i32,
    balance_in:     i32,
    ec:             OpusRangeDec&,
    pkt:            const u8[:],
    lm:             i32,
    coded_bands:    i64,
    seed_in:        u32,
) -> u32 {
    guard start >= 0 && start <= end && end <= 21 && lm >= 0 && lm <= 3 else {
        return seed_in;
    }
    guard end <= pulses.len && end <= tf_res.len else {
        return seed_in;
    }
    let need_masks = if has_y { end * 2 } else { end };
    guard collapse_masks.len >= need_masks else {
        return seed_in;
    }
    let m_blk:     i64 = 1 << (lm as! u32);
    let b_blk:     i64 = if short_blocks != 0 { m_blk } else { 1 };
    let start_bin: i64 = (CELT_EBANDS_48K[start] as i64) << (lm as! u32);
    let norm_len:  i64 = (CELT_EBANDS_48K[end] as i64) << (lm as! u32);
    let _ = m_blk;
    guard start_bin >= 0 && norm_len <= x_buf.len && norm_len <= norm_x.len else {
        return seed_in;
    }
    if has_y {
        guard norm_len <= y_buf.len && norm_len <= norm_y.len else {
            return seed_in;
        }
    }

    var lowband_offset: i64 = 0;
    var update_lowband = true;
    var balance = balance_in;

    var ctx = CeltBandCtx {
        intensity: intensity,
        spread:    spread,
        seed:      seed_in,
        ..
    };

    for i in start..end {
        var last = 0;
        let tell = ec.ec_tell_frac() as! i32;
        if i != start {
            balance -= tell;
        }
        let remaining_bits = (total_bits - tell) - 1;
        ctx.remaining_bits = remaining_bits;
        var b: i32 = 0;
        if i <= coded_bands - 1 {
            let rem_cb = (coded_bands - i) as! i32;
            let div_c = if rem_cb < 3 { rem_cb } else { 3 };
            let curr_balance = celt_sudiv(balance, div_c);
            let b_raw = pulses[i] + curr_balance;
            b = if b_raw < 0 { 0 } else if b_raw > 16383 { 16383 } else { b_raw };
        }
        if i == end - 1 {
            last = 1;
        }
        let _ = last;

        let e0: i64 = (CELT_EBANDS_48K[i] as i64) << (lm as! u32);
        let e1: i64 = (CELT_EBANDS_48K[i + 1] as i64) << (lm as! u32);
        let n:  i64 = e1 - e0;
        guard e0 >= 0 && e0 <= e1 && e1 <= x_buf.len && e1 <= norm_x.len else {
            break;
        }
        guard n <= norm_x.len && (!has_y || (e1 <= y_buf.len && e1 <= norm_y.len && n <= norm_y.len)) else {
            break;
        }

        if (CELT_EBANDS_48K[i] as i64) - (CELT_EBANDS_48K[i + 1]) != 0 && update_lowband {
            lowband_offset = i;
        }
        let has_lb = lowband_offset != 0 && (i >= 1 || lowband_offset > 0) &&
            ((CELT_EBANDS_48K[i] as i64) >= CELT_EBANDS_48K[lowband_offset]);
        var lb_pos: i64 = 0;
        var effective_lowband = false;
        if lowband_offset != 0 {
            let cand = e0 - n;
            if cand >= start_bin && cand + n <= norm_len && lowband_offset < i {
                lb_pos = cand;
                effective_lowband = true;
            }
        }
        let _ = has_lb;

        // Compute fold fill mask from lower bands' collapse masks (separate per channel for stereo).
        var fill_x: u32 = 0;
        var fill_y: u32 = 0;
        if effective_lowband {
            let lb_end = lb_pos + n;
            for k in start..i {
                let k0: i64 = (CELT_EBANDS_48K[k] as i64) << (lm as! u32);
                let k1: i64 = (CELT_EBANDS_48K[k + 1] as i64) << (lm as! u32);
                if k1 > lb_pos && k0 < lb_end {
                    if has_y {
                        guard k * 2 + 1 < collapse_masks.len else { break; }
                        fill_x |= collapse_masks[k * 2];
                        fill_y |= collapse_masks[k * 2 + 1];
                    } else {
                        guard k < collapse_masks.len else { break; }
                        fill_x |= collapse_masks[k];
                    }
                }
            }
        } else {
            fill_x = 1;
            fill_y = 1;
        }

        ctx.band = i;
        ctx.tf_change = tf_res[i];
        let x_sl = x_buf[e0..e1];
        let lb_x = if effective_lowband { norm_x[lb_pos..lb_pos + n] } else { norm_x[0..n] };
        let out_x = norm_x[e0..e1];
        let need_norm_out = i + 1 < end;
        let has_scratch = n <= 256;

        if has_y {
            guard e0 <= norm_x.len && e0 <= norm_y.len else { break; }
            let y_sl = y_buf[e0..e1];
            let lb_y = if effective_lowband { norm_y[lb_pos..lb_pos + n] } else { norm_y[0..n] };
            let out_y = norm_y[e0..e1];
            if dual_stereo != 0 && i == intensity {
                for j in e0 {
                    norm_x[j] = 0.5 * (norm_x[j] + norm_y[j]);
                }
            }
            if dual_stereo != 0 && i < intensity {
                let b_half = b >> 1;
                let cm0 = celt_quant_band(
                    ctx, x_sl, n, b_half, b_blk, lb_x, effective_lowband, lm,
                    out_x, need_norm_out, 1.0, scratch[..], has_scratch, fill_x, pvq_iy, had_tmp, ec, pkt,
                );
                let cm1 = celt_quant_band(
                    ctx, y_sl, n, b_half, b_blk, lb_y, effective_lowband, lm,
                    out_y, need_norm_out, 1.0, scratch[..], has_scratch, fill_y, pvq_iy, had_tmp, ec, pkt,
                );
                guard i * 2 + 1 < collapse_masks.len else { break; }
                collapse_masks[i * 2] = cm0 as! u8;
                collapse_masks[i * 2 + 1] = cm1 as! u8;
            } else {
                let fill_st = fill_x | (fill_y << (b_blk as! u32));
                let cm = celt_quant_band_stereo(
                    ctx, x_sl, y_sl, n, b, b_blk, lb_x, effective_lowband, lm,
                    out_x, need_norm_out, scratch[..], has_scratch, fill_st, pvq_iy, had_tmp, ec, pkt,
                );
                guard i * 2 + 1 < collapse_masks.len else { break; }
                collapse_masks[i * 2] = cm as! u8;
                collapse_masks[i * 2 + 1] = cm as! u8;
            }
        } else {
            let cm = celt_quant_band(
                ctx, x_sl, n, b, b_blk, lb_x, effective_lowband, lm,
                out_x, need_norm_out, 1.0, scratch[..], has_scratch, fill_x, pvq_iy, had_tmp, ec, pkt,
            );
            guard i < collapse_masks.len else { break; }
            collapse_masks[i] = cm as! u8;
        }

        balance += pulses[i] + tell;
        update_lowband = b > ((n as! i32) << CELT_BITRES);
    }

    return ctx.seed;
}

// RFC 6716 Section 4.3.5 anti-collapse noise injection for short-block energy holes.
fn celt_anti_collapse(
    x_buf:          f32[:],
    collapse_masks: const u8[:],
    lm:             i32,
    c_ch:           i64,
    start:          i64,
    end:            i64,
    log_e:          const f32[:],
    prev1_log_e:    const f32[:],
    prev2_log_e:    const f32[:],
    pulses:         const i32[:],
    seed_in:        u32,
) -> u32 {
    var seed = seed_in;
    let m_blk: i64 = 1 << (lm as! u32);
    for c in c_ch {
        for i in start..end {
            let n0:    i64 = (CELT_EBANDS_48K[i + 1] - CELT_EBANDS_48K[i]);
            let depth: i32 = (1 + pulses[i]) / ((CELT_EBANDS_48K[i + 1] - CELT_EBANDS_48K[i])) >> lm;
            var thresh: f32 = 0.5 * opus_exp2_f32(-0.125 * depth);
            let n_sh:   f32 = n0 << (lm as! u32);
            let sqrt_1: f32 = celt_rsqrt_pos_f32(n_sh);
            var r: f32 = 2.0 * opus_exp2_f32(-((log_e[i + c * CELT_NB_EBANDS] -
                min(prev1_log_e[i + c * CELT_NB_EBANDS], prev2_log_e[i + c * CELT_NB_EBANDS]))));
            if lm == 3 {
                r *= CELT_INV_SQRT2;
            }
            r = min(r, thresh);
            r *= sqrt_1;
            let e0: i64 = (CELT_EBANDS_48K[i] as i64) << (lm as! u32);
            let ch_off = c * CELT_MAX_FRAME_SIZE;
            let mask: u32 = collapse_masks[i * c_ch + c];
            var needs_renorm = false;
            for k in m_blk {
                if ((mask >> (k as! u32)) & 1) == 0 {
                    for j in n0 {
                        seed = celt_lcg_rand(seed);
                        let sgn: f32 = if (seed & 0x8000) != 0 { r } else { -r };
                        x_buf[ch_off + e0 + j * m_blk + k] = sgn;
                    }
                    needs_renorm = true;
                }
            }
            if needs_renorm {
                celt_renormalise_vector(x_buf[ch_off + e0..ch_off + e0 + (n0 << (lm as! u32))], n0 << (lm as! u32), 1.0);
            }
        }
    }
    return seed;
}

// Multiplies unit-norm PVQ bands by `2^(old_band_e[i] + CELT_E_MEANS[i])`.
checkfree fn celt_denormalise_bands(
    x:          const f32[:],
    freq:       f32[:],
    old_band_e: const f32[:],
    start:      i64,
    end:        i64,
    m_blk:      i64,
    n_tot:      i64,
) {
    guard start >= 0 && end >= start && end <= CELT_NB_EBANDS else { return; }
    guard m_blk >= 1 && n_tot >= 0 && n_tot <= x.len && n_tot <= freq.len && old_band_e.len >= CELT_NB_EBANDS else { return; }
    let start_bin_raw = CELT_EBANDS_48K[start] * m_blk;
    let start_bin = if start_bin_raw < n_tot { start_bin_raw } else { n_tot };
    guard start_bin >= 0 && start_bin <= freq.len else { return; }
    for j in start_bin {
        freq[j] = 0.0;
    }
    for i in start..end {
        let e0 = CELT_EBANDS_48K[i] * m_blk;
        let e1_raw = CELT_EBANDS_48K[i + 1] * m_blk;
        let e1 = if e1_raw < n_tot { e1_raw } else { n_tot };
        guard e0 >= 0 && e0 <= e1 && e1 <= x.len && e1 <= freq.len else { continue; }
        let g = opus_exp2_f32(min(32.0, old_band_e[i] + CELT_E_MEANS[i]));
        for j in e0..e1 {
            freq[j] = x[j] * g;
        }
    }
    let end_bin_raw = CELT_EBANDS_48K[end] * m_blk;
    let end_bin = if end_bin_raw < n_tot { end_bin_raw } else { n_tot };
    guard end_bin >= 0 && end_bin <= n_tot else { return; }
    for j in end_bin..n_tot {
        freq[j] = 0.0;
    }
}

// Specialized `checkfree` radix-5 stage (`m == 1`, single-buffer `buf[0..480]` re / `[480..960]` im, zero aliasing).
checkfree fn celt_fft_radix5(buf: f32[:], n: i64) {
    guard n >= 0 && n <= 480 && buf.len >= 960 else { return; }
    let ya_r: f32 = 0.30901699437494745;
    let ya_i: f32 = -0.9510565162951535;
    let yb_r: f32 = -0.8090169943749475;
    let yb_i: f32 = -0.5877852522924731;
    var base: i64 = 0;
    while base >= 0 && base + 5 <= n {
        let bi = 480 + base;
        guard bi >= 480 && bi + 5 <= 960 else { break; }
        let r0 = buf[base];     let m0 = buf[bi];
        let r1 = buf[base + 1]; let m1 = buf[bi + 1];
        let r2 = buf[base + 2]; let m2 = buf[bi + 2];
        let r3 = buf[base + 3]; let m3 = buf[bi + 3];
        let r4 = buf[base + 4]; let m4 = buf[bi + 4];

        let s14r = r1 + r4; let s14i = m1 + m4;
        let d14r = r1 - r4; let d14i = m1 - m4;
        let s23r = r2 + r3; let s23i = m2 + m3;
        let d23r = r2 - r3; let d23i = m2 - m3;

        buf[base] = r0 + s14r + s23r;
        buf[bi] = m0 + s14i + s23i;

        let a1r = r0 + ya_r * s14r + yb_r * s23r;
        let a1i = m0 + ya_r * s14i + yb_r * s23i;
        let b1r = ya_i * d14i + yb_i * d23i;
        let b1i = ya_i * d14r + yb_i * d23r;
        buf[base + 1] = a1r - b1r;
        buf[bi + 1] = a1i + b1i;
        buf[base + 4] = a1r + b1r;
        buf[bi + 4] = a1i - b1i;

        let a2r = r0 + yb_r * s14r + ya_r * s23r;
        let a2i = m0 + yb_r * s14i + ya_r * s23i;
        let b2r = yb_i * d14i - ya_i * d23i;
        let b2i = yb_i * d14r - ya_i * d23r;
        buf[base + 2] = a2r - b2r;
        buf[bi + 2] = a2i + b2i;
        buf[base + 3] = a2r + b2r;
        buf[bi + 3] = a2i - b2i;
        base += 5;
    }
}

// Specialized `checkfree` radix-3 stage (`m == 5`, single-buffer `buf[0..960]`, zero aliasing).
checkfree fn celt_fft_radix3(buf: f32[:], n: i64) {
    guard n >= 0 && n <= 480 && buf.len >= 960 else { return; }
    let c3: f32 = -0.5;
    let s3: f32 = -0.8660254037844386;
    var base: i64 = 0;
    while base >= 0 && base + 15 <= n {
        let b1 = base + 5;
        let b2 = base + 10;
        let b3 = base + 15;
        let bi0 = 480 + base;
        let bi1 = 480 + b1;
        let bi2 = 480 + b2;
        let bi3 = 480 + b3;
        guard base >= 0 && b1 >= base && b2 >= b1 && b3 >= b2 && b3 <= buf.len else { break; }
        guard bi0 >= 480 && bi1 >= bi0 && bi2 >= bi1 && bi3 >= bi2 && bi3 <= buf.len else { break; }
        let re0 = buf[base..b1]; let im0 = buf[bi0..bi1];
        let re1 = buf[b1..b2];   let im1 = buf[bi1..bi2];
        let re2 = buf[b2..b3];   let im2 = buf[bi2..bi3];
        guard re0.len >= 5 && im0.len >= 5 && re1.len >= 5 && im1.len >= 5 && re2.len >= 5 && im2.len >= 5 else { break; }

        // k = 0: twiddles are (1, 0).
        let z0r = re0[0]; let z0i = im0[0];
        let z1r = re1[0]; let z1i = im1[0];
        let z2r = re2[0]; let z2i = im2[0];
        let t0r = z1r + z2r; let t0i = z1i + z2i;
        let d0r = z1r - z2r; let d0i = z1i - z2i;
        re0[0] = z0r + t0r;
        im0[0] = z0i + t0i;
        re1[0] = z0r + c3 * t0r - s3 * d0i;
        im1[0] = z0i + c3 * t0i + s3 * d0r;
        re2[0] = z0r + c3 * t0r + s3 * d0i;
        im2[0] = z0i + c3 * t0i - s3 * d0r;

        for j in 4 {
            let k = j + 1;
            let w1r = CELT_TW_R3_W1R[j]; let w1i = CELT_TW_R3_W1I[j];
            let w2r = CELT_TW_R3_W2R[j]; let w2i = CELT_TW_R3_W2I[j];
            let r0 = re0[k]; let m0 = im0[k];
            let r1 = re1[k] * w1r - im1[k] * w1i;
            let m1 = re1[k] * w1i + im1[k] * w1r;
            let r2 = re2[k] * w2r - im2[k] * w2i;
            let m2 = re2[k] * w2i + im2[k] * w2r;

            let tr = r1 + r2; let ti = m1 + m2;
            let dr = r1 - r2; let di = m1 - m2;

            re0[k] = r0 + tr;
            im0[k] = m0 + ti;
            re1[k] = r0 + c3 * tr - s3 * di;
            im1[k] = m0 + c3 * ti + s3 * dr;
            re2[k] = r0 + c3 * tr + s3 * di;
            im2[k] = m0 + c3 * ti - s3 * dr;
        }
        base += 15;
    }
}

// Specialized `checkfree` radix-2 stage (`step = 480 / (2 * m)`, single-buffer `buf[0..960]`, zero modulo).
checkfree fn celt_fft_radix2(buf: f32[:], n: i64, m: i64, step: i64) {
    let grp = m * 2;
    guard m >= 1 && step >= 1 && grp >= 2 && n >= 0 && n <= 480 && buf.len >= 960 else { return; }
    var base: i64 = 0;
    while base >= 0 && base + grp <= n {
        let b1 = base + m;
        let b2 = base + grp;
        let bi0 = 480 + base;
        let bi1 = 480 + b1;
        guard b1 >= base && b2 >= b1 && b2 <= 480 && bi0 >= 480 && bi1 >= bi0 && bi1 + m <= 960 else { break; }

        // k = 0: twiddle is (1, 0).
        let u0r = buf[base]; let u0i = buf[bi0];
        let v0r = buf[b1];   let v0i = buf[bi1];
        buf[base] = u0r + v0r;
        buf[bi0] = u0i + v0i;
        buf[b1] = u0r - v0r;
        buf[bi1] = u0i - v0i;

        var tw = step;
        for k in 1..m {
            guard tw >= 0 && tw < 480 else { break; }
            let wr = CELT_FFT_TWIDDLES_RE[tw];
            let wi = CELT_FFT_TWIDDLES_IM[tw];
            let p0 = base + k; let q0 = bi0 + k;
            let p1 = b1 + k;   let q1 = bi1 + k;
            let ur = buf[p0]; let ui = buf[q0];
            let vr = buf[p1]; let vi = buf[q1];
            let tr = vr * wr - vi * wi;
            let ti = vr * wi + vi * wr;
            buf[p0] = ur + tr;
            buf[q0] = ui + ti;
            buf[p1] = ur - tr;
            buf[q1] = ui - ti;
            tw += step;
        }
        base += grp;
    }
}

// Specialized `checkfree` radix-4 stage (`step = 480 / (4 * m)`, single-buffer `buf[0..960]`, zero modulo).
checkfree fn celt_fft_radix4(buf: f32[:], n: i64, m: i64, step: i64) {
    let m2 = m * 2;
    let m3 = m * 3;
    let grp = m * 4;
    let step2 = step * 2;
    let step3 = step * 3;
    guard m >= 1 && step >= 1 && grp >= 4 && n >= 0 && n <= 480 && buf.len >= 960 else { return; }
    var base: i64 = 0;
    while base >= 0 && base + grp <= n {
        let b1 = base + m;
        let b2 = base + m2;
        let b3 = base + m3;
        let b4 = base + grp;
        let bi0 = 480 + base;
        let bi1 = 480 + b1;
        let bi2 = 480 + b2;
        let bi3 = 480 + b3;
        let bi4 = 480 + b4;
        guard base >= 0 && b1 >= base && b2 >= b1 && b3 >= b2 && b4 >= b3 && b4 <= buf.len else { break; }
        guard bi0 >= 480 && bi1 >= bi0 && bi2 >= bi1 && bi3 >= bi2 && bi4 >= bi3 && bi4 <= buf.len else { break; }
        let re0 = buf[base..b1]; let im0 = buf[bi0..bi1];
        let re1 = buf[b1..b2];   let im1 = buf[bi1..bi2];
        let re2 = buf[b2..b3];   let im2 = buf[bi2..bi3];
        let re3 = buf[b3..b4];   let im3 = buf[bi3..bi4];
        guard re0.len >= m && im0.len >= m && re1.len >= m && im1.len >= m else { break; }
        guard re2.len >= m && im2.len >= m && re3.len >= m && im3.len >= m else { break; }

        // k = 0: all twiddles are (1, 0).
        let z0r = re0[0]; let z0i = im0[0];
        let z1r = re1[0]; let z1i = im1[0];
        let z2r = re2[0]; let z2i = im2[0];
        let z3r = re3[0]; let z3i = im3[0];

        let p0r = z0r + z2r; let p0i = z0i + z2i;
        let p1r = z0r - z2r; let p1i = z0i - z2i;
        let p2r = z1r + z3r; let p2i = z1i + z3i;
        let p3r = z1r - z3r; let p3i = z1i - z3i;

        re0[0] = p0r + p2r; im0[0] = p0i + p2i;
        re2[0] = p0r - p2r; im2[0] = p0i - p2i;
        re1[0] = p1r + p3i; im1[0] = p1i - p3r;
        re3[0] = p1r - p3i; im3[0] = p1i + p3r;

        var tw1 = step;
        var tw2 = step2;
        var tw3 = step3;
        for k in 1..m {
            guard tw1 >= 0 && tw1 < 480 && tw2 >= 0 && tw2 < 480 && tw3 >= 0 && tw3 < 480 else { break; }
            let w1r = CELT_FFT_TWIDDLES_RE[tw1]; let w1i = CELT_FFT_TWIDDLES_IM[tw1];
            let w2r = CELT_FFT_TWIDDLES_RE[tw2]; let w2i = CELT_FFT_TWIDDLES_IM[tw2];
            let w3r = CELT_FFT_TWIDDLES_RE[tw3]; let w3i = CELT_FFT_TWIDDLES_IM[tw3];

            let r0 = re0[k];
            let m0 = im0[k];
            let r1 = re1[k] * w1r - im1[k] * w1i;
            let m1 = re1[k] * w1i + im1[k] * w1r;
            let r2 = re2[k] * w2r - im2[k] * w2i;
            let m2 = re2[k] * w2i + im2[k] * w2r;
            let r3 = re3[k] * w3r - im3[k] * w3i;
            let m3 = re3[k] * w3i + im3[k] * w3r;

            let s0r = r0 + r2; let s0i = m0 + m2;
            let s1r = r0 - r2; let s1i = m0 - m2;
            let s2r = r1 + r3; let s2i = m1 + m3;
            let s3r = r1 - r3; let s3i = m1 - m3;

            re0[k] = s0r + s2r; im0[k] = s0i + s2i;
            re2[k] = s0r - s2r; im2[k] = s0i - s2i;
            re1[k] = s1r + s3i; im1[k] = s1i - s3r;
            re3[k] = s1r - s3i; im3[k] = s1i + s3r;

            tw1 += step;
            tw2 += step2;
            tw3 += step3;
        }
        base += grp;
    }
}

// Specialized `checkfree` radix-4 stage (`m == 15`, `step == 8`, single-buffer `buf[0..960]`, zero aliasing).
checkfree fn celt_fft_radix4_m15_s8(buf: f32[:], n: i64) {
    guard n >= 0 && n <= 480 && buf.len >= 960 else { return; }
    var base: i64 = 0;
    while base >= 0 && base + 60 <= n {
        let b1 = base + 15;
        let b2 = base + 30;
        let b3 = base + 45;
        let b4 = base + 60;
        let bi0 = 480 + base;
        let bi1 = 480 + b1;
        let bi2 = 480 + b2;
        let bi3 = 480 + b3;
        let bi4 = 480 + b4;
        guard base >= 0 && b1 >= base && b2 >= b1 && b3 >= b2 && b4 >= b3 && b4 <= buf.len else { break; }
        guard bi0 >= 480 && bi1 >= bi0 && bi2 >= bi1 && bi3 >= bi2 && bi4 >= bi3 && bi4 <= buf.len else { break; }
        let re0 = buf[base..b1]; let im0 = buf[bi0..bi1];
        let re1 = buf[b1..b2];   let im1 = buf[bi1..bi2];
        let re2 = buf[b2..b3];   let im2 = buf[bi2..bi3];
        let re3 = buf[b3..b4];   let im3 = buf[bi3..bi4];
        guard re0.len >= 15 && im0.len >= 15 && re1.len >= 15 && im1.len >= 15 else { break; }
        guard re2.len >= 15 && im2.len >= 15 && re3.len >= 15 && im3.len >= 15 else { break; }

        let p0r = re0[0] + re2[0]; let p0i = im0[0] + im2[0];
        let p1r = re0[0] - re2[0]; let p1i = im0[0] - im2[0];
        let p2r = re1[0] + re3[0]; let p2i = im1[0] + im3[0];
        let p3r = re1[0] - re3[0]; let p3i = im1[0] - im3[0];
        re0[0] = p0r + p2r; im0[0] = p0i + p2i;
        re2[0] = p0r - p2r; im2[0] = p0i - p2i;
        re1[0] = p1r + p3i; im1[0] = p1i - p3r;
        re3[0] = p1r - p3i; im3[0] = p1i + p3r;

        // Process `k = 1..12` in exact 4-wide chunks for clean SSE2 vectorization, then `k = 13, 14`.
        for j in 12 {
            let k = j + 1;
            let w1r = CELT_TW_R4_M15_W1R[j]; let w1i = CELT_TW_R4_M15_W1I[j];
            let w2r = CELT_TW_R4_M15_W2R[j]; let w2i = CELT_TW_R4_M15_W2I[j];
            let w3r = CELT_TW_R4_M15_W3R[j]; let w3i = CELT_TW_R4_M15_W3I[j];

            let r0 = re0[k];
            let m0 = im0[k];
            let r1 = re1[k] * w1r - im1[k] * w1i;
            let m1 = re1[k] * w1i + im1[k] * w1r;
            let r2 = re2[k] * w2r - im2[k] * w2i;
            let m2 = re2[k] * w2i + im2[k] * w2r;
            let r3 = re3[k] * w3r - im3[k] * w3i;
            let m3 = re3[k] * w3i + im3[k] * w3r;

            let s0r = r0 + r2; let s0i = m0 + m2;
            let s1r = r0 - r2; let s1i = m0 - m2;
            let s2r = r1 + r3; let s2i = m1 + m3;
            let s3r = r1 - r3; let s3i = m1 - m3;

            re0[k] = s0r + s2r; im0[k] = s0i + s2i;
            re2[k] = s0r - s2r; im2[k] = s0i - s2i;
            re1[k] = s1r + s3i; im1[k] = s1i - s3r;
            re3[k] = s1r - s3i; im3[k] = s1i + s3r;
        }
        for j in 12..14 {
            let k = j + 1;
            let w1r = CELT_TW_R4_M15_W1R[j]; let w1i = CELT_TW_R4_M15_W1I[j];
            let w2r = CELT_TW_R4_M15_W2R[j]; let w2i = CELT_TW_R4_M15_W2I[j];
            let w3r = CELT_TW_R4_M15_W3R[j]; let w3i = CELT_TW_R4_M15_W3I[j];

            let r0 = re0[k];
            let m0 = im0[k];
            let r1 = re1[k] * w1r - im1[k] * w1i;
            let m1 = re1[k] * w1i + im1[k] * w1r;
            let r2 = re2[k] * w2r - im2[k] * w2i;
            let m2 = re2[k] * w2i + im2[k] * w2r;
            let r3 = re3[k] * w3r - im3[k] * w3i;
            let m3 = re3[k] * w3i + im3[k] * w3r;

            let s0r = r0 + r2; let s0i = m0 + m2;
            let s1r = r0 - r2; let s1i = m0 - m2;
            let s2r = r1 + r3; let s2i = m1 + m3;
            let s3r = r1 - r3; let s3i = m1 - m3;

            re0[k] = s0r + s2r; im0[k] = s0i + s2i;
            re2[k] = s0r - s2r; im2[k] = s0i - s2i;
            re1[k] = s1r + s3i; im1[k] = s1i - s3r;
            re3[k] = s1r - s3i; im3[k] = s1i + s3r;
        }
        base += 60;
    }
}

// Specialized `checkfree` radix-2 stage (`m == 60`, `step == 4`, single-buffer `buf[0..960]`, exact 15x4 SSE2 loop).
checkfree fn celt_fft_radix2_m60_s4(buf: f32[:], n: i64) {
    guard n >= 0 && n <= 480 && buf.len >= 960 else { return; }
    var base: i64 = 0;
    while base >= 0 && base + 120 <= n {
        let b1 = base + 60;
        let b2 = base + 120;
        let bi0 = 480 + base;
        let bi1 = 480 + b1;
        let bi2 = 480 + b2;
        guard base >= 0 && b1 >= base && b2 >= b1 && b2 <= buf.len else { break; }
        guard bi0 >= 480 && bi1 >= bi0 && bi2 >= bi1 && bi2 <= buf.len else { break; }
        let re0 = buf[base..b1]; let im0 = buf[bi0..bi1];
        let re1 = buf[b1..b2];   let im1 = buf[bi1..bi2];
        guard re0.len >= 60 && im0.len >= 60 && re1.len >= 60 && im1.len >= 60 else { break; }

        for k in 60 {
            let wr = CELT_TW_R2_M60_RE[k];
            let wi = CELT_TW_R2_M60_IM[k];
            let ur = re0[k]; let ui = im0[k];
            let vr = re1[k]; let vi = im1[k];
            let tr = vr * wr - vi * wi;
            let ti = vr * wi + vi * wr;
            re0[k] = ur + tr;
            im0[k] = ui + ti;
            re1[k] = ur - tr;
            im1[k] = ui - ti;
        }
        base += 120;
    }
}

// Specialized `checkfree` final radix-4 stage for `n == 480` (`m == 120`, `step == 1`, single-buffer SSE2 loop).
checkfree fn celt_fft_radix4_m120_s1(buf: f32[:]) {
    guard buf.len >= 960 else { return; }
    for k in 120 {
        let w1r = CELT_FFT_TWIDDLES_RE[k]; let w1i = CELT_FFT_TWIDDLES_IM[k];
        let w2r = CELT_TW_R4_M120_W2R[k];  let w2i = CELT_TW_R4_M120_W2I[k];
        let w3r = CELT_TW_R4_M120_W3R[k];  let w3i = CELT_TW_R4_M120_W3I[k];

        let b0r = buf[k];       let b0i = buf[480 + k];
        let b1r = buf[120 + k]; let b1i = buf[600 + k];
        let b2r = buf[240 + k]; let b2i = buf[720 + k];
        let b3r = buf[360 + k]; let b3i = buf[840 + k];

        let r1 = b1r * w1r - b1i * w1i; let m1 = b1r * w1i + b1i * w1r;
        let r2 = b2r * w2r - b2i * w2i; let m2 = b2r * w2i + b2i * w2r;
        let r3 = b3r * w3r - b3i * w3i; let m3 = b3r * w3i + b3i * w3r;

        let s0r = b0r + r2; let s0i = b0i + m2;
        let s1r = b0r - r2; let s1i = b0i - m2;
        let s2r = r1 + r3;  let s2i = m1 + m3;
        let s3r = r1 - r3;  let s3i = m1 - m3;

        buf[k] = s0r + s2r;       buf[480 + k] = s0i + s2i;
        buf[240 + k] = s0r - s2r; buf[720 + k] = s0i - s2i;
        buf[120 + k] = s1r + s3i; buf[600 + k] = s1i - s3r;
        buf[360 + k] = s1r - s3i; buf[840 + k] = s1i + s3r;
    }
}

// Forward complex mixed-radix Kiss-FFT for CELT sizes `60, 120, 240, 480`.
fn celt_fft_forward(buf: f32[:], n: i64) {
    celt_fft_radix5(buf, n);
    celt_fft_radix3(buf, n);
    if n == 480 {
        celt_fft_radix4_m15_s8(buf, 480);
        celt_fft_radix2_m60_s4(buf, 480);
        celt_fft_radix4_m120_s1(buf);
    } else if n == 60 {
        celt_fft_radix4_m15_s8(buf, 60);
    } else if n == 120 {
        celt_fft_radix2(buf, n, 15, 16);
        celt_fft_radix4(buf, n, 30, 4);
    } else {
        celt_fft_radix4_m15_s8(buf, 240);
        celt_fft_radix4(buf, n, 60, 2);
    }
}

// RFC 6716 / libopus `clt_mdct_backward` with fused post-rotate + TDAC windowing directly into
// `out[out_off .. out_off + n2 + CELT_OVERLAP]`. Uses caller-supplied single `buf[0..960]` (`[0..480]` re, `[480..960]` im).
checkfree fn celt_mdct_backward(
    in_spec: const f32[:],
    in_off:  i64,
    stride:  i64,
    n2:      i64,
    buf:     f32[:],
    out:     f32[:],
    out_off: i64,
) {
    guard n2 == 120 || n2 == 240 || n2 == 480 || n2 == 960 else { return; }
    guard stride >= 1 && in_off >= 0 && out_off >= 0 else { return; }
    let n4 = n2 >> 1;
    let m2 = n4 >> 1;
    guard m2 >= 30 && m2 <= 240 && n4 >= 60 && n4 <= 480 && n2 >= 120 && n2 <= 960 else { return; }
    guard m2 * 2 == n4 && n4 * 2 == n2 else { return; }
    let w_len = n2 + CELT_OVERLAP;
    guard buf.len >= 960 && out_off + w_len <= out.len else { return; }
    guard in_off + (n2 - 1) * stride < in_spec.len else { return; }

    let tw0 = if n2 == 960 {
        CELT_MDCT_TWIDDLES[0..480]
    } else if n2 == 480 {
        CELT_MDCT_TWIDDLES[960..1200]
    } else if n2 == 240 {
        CELT_MDCT_TWIDDLES[1440..1560]
    } else {
        CELT_MDCT_TWIDDLES[1680..1740]
    };
    let tw1 = if n2 == 960 {
        CELT_MDCT_TWIDDLES[480..960]
    } else if n2 == 480 {
        CELT_MDCT_TWIDDLES[1200..1440]
    } else if n2 == 240 {
        CELT_MDCT_TWIDDLES[1560..1680]
    } else {
        CELT_MDCT_TWIDDLES[1740..1800]
    };
    guard tw0.len >= n4 && tw1.len >= n4 else { return; }

    // Pre-rotate `(X[2j] + i*X[N2-1-2j]) * exp(-i*theta)` gathering via hoisted bitrev table.
    let bitrev = if n4 == 480 {
        CELT_FFT_BITREV480[..]
    } else if n4 == 240 {
        CELT_FFT_BITREV240[..]
    } else if n4 == 120 {
        CELT_FFT_BITREV120[..]
    } else {
        CELT_FFT_BITREV60[..]
    };
    guard bitrev.len >= n4 else { return; }
    if stride == 1 && in_off == 0 {
        guard in_spec.len >= n2 else { return; }
        let s_in = in_spec[0..n2];
        let tw0_br = if n2 == 960 {
            CELT_MDCT_TWIDDLES_BR[0..480]
        } else if n2 == 480 {
            CELT_MDCT_TWIDDLES_BR[960..1200]
        } else if n2 == 240 {
            CELT_MDCT_TWIDDLES_BR[1440..1560]
        } else {
            CELT_MDCT_TWIDDLES_BR[1680..1740]
        };
        let tw1_br = if n2 == 960 {
            CELT_MDCT_TWIDDLES_BR[480..960]
        } else if n2 == 480 {
            CELT_MDCT_TWIDDLES_BR[1200..1440]
        } else if n2 == 240 {
            CELT_MDCT_TWIDDLES_BR[1560..1680]
        } else {
            CELT_MDCT_TWIDDLES_BR[1740..1800]
        };
        guard s_in.len >= n2 && tw0_br.len >= n4 && tw1_br.len >= n4 else { return; }
        for i in n4 {
            let j: i64 = bitrev[i];
            let j2 = j * 2;
            let ji = n2 - 1 - j2;
            guard j2 >= 0 && j2 < n2 && ji >= 0 && ji < n2 else { return; }
            buf[i] = s_in[j2];
            buf[480 + i] = s_in[ji];
        }
        for i in n4 {
            let xr = buf[i];
            let xi = buf[480 + i];
            let t0 = tw0_br[i];
            let t1 = tw1_br[i];
            buf[i] = xr * t0 - xi * t1;
            buf[480 + i] = xr * t1 + xi * t0;
        }
    } else {
        for i in n4 {
            let j: i64 = bitrev[i];
            guard j >= 0 && j < n4 else { return; }
            let i_re = in_off + (2 * j) * stride;
            let i_im = in_off + (n2 - 1 - 2 * j) * stride;
            guard i_re >= 0 && i_re < in_spec.len && i_im >= 0 && i_im < in_spec.len else { return; }
            let xr = in_spec[i_re];
            let xi = in_spec[i_im];
            let t0 = tw0[j];
            let t1 = tw1[j];
            buf[i] = xr * t0 - xi * t1;
            buf[480 + i] = xr * t1 + xi * t0;
        }
    }

    celt_fft_forward(buf, n4);

    // Decoupled unit-stride post-rotate (`for r in n4` -> SSE2) followed by TDAC windowing into `dst_w[0..w_len]`.
    for r in n4 {
        let t0 = tw0[r];
        let t1 = tw1[r];
        let rr = buf[r];
        let ii = buf[480 + r];
        buf[r] = rr * t0 - ii * t1;
        buf[480 + r] = rr * t1 + ii * t0;
    }

    let out_end = out_off + w_len;
    guard out_off <= out_end && out_end <= out.len else { return; }
    let dst_w = out[out_off..out_end];
    guard dst_w.len >= w_len else { return; }

    // Paired Half 1a + 2b (`r in 0..30`): write adjacent TDAC window pairs to eliminate stride-2 RFO passes.
    for r in 30 {
        let rb = n4 - 1 - r;
        guard r < n4 && rb >= 0 && rb < n4 else { return; }
        let cr_a = buf[r];
        let ci_a = buf[480 + r];
        let cr_b = buf[rb];
        let ci_b = buf[480 + rb];
        let r2 = r * 2;
        let k0p = 58 - r2;
        let k1 = 60 + r2;
        let k2p = n2 + k0p;
        let k3 = n2 + k1;
        guard k0p >= 0 && k0p + 1 < CELT_OVERLAP && k1 >= 0 && k1 + 1 < CELT_OVERLAP else { return; }
        guard k2p >= 0 && k2p + 1 < w_len && k3 >= 0 && k3 + 1 < w_len else { return; }
        let w0p = CELT_WINDOW120[k0p];
        let w0 = CELT_WINDOW120[k0p + 1];
        let w1 = CELT_WINDOW120[k1];
        let w1p = CELT_WINDOW120[k1 + 1];
        dst_w[k0p] = cr_b * w0p;
        dst_w[k0p + 1] = -ci_a * w0;
        dst_w[k1] = ci_a * w1;
        dst_w[k1 + 1] = -cr_b * w1p;
        dst_w[k2p] = ci_b * w1p;
        dst_w[k2p + 1] = -cr_a * w1;
        dst_w[k3] = -cr_a * w0;
        dst_w[k3 + 1] = ci_b * w0p;
    }
    // Paired Half 1b + 2a (`r in 30..m2`): contiguous 2-float ascending and descending interior writes.
    for r in 30..m2 {
        let rb = n4 - 1 - r;
        guard r < n4 && rb >= 0 && rb < n4 else { return; }
        let cr_a = buf[r];
        let ci_a = buf[480 + r];
        let cr_b = buf[rb];
        let ci_b = buf[480 + rb];
        let r2 = r * 2;
        let k1 = 60 + r2;
        let k1p = k1 + 1;
        let k2p = n2 + 58 - r2;
        let k2 = k2p + 1;
        guard k1 >= 0 && k1 < w_len && k1p >= 0 && k1p < w_len && k2p >= 0 && k2p < w_len && k2 >= 0 && k2 < w_len else { return; }
        dst_w[k1] = ci_a;
        dst_w[k1p] = -cr_b;
        dst_w[k2p] = ci_b;
        dst_w[k2] = -cr_a;
    }
}

// RFC 6716 Section 4.3.6 IIR comb postfilter operating in-place on `buf[x_off .. x_off + n]`
// (with `buf[0 .. x_off]` holding the previous postfiltered history).
checkfree fn celt_comb_filter_inplace(
    buf:     f32[:],
    x_off:   i64,
    t0:      i32,
    t1:      i32,
    n:       i64,
    g0:      f32,
    g1:      f32,
    tapset0: i32,
    tapset1: i32,
) {
    if g0 == 0.0 && g1 == 0.0 {
        return;
    }
    guard n >= 0 && x_off >= 0 && x_off + n <= buf.len else { return; }
    guard tapset0 >= 0 && tapset0 <= 2 && tapset1 >= 0 && tapset1 <= 2 else { return; }
    let p0: i64 = if t0 < CELT_COMBFILTER_MINPER {
        CELT_COMBFILTER_MINPER
    } else if t0 > CELT_COMBFILTER_MAXPER {
        CELT_COMBFILTER_MAXPER
    } else {
        t0
    };
    let p1: i64 = if t1 < CELT_COMBFILTER_MINPER {
        CELT_COMBFILTER_MINPER
    } else if t1 > CELT_COMBFILTER_MAXPER {
        CELT_COMBFILTER_MAXPER
    } else {
        t1
    };

    let g10 = g1 * CELT_POSTFILTER_TAPS[tapset1 * 3];
    let g11 = g1 * CELT_POSTFILTER_TAPS[tapset1 * 3 + 1];
    let g12 = g1 * CELT_POSTFILTER_TAPS[tapset1 * 3 + 2];

    let dst_end = x_off + n;
    let s1 = x_off - p1 - 2;
    let e1 = s1 + n + 4;
    guard s1 >= 0 && s1 <= e1 && e1 <= buf.len else { return; }
    guard x_off <= dst_end && dst_end <= buf.len else { return; }

    // Process in chunks <= `p1 - 2` (>= 13) so read and write slices are provably disjoint for SSE2.
    if p0 == p1 && g0 == g1 && tapset0 == tapset1 {
        let chunk_max = p1 - 2;
        guard chunk_max >= 13 else { return; }
        var pos: i64 = 0;
        while pos < n {
            let rem = n - pos;
            let step = if rem < chunk_max { rem } else { chunk_max };
            let c_s = s1 + pos;
            let c_e = c_s + step + 4;
            let d_s = x_off + pos;
            let d_e = d_s + step;
            guard step >= 1 && c_s >= 0 && c_s <= c_e && c_e <= buf.len && d_s >= 0 && d_s <= d_e && d_e <= buf.len else { return; }
            let cb = buf[c_s..c_e];
            let cd = buf[d_s..d_e];
            let st1 = step + 1;
            let st2 = step + 2;
            let st3 = step + 3;
            let st4 = step + 4;
            guard cb.len >= st4 && cd.len >= step else { return; }
            guard 1 <= st1 && st1 <= cb.len && 2 <= st2 && st2 <= cb.len && 3 <= st3 && st3 <= cb.len && 4 <= st4 && step <= cb.len else {
                return;
            }
            let cb0 = cb[0..step];
            let cb1 = cb[1..st1];
            let cb2 = cb[2..st2];
            let cb3 = cb[3..st3];
            let cb4 = cb[4..st4];
            guard cb0.len >= step && cb1.len >= step && cb2.len >= step && cb3.len >= step && cb4.len >= step else {
                return;
            }
            for i in step {
                cd[i] = cd[i] + g10 * cb2[i] + g11 * (cb3[i] + cb1[i]) + g12 * (cb4[i] + cb0[i]);
            }
            pos += step;
        }
        return;
    }

    let g00 = g0 * CELT_POSTFILTER_TAPS[tapset0 * 3];
    let g01 = g0 * CELT_POSTFILTER_TAPS[tapset0 * 3 + 1];
    let g02 = g0 * CELT_POSTFILTER_TAPS[tapset0 * 3 + 2];

    let ov = if n < CELT_OVERLAP { n } else { CELT_OVERLAP };
    let s0 = x_off - p0 - 2;
    let e0 = s0 + ov + 4;
    guard ov >= 0 && ov <= CELT_OVERLAP && ov <= n && s0 >= 0 && s0 <= e0 && e0 <= buf.len else { return; }
    let min_p = if p0 < p1 { p0 } else { p1 };
    let ov_chunk_max = min_p - 2;
    guard ov_chunk_max >= 13 else { return; }
    var pos: i64 = 0;
    while pos < ov {
        let rem = ov - pos;
        let step = if rem < ov_chunk_max { rem } else { ov_chunk_max };
        let c0_s = s0 + pos;
        let c0_e = c0_s + step + 4;
        let c1_s = s1 + pos;
        let c1_e = c1_s + step + 4;
        let d_s = x_off + pos;
        let d_e = d_s + step;
        let w_e = pos + step;
        guard step >= 1 && c0_s >= 0 && c0_s <= c0_e && c0_e <= buf.len && c1_s >= 0 && c1_s <= c1_e && c1_e <= buf.len && d_s >= 0 && d_s <= d_e && d_e <= buf.len else {
            return;
        }
        guard pos >= 0 && pos <= w_e && w_e <= 120 else { return; }
        let b0 = buf[c0_s..c0_e];
        let b1 = buf[c1_s..c1_e];
        let cd = buf[d_s..d_e];
        let win = CELT_WINDOW120[pos..w_e];
        let st1 = step + 1;
        let st2 = step + 2;
        let st3 = step + 3;
        let st4 = step + 4;
        guard b0.len >= st4 && b1.len >= st4 && cd.len >= step && win.len >= step else { return; }
        guard 1 <= st1 && st1 <= b0.len && 2 <= st2 && st2 <= b0.len && 3 <= st3 && st3 <= b0.len && 4 <= st4 && step <= b0.len else {
            return;
        }
        guard 1 <= st1 && st1 <= b1.len && 2 <= st2 && st2 <= b1.len && 3 <= st3 && st3 <= b1.len && 4 <= st4 && step <= b1.len else {
            return;
        }
        let b0_0 = b0[0..step];
        let b0_1 = b0[1..st1];
        let b0_2 = b0[2..st2];
        let b0_3 = b0[3..st3];
        let b0_4 = b0[4..st4];
        let b1_0 = b1[0..step];
        let b1_1 = b1[1..st1];
        let b1_2 = b1[2..st2];
        let b1_3 = b1[3..st3];
        let b1_4 = b1[4..st4];
        guard b0_0.len >= step && b0_1.len >= step && b0_2.len >= step && b0_3.len >= step && b0_4.len >= step else { return; }
        guard b1_0.len >= step && b1_1.len >= step && b1_2.len >= step && b1_3.len >= step && b1_4.len >= step else { return; }
        for i in step {
            let w = win[i];
            let f = w * w;
            let v0 = g00 * b0_2[i] + g01 * (b0_3[i] + b0_1[i]) + g02 * (b0_4[i] + b0_0[i]);
            let v1 = g10 * b1_2[i] + g11 * (b1_3[i] + b1_1[i]) + g12 * (b1_4[i] + b1_0[i]);
            cd[i] = cd[i] + (1.0 - f) * v0 + f * v1;
        }
        pos += step;
    }

    let chunk_max = p1 - 2;
    guard chunk_max >= 13 else { return; }
    while pos < n {
        let rem = n - pos;
        let step = if rem < chunk_max { rem } else { chunk_max };
        let c_s = s1 + pos;
        let c_e = c_s + step + 4;
        let d_s = x_off + pos;
        let d_e = d_s + step;
        guard step >= 1 && c_s >= 0 && c_s <= c_e && c_e <= buf.len && d_s >= 0 && d_s <= d_e && d_e <= buf.len else { return; }
        let cb = buf[c_s..c_e];
        let cd = buf[d_s..d_e];
        let st1 = step + 1;
        let st2 = step + 2;
        let st3 = step + 3;
        let st4 = step + 4;
        guard cb.len >= st4 && cd.len >= step else { return; }
        guard 1 <= st1 && st1 <= cb.len && 2 <= st2 && st2 <= cb.len && 3 <= st3 && st3 <= cb.len && 4 <= st4 && step <= cb.len else {
            return;
        }
        let cb0 = cb[0..step];
        let cb1 = cb[1..st1];
        let cb2 = cb[2..st2];
        let cb3 = cb[3..st3];
        let cb4 = cb[4..st4];
        guard cb0.len >= step && cb1.len >= step && cb2.len >= step && cb3.len >= step && cb4.len >= step else {
            return;
        }
        for i in step {
            cd[i] = cd[i] + g10 * cb2[i] + g11 * (cb3[i] + cb1[i]) + g12 * (cb4[i] + cb0[i]);
        }
        pos += step;
    }
}

// Checkfree per-channel comb filter + de-emphasis + interleave + history shift.
// Expects the current `frame_size` samples already written into `pf_buf[1024..1024 + frame_size]`.
checkfree fn celt_postfilter_deemph_out(
    pf_buf:     f32[:],
    pf_active:  bool,
    old_period: i32,
    new_period: i32,
    old_gain:   f32,
    new_gain:   f32,
    old_tapset: i32,
    new_tapset: i32,
    frame_size: i64,
    deemph_mem: f32&,
    out_pcm:    f32[:],
    channels:   i64,
    coded_ch:   i64,
    c:          i64,
    out_stride: i64 = 0,
    slot0:      i64 = 0,
    slot1:      i64 = 1,
) {
    guard frame_size >= 120 && frame_size <= CELT_MAX_FRAME_SIZE else { return; }
    guard pf_buf.len >= CELT_PF_STRIDE else { return; }
    let pf_end = CELT_POSTFILTER_HIST + frame_size;
    guard pf_end <= pf_buf.len else { return; }
    let cur = pf_buf[CELT_POSTFILTER_HIST..pf_end];
    guard cur.len >= frame_size else { return; }
    if pf_active {
        celt_comb_filter_inplace(
            pf_buf, CELT_POSTFILTER_HIST,
            old_period, old_period, CELT_OVERLAP,
            old_gain, old_gain,
            old_tapset, old_tapset,
        );
        if frame_size > CELT_OVERLAP {
            celt_comb_filter_inplace(
                pf_buf, CELT_POSTFILTER_HIST + CELT_OVERLAP,
                old_period, new_period, frame_size - CELT_OVERLAP,
                old_gain, new_gain,
                old_tapset, new_tapset,
            );
        }
    }

    var mem = deemph_mem;
    let n4 = frame_size >> 2;
    let n4_end = n4 << 2;
    guard n4_end >= 0 && n4_end <= frame_size else { return; }
    if out_stride > 0 {
        guard out_pcm.len >= frame_size * out_stride && slot0 >= 0 && slot0 < out_stride else { return; }
        if channels == 2 && coded_ch == 1 {
            guard slot1 >= 0 && slot1 < out_stride else { return; }
            let o_step = out_stride * 4;
            for g in n4 {
                let base = g * 4;
                let be = base + 4;
                let ob = base * out_stride;
                let oe = ob + o_step;
                guard base >= 0 && base <= be && be <= frame_size && ob >= 0 && ob <= oe && oe <= out_pcm.len else { break; }
                let x0 = cur[base];
                let x1 = cur[base + 1];
                let x2 = cur[base + 2];
                let x3 = cur[base + 3];
                let p01 = x1 + CELT_PREEMPH_COEF * x0;
                let p23 = x3 + CELT_PREEMPH_COEF * x2;
                let s2 = (x2 + CELT_PREEMPH_COEF * x1) + CELT_DEEMPH_A2 * x0;
                let s3 = p23 + CELT_DEEMPH_A2 * p01;
                let y0 = x0 + CELT_PREEMPH_COEF * mem;
                let y1 = p01 + CELT_DEEMPH_A2 * mem;
                let y2 = s2 + CELT_DEEMPH_A3 * mem;
                let y3 = s3 + CELT_DEEMPH_A4 * mem;
                mem = y3;
                let out4 = out_pcm[ob..oe];
                let os0 = slot0;
                let os1 = slot1;
                let os2 = out_stride + slot0;
                let os3 = out_stride + slot1;
                let os4 = out_stride * 2 + slot0;
                let os5 = out_stride * 2 + slot1;
                let os6 = out_stride * 3 + slot0;
                let os7 = out_stride * 3 + slot1;
                guard os0 >= 0 && os1 >= 0 && os6 >= 0 && os7 >= 0 && os6 < out4.len && os7 < out4.len else { break; }
                guard os2 >= 0 && os3 >= 0 && os4 >= 0 && os5 >= 0 && os2 < out4.len && os3 < out4.len && os4 < out4.len && os5 < out4.len else {
                    break;
                }
                let q0 = y0 * CELT_INV_SIG_SCALE;
                let q1 = y1 * CELT_INV_SIG_SCALE;
                let q2 = y2 * CELT_INV_SIG_SCALE;
                let q3 = y3 * CELT_INV_SIG_SCALE;
                out4[os0] = q0;
                out4[os1] = q0;
                out4[os2] = q1;
                out4[os3] = q1;
                out4[os4] = q2;
                out4[os5] = q2;
                out4[os6] = q3;
                out4[os7] = q3;
            }
            for i in n4_end..frame_size {
                let v = cur[i] + CELT_PREEMPH_COEF * mem;
                mem = v;
                let s = v * CELT_INV_SIG_SCALE;
                let b = i * out_stride;
                let d0 = b + slot0;
                let d1 = b + slot1;
                guard d0 >= 0 && d0 < out_pcm.len && d1 >= 0 && d1 < out_pcm.len else { break; }
                out_pcm[d0] = s;
                out_pcm[d1] = s;
            }
        } else if out_stride == 6 {
            for g in n4 {
                let base = g * 4;
                let be = base + 4;
                let ob = base * 6;
                let oe = ob + 24;
                guard base >= 0 && base <= be && be <= frame_size && ob >= 0 && ob <= oe && oe <= out_pcm.len else { break; }
                let x0 = cur[base];
                let x1 = cur[base + 1];
                let x2 = cur[base + 2];
                let x3 = cur[base + 3];
                let p01 = x1 + CELT_PREEMPH_COEF * x0;
                let p23 = x3 + CELT_PREEMPH_COEF * x2;
                let s2 = (x2 + CELT_PREEMPH_COEF * x1) + CELT_DEEMPH_A2 * x0;
                let s3 = p23 + CELT_DEEMPH_A2 * p01;
                let y0 = x0 + CELT_PREEMPH_COEF * mem;
                let y1 = p01 + CELT_DEEMPH_A2 * mem;
                let y2 = s2 + CELT_DEEMPH_A3 * mem;
                let y3 = s3 + CELT_DEEMPH_A4 * mem;
                mem = y3;
                let out4 = out_pcm[ob..oe];
                guard out4.len >= 24 && slot0 >= 0 && slot0 <= 5 else { break; }
                out4[slot0] = y0 * CELT_INV_SIG_SCALE;
                out4[6 + slot0] = y1 * CELT_INV_SIG_SCALE;
                out4[12 + slot0] = y2 * CELT_INV_SIG_SCALE;
                out4[18 + slot0] = y3 * CELT_INV_SIG_SCALE;
            }
            for i in n4_end..frame_size {
                let v = cur[i] + CELT_PREEMPH_COEF * mem;
                mem = v;
                let d = i * 6 + slot0;
                guard d >= 0 && d < out_pcm.len else { break; }
                out_pcm[d] = v * CELT_INV_SIG_SCALE;
            }
        } else {
            let o_step = out_stride * 4;
            for g in n4 {
                let base = g * 4;
                let be = base + 4;
                let ob = base * out_stride;
                let oe = ob + o_step;
                guard base >= 0 && base <= be && be <= frame_size && ob >= 0 && ob <= oe && oe <= out_pcm.len else { break; }
                let c4 = cur[base..be];
                guard c4.len >= 4 else { break; }
                let x0 = c4[0];
                let x1 = c4[1];
                let x2 = c4[2];
                let x3 = c4[3];
                let p01 = x1 + CELT_PREEMPH_COEF * x0;
                let p23 = x3 + CELT_PREEMPH_COEF * x2;
                let s2 = (x2 + CELT_PREEMPH_COEF * x1) + CELT_DEEMPH_A2 * x0;
                let s3 = p23 + CELT_DEEMPH_A2 * p01;
                let y0 = x0 + CELT_PREEMPH_COEF * mem;
                let y1 = p01 + CELT_DEEMPH_A2 * mem;
                let y2 = s2 + CELT_DEEMPH_A3 * mem;
                let y3 = s3 + CELT_DEEMPH_A4 * mem;
                mem = y3;
                let out4 = out_pcm[ob..oe];
                let d0 = slot0;
                let d1 = out_stride + slot0;
                let d2 = out_stride * 2 + slot0;
                let d3 = out_stride * 3 + slot0;
                guard d0 >= 0 && d1 >= 0 && d2 >= 0 && d3 >= 0 && d0 < out4.len && d1 < out4.len && d2 < out4.len && d3 < out4.len else {
                    break;
                }
                out4[d0] = y0 * CELT_INV_SIG_SCALE;
                out4[d1] = y1 * CELT_INV_SIG_SCALE;
                out4[d2] = y2 * CELT_INV_SIG_SCALE;
                out4[d3] = y3 * CELT_INV_SIG_SCALE;
            }
            for i in n4_end..frame_size {
                let v = cur[i] + CELT_PREEMPH_COEF * mem;
                mem = v;
                let d = i * out_stride + slot0;
                guard d >= 0 && d < out_pcm.len else { break; }
                out_pcm[d] = v * CELT_INV_SIG_SCALE;
            }
        }
    } else if channels == 1 {
        guard out_pcm.len >= frame_size else { return; }
        for g in n4 {
            let base = g * 4;
            let be = base + 4;
            guard base >= 0 && be <= frame_size else { break; }
            let x0 = cur[base];
            let x1 = cur[base + 1];
            let x2 = cur[base + 2];
            let x3 = cur[base + 3];
            let p01 = x1 + CELT_PREEMPH_COEF * x0;
            let p23 = x3 + CELT_PREEMPH_COEF * x2;
            let s2 = (x2 + CELT_PREEMPH_COEF * x1) + CELT_DEEMPH_A2 * x0;
            let s3 = p23 + CELT_DEEMPH_A2 * p01;
            let y0 = x0 + CELT_PREEMPH_COEF * mem;
            let y1 = p01 + CELT_DEEMPH_A2 * mem;
            let y2 = s2 + CELT_DEEMPH_A3 * mem;
            let y3 = s3 + CELT_DEEMPH_A4 * mem;
            mem = y3;
            out_pcm[base] = y0 * CELT_INV_SIG_SCALE;
            out_pcm[base + 1] = y1 * CELT_INV_SIG_SCALE;
            out_pcm[base + 2] = y2 * CELT_INV_SIG_SCALE;
            out_pcm[base + 3] = y3 * CELT_INV_SIG_SCALE;
        }
        for i in n4_end..frame_size {
            let v = cur[i] + CELT_PREEMPH_COEF * mem;
            mem = v;
            out_pcm[i] = v * CELT_INV_SIG_SCALE;
        }
    } else if coded_ch == 1 {
        guard out_pcm.len >= frame_size * 2 else { return; }
        for g in n4 {
            let base = g * 4;
            let be = base + 4;
            let ob = base * 2;
            guard base >= 0 && be <= frame_size && ob >= 0 && ob + 8 <= out_pcm.len else { break; }
            let x0 = cur[base];
            let x1 = cur[base + 1];
            let x2 = cur[base + 2];
            let x3 = cur[base + 3];
            let p01 = x1 + CELT_PREEMPH_COEF * x0;
            let p23 = x3 + CELT_PREEMPH_COEF * x2;
            let s2 = (x2 + CELT_PREEMPH_COEF * x1) + CELT_DEEMPH_A2 * x0;
            let s3 = p23 + CELT_DEEMPH_A2 * p01;
            let y0 = x0 + CELT_PREEMPH_COEF * mem;
            let y1 = p01 + CELT_DEEMPH_A2 * mem;
            let y2 = s2 + CELT_DEEMPH_A3 * mem;
            let y3 = s3 + CELT_DEEMPH_A4 * mem;
            mem = y3;
            let q0 = y0 * CELT_INV_SIG_SCALE;
            let q1 = y1 * CELT_INV_SIG_SCALE;
            let q2 = y2 * CELT_INV_SIG_SCALE;
            let q3 = y3 * CELT_INV_SIG_SCALE;
            out_pcm[ob] = q0;
            out_pcm[ob + 1] = q0;
            out_pcm[ob + 2] = q1;
            out_pcm[ob + 3] = q1;
            out_pcm[ob + 4] = q2;
            out_pcm[ob + 5] = q2;
            out_pcm[ob + 6] = q3;
            out_pcm[ob + 7] = q3;
        }
        for i in n4_end..frame_size {
            let v = cur[i] + CELT_PREEMPH_COEF * mem;
            mem = v;
            let s = v * CELT_INV_SIG_SCALE;
            out_pcm[i * 2] = s;
            out_pcm[i * 2 + 1] = s;
        }
    } else {
        guard out_pcm.len >= frame_size * 2 else { return; }
        let ch_off: i64 = if c == 0 { 0 } else { 1 };
        for g in n4 {
            let base = g * 4;
            let be = base + 4;
            let ob = base * 2 + ch_off;
            guard base >= 0 && be <= frame_size && ob >= 0 && ob + 6 < out_pcm.len else { break; }
            let x0 = cur[base];
            let x1 = cur[base + 1];
            let x2 = cur[base + 2];
            let x3 = cur[base + 3];
            let p01 = x1 + CELT_PREEMPH_COEF * x0;
            let p23 = x3 + CELT_PREEMPH_COEF * x2;
            let s2 = (x2 + CELT_PREEMPH_COEF * x1) + CELT_DEEMPH_A2 * x0;
            let s3 = p23 + CELT_DEEMPH_A2 * p01;
            let y0 = x0 + CELT_PREEMPH_COEF * mem;
            let y1 = p01 + CELT_DEEMPH_A2 * mem;
            let y2 = s2 + CELT_DEEMPH_A3 * mem;
            let y3 = s3 + CELT_DEEMPH_A4 * mem;
            mem = y3;
            out_pcm[ob] = y0 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 2] = y1 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 4] = y2 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 6] = y3 * CELT_INV_SIG_SCALE;
        }
        for i in n4_end..frame_size {
            let v = cur[i] + CELT_PREEMPH_COEF * mem;
            mem = v;
            out_pcm[i * 2 + ch_off] = v * CELT_INV_SIG_SCALE;
        }
    }
    deemph_mem = mem;

    // Shift postfiltered history in-place (`frame_size <= 1024`, left-to-right is overlap-safe).
    let sh_end = frame_size + CELT_POSTFILTER_HIST;
    guard sh_end <= pf_buf.len else { return; }
    let src_h = pf_buf[frame_size..sh_end];
    guard src_h.len >= CELT_POSTFILTER_HIST else { return; }
    for i in CELT_POSTFILTER_HIST {
        pf_buf[i] = src_h[i];
    }
}

// Checkfree stereo-interleaved de-emphasis + output write + dual history shift.
// Runs both channels' 1-pole IIR chains in parallel inside one sequential `out_pcm` pass.
checkfree fn celt_deemph_stereo_out(
    pf_buf0:    f32[:],
    pf_buf1:    f32[:],
    frame_size: i64,
    deemph0:    f32&,
    deemph1:    f32&,
    out_pcm:    f32[:],
    out_stride: i64 = 0,
    slot0:      i64 = 0,
    slot1:      i64 = 1,
) {
    guard frame_size >= 120 && frame_size <= CELT_MAX_FRAME_SIZE else { return; }
    guard pf_buf0.len >= CELT_PF_STRIDE && pf_buf1.len >= CELT_PF_STRIDE else { return; }
    let pf_end = CELT_POSTFILTER_HIST + frame_size;
    guard pf_end <= pf_buf0.len && pf_end <= pf_buf1.len else { return; }
    let cur0 = pf_buf0[CELT_POSTFILTER_HIST..pf_end];
    let cur1 = pf_buf1[CELT_POSTFILTER_HIST..pf_end];
    guard cur0.len >= frame_size && cur1.len >= frame_size else { return; }

    var m0 = deemph0;
    var m1 = deemph1;
    let n4 = frame_size >> 2;
    let n4_end = n4 << 2;
    guard n4_end >= 0 && n4_end <= frame_size else { return; }
    if out_stride > 0 {
        guard slot0 >= 0 && slot0 < out_stride && slot1 >= 0 && slot1 < out_stride && out_pcm.len >= frame_size * out_stride else {
            return;
        }
        if out_stride == 6 {
            for g in n4 {
                let base = g * 4;
                let be = base + 4;
                let ob = base * 6;
                let oe = ob + 24;
                guard base >= 0 && base <= be && be <= frame_size && ob >= 0 && ob <= oe && oe <= out_pcm.len else { break; }
                let x0_0 = cur0[base];
                let x0_1 = cur0[base + 1];
                let x0_2 = cur0[base + 2];
                let x0_3 = cur0[base + 3];
                let x1_0 = cur1[base];
                let x1_1 = cur1[base + 1];
                let x1_2 = cur1[base + 2];
                let x1_3 = cur1[base + 3];

                let p01_0 = x0_1 + CELT_PREEMPH_COEF * x0_0;
                let p23_0 = x0_3 + CELT_PREEMPH_COEF * x0_2;
                let s2_0 = (x0_2 + CELT_PREEMPH_COEF * x0_1) + CELT_DEEMPH_A2 * x0_0;
                let s3_0 = p23_0 + CELT_DEEMPH_A2 * p01_0;
                let y0_0 = x0_0 + CELT_PREEMPH_COEF * m0;
                let y1_0 = p01_0 + CELT_DEEMPH_A2 * m0;
                let y2_0 = s2_0 + CELT_DEEMPH_A3 * m0;
                let y3_0 = s3_0 + CELT_DEEMPH_A4 * m0;
                m0 = y3_0;

                let p01_1 = x1_1 + CELT_PREEMPH_COEF * x1_0;
                let p23_1 = x1_3 + CELT_PREEMPH_COEF * x1_2;
                let s2_1 = (x1_2 + CELT_PREEMPH_COEF * x1_1) + CELT_DEEMPH_A2 * x1_0;
                let s3_1 = p23_1 + CELT_DEEMPH_A2 * p01_1;
                let y0_1 = x1_0 + CELT_PREEMPH_COEF * m1;
                let y1_1 = p01_1 + CELT_DEEMPH_A2 * m1;
                let y2_1 = s2_1 + CELT_DEEMPH_A3 * m1;
                let y3_1 = s3_1 + CELT_DEEMPH_A4 * m1;
                m1 = y3_1;

                let out4 = out_pcm[ob..oe];
                guard out4.len >= 24 && slot0 <= 5 && slot1 <= 5 else { break; }
                out4[slot0] = y0_0 * CELT_INV_SIG_SCALE;
                out4[slot1] = y0_1 * CELT_INV_SIG_SCALE;
                out4[6 + slot0] = y1_0 * CELT_INV_SIG_SCALE;
                out4[6 + slot1] = y1_1 * CELT_INV_SIG_SCALE;
                out4[12 + slot0] = y2_0 * CELT_INV_SIG_SCALE;
                out4[12 + slot1] = y2_1 * CELT_INV_SIG_SCALE;
                out4[18 + slot0] = y3_0 * CELT_INV_SIG_SCALE;
                out4[18 + slot1] = y3_1 * CELT_INV_SIG_SCALE;
            }
            for i in n4_end..frame_size {
                let v0 = cur0[i] + CELT_PREEMPH_COEF * m0;
                let v1 = cur1[i] + CELT_PREEMPH_COEF * m1;
                m0 = v0;
                m1 = v1;
                let b = i * 6;
                let d0 = b + slot0;
                let d1 = b + slot1;
                guard d0 >= 0 && d0 < out_pcm.len && d1 >= 0 && d1 < out_pcm.len else { break; }
                out_pcm[d0] = v0 * CELT_INV_SIG_SCALE;
                out_pcm[d1] = v1 * CELT_INV_SIG_SCALE;
            }
        } else {
            let o_step = out_stride * 4;
            for g in n4 {
                let base = g * 4;
                let be = base + 4;
                let ob = base * out_stride;
                let oe = ob + o_step;
                guard base >= 0 && base <= be && be <= frame_size && ob >= 0 && ob <= oe && oe <= out_pcm.len else { break; }
                let x0_0 = cur0[base];
                let x0_1 = cur0[base + 1];
                let x0_2 = cur0[base + 2];
                let x0_3 = cur0[base + 3];
                let x1_0 = cur1[base];
                let x1_1 = cur1[base + 1];
                let x1_2 = cur1[base + 2];
                let x1_3 = cur1[base + 3];

                let p01_0 = x0_1 + CELT_PREEMPH_COEF * x0_0;
                let p23_0 = x0_3 + CELT_PREEMPH_COEF * x0_2;
                let s2_0 = (x0_2 + CELT_PREEMPH_COEF * x0_1) + CELT_DEEMPH_A2 * x0_0;
                let s3_0 = p23_0 + CELT_DEEMPH_A2 * p01_0;
                let y0_0 = x0_0 + CELT_PREEMPH_COEF * m0;
                let y1_0 = p01_0 + CELT_DEEMPH_A2 * m0;
                let y2_0 = s2_0 + CELT_DEEMPH_A3 * m0;
                let y3_0 = s3_0 + CELT_DEEMPH_A4 * m0;
                m0 = y3_0;

                let p01_1 = x1_1 + CELT_PREEMPH_COEF * x1_0;
                let p23_1 = x1_3 + CELT_PREEMPH_COEF * x1_2;
                let s2_1 = (x1_2 + CELT_PREEMPH_COEF * x1_1) + CELT_DEEMPH_A2 * x1_0;
                let s3_1 = p23_1 + CELT_DEEMPH_A2 * p01_1;
                let y0_1 = x1_0 + CELT_PREEMPH_COEF * m1;
                let y1_1 = p01_1 + CELT_DEEMPH_A2 * m1;
                let y2_1 = s2_1 + CELT_DEEMPH_A3 * m1;
                let y3_1 = s3_1 + CELT_DEEMPH_A4 * m1;
                m1 = y3_1;

                let out4 = out_pcm[ob..oe];
                let os0 = slot0;
                let os1 = slot1;
                let os2 = out_stride + slot0;
                let os3 = out_stride + slot1;
                let os4 = out_stride * 2 + slot0;
                let os5 = out_stride * 2 + slot1;
                let os6 = out_stride * 3 + slot0;
                let os7 = out_stride * 3 + slot1;
                guard os0 >= 0 && os1 >= 0 && os6 >= 0 && os7 >= 0 && os6 < out4.len && os7 < out4.len else { break; }
                guard os2 >= 0 && os3 >= 0 && os4 >= 0 && os5 >= 0 && os2 < out4.len && os3 < out4.len && os4 < out4.len && os5 < out4.len else {
                    break;
                }
                out4[os0] = y0_0 * CELT_INV_SIG_SCALE;
                out4[os1] = y0_1 * CELT_INV_SIG_SCALE;
                out4[os2] = y1_0 * CELT_INV_SIG_SCALE;
                out4[os3] = y1_1 * CELT_INV_SIG_SCALE;
                out4[os4] = y2_0 * CELT_INV_SIG_SCALE;
                out4[os5] = y2_1 * CELT_INV_SIG_SCALE;
                out4[os6] = y3_0 * CELT_INV_SIG_SCALE;
                out4[os7] = y3_1 * CELT_INV_SIG_SCALE;
            }
            for i in n4_end..frame_size {
                let v0 = cur0[i] + CELT_PREEMPH_COEF * m0;
                let v1 = cur1[i] + CELT_PREEMPH_COEF * m1;
                m0 = v0;
                m1 = v1;
                let b = i * out_stride;
                let d0 = b + slot0;
                let d1 = b + slot1;
                guard d0 >= 0 && d0 < out_pcm.len && d1 >= 0 && d1 < out_pcm.len else { break; }
                out_pcm[d0] = v0 * CELT_INV_SIG_SCALE;
                out_pcm[d1] = v1 * CELT_INV_SIG_SCALE;
            }
        }
    } else {
        guard out_pcm.len >= frame_size * 2 else { return; }
        for g in n4 {
            let base = g * 4;
            let be = base + 4;
            let ob = base * 2;
            guard base >= 0 && be <= frame_size && ob >= 0 && ob + 8 <= out_pcm.len else { break; }
            let x0_0 = cur0[base];
            let x0_1 = cur0[base + 1];
            let x0_2 = cur0[base + 2];
            let x0_3 = cur0[base + 3];
            let x1_0 = cur1[base];
            let x1_1 = cur1[base + 1];
            let x1_2 = cur1[base + 2];
            let x1_3 = cur1[base + 3];

            let p01_0 = x0_1 + CELT_PREEMPH_COEF * x0_0;
            let p23_0 = x0_3 + CELT_PREEMPH_COEF * x0_2;
            let s2_0 = (x0_2 + CELT_PREEMPH_COEF * x0_1) + CELT_DEEMPH_A2 * x0_0;
            let s3_0 = p23_0 + CELT_DEEMPH_A2 * p01_0;
            let y0_0 = x0_0 + CELT_PREEMPH_COEF * m0;
            let y1_0 = p01_0 + CELT_DEEMPH_A2 * m0;
            let y2_0 = s2_0 + CELT_DEEMPH_A3 * m0;
            let y3_0 = s3_0 + CELT_DEEMPH_A4 * m0;
            m0 = y3_0;

            let p01_1 = x1_1 + CELT_PREEMPH_COEF * x1_0;
            let p23_1 = x1_3 + CELT_PREEMPH_COEF * x1_2;
            let s2_1 = (x1_2 + CELT_PREEMPH_COEF * x1_1) + CELT_DEEMPH_A2 * x1_0;
            let s3_1 = p23_1 + CELT_DEEMPH_A2 * p01_1;
            let y0_1 = x1_0 + CELT_PREEMPH_COEF * m1;
            let y1_1 = p01_1 + CELT_DEEMPH_A2 * m1;
            let y2_1 = s2_1 + CELT_DEEMPH_A3 * m1;
            let y3_1 = s3_1 + CELT_DEEMPH_A4 * m1;
            m1 = y3_1;

            out_pcm[ob] = y0_0 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 1] = y0_1 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 2] = y1_0 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 3] = y1_1 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 4] = y2_0 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 5] = y2_1 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 6] = y3_0 * CELT_INV_SIG_SCALE;
            out_pcm[ob + 7] = y3_1 * CELT_INV_SIG_SCALE;
        }
        for i in n4_end..frame_size {
            let v0 = cur0[i] + CELT_PREEMPH_COEF * m0;
            let v1 = cur1[i] + CELT_PREEMPH_COEF * m1;
            m0 = v0;
            m1 = v1;
            out_pcm[i * 2] = v0 * CELT_INV_SIG_SCALE;
            out_pcm[i * 2 + 1] = v1 * CELT_INV_SIG_SCALE;
        }
    }
    deemph0 = m0;
    deemph1 = m1;

    let sh_end = frame_size + CELT_POSTFILTER_HIST;
    guard sh_end <= pf_buf0.len && sh_end <= pf_buf1.len else { return; }
    let src0 = pf_buf0[frame_size..sh_end];
    let src1 = pf_buf1[frame_size..sh_end];
    guard src0.len >= CELT_POSTFILTER_HIST && src1.len >= CELT_POSTFILTER_HIST else { return; }
    for i in CELT_POSTFILTER_HIST {
        pf_buf0[i] = src0[i];
    }
    for i in CELT_POSTFILTER_HIST {
        pf_buf1[i] = src1[i];
    }
}

// Public RFC 6716 Section 4.3 CELT frame decoder matching the contract required by `codec/opus.goose`.
fn celt_decode_frame(
    st:         OpusCeltState&,
    ec:         OpusRangeDec&,
    pkt:        const u8[:],
    frame_size: i64,
    channels:   i64,
    coded_ch:   i64,
    start_band: i64,
    end_band:   i64,
    out_pcm:    f32[:],
    out_stride: i64 = 0,
    slot0:      i64 = 0,
    slot1:      i64 = 1,
) -> CodecError {
    guard frame_size == 120 || frame_size == 240 || frame_size == 480 || frame_size == 960 else {
        return CodecError.UnsupportedBlockSize;
    }
    guard (channels == 1 || channels == 2) && (coded_ch == 1 || coded_ch == 2) else {
        return CodecError.UnsupportedChannelLayout;
    }
    let eff_ch = if out_stride > 0 { out_stride } else { channels };
    guard eff_ch >= channels && out_pcm.len >= frame_size * eff_ch else { return CodecError.OutputBufferTooSmall; }
    if out_stride > 0 {
        guard slot0 >= 0 && slot0 < out_stride && (channels == 1 || (slot1 >= 0 && slot1 < out_stride)) else {
            return CodecError.OutputBufferTooSmall;
        }
    }

    var lm: i32 = 0;
    if frame_size == 240 {
        lm = 1;
    } else if frame_size == 480 {
        lm = 2;
    } else if frame_size == 960 {
        lm = 3;
    }
    let m_blk:      i64 = 1 << (lm as! u32);
    let total_bits: i32 = (ec.buf_len as! i32) * 8;
    var tell = ec.ec_tell();

    var silence = false;
    if tell >= total_bits {
        silence = true;
    } else if tell == 1 {
        silence = ec.ec_dec_bit_logp(pkt, 15) != 0;
    }

    if silence {
        if out_stride > 0 {
            for i in frame_size {
                let b = i * out_stride;
                out_pcm[b + slot0] = 0.0;
                if channels == 2 {
                    out_pcm[b + slot1] = 0.0;
                }
            }
        } else {
            for i in (frame_size * channels) {
                out_pcm[i] = 0.0;
            }
        }
        for i in 42 {
            st.old_band_e[i] = -28.0;
        }
        return CodecError.None;
    }

    // Postfilter parameters (CELT-only frames, `start_band == 0`).
    var pf_period: i32 = 0;
    var pf_gain:   f32 = 0.0;
    var pf_tapset: i32 = 0;
    if start_band == 0 && ec.ec_tell() + 16 <= total_bits {
        if ec.ec_dec_bit_logp(pkt, 1) != 0 {
            let octave = ec.ec_dec_uint(pkt, 6) as! i32;
            pf_period = (16 << (octave as! u32)) + (ec.ec_dec_bits(pkt, (4 + octave) as! u32) as! i32) - 1;
            let qg = ec.ec_dec_bits(pkt, 3) as! i32;
            if ec.ec_tell() + 2 <= total_bits {
                pf_tapset = ec.ec_dec_icdf(pkt, CELT_TAPSET_ICDF[..], 2);
            }
            pf_gain = 0.09375 * ((qg + 1));
        }
    }

    var is_transient = false;
    if lm > 0 && ec.ec_tell() + 3 <= total_bits {
        is_transient = ec.ec_dec_bit_logp(pkt, 3) != 0;
    }
    let short_blocks: i64 = if is_transient { m_blk } else { 0 };

    var intra: i32 = 0;
    if ec.ec_tell() + 3 <= total_bits {
        intra = ec.ec_dec_bit_logp(pkt, 3);
    }

    // Coarse energy decoding.
    celt_unquant_coarse_energy(start_band, end_band, st.old_band_e[..], intra, ec, pkt, coded_ch, lm);

    // TF resolution.
    var tf_res: i32[21] = [0; 21];
    let is_trans_i: i32 = if is_transient { 1 } else { 0 };
    celt_tf_decode(start_band, end_band, is_trans_i, tf_res[..], lm, ec, pkt);

    // Spread.
    var spread = CELT_SPREAD_NORMAL;
    if ec.ec_tell() + 4 <= total_bits {
        spread = ec.ec_dec_icdf(pkt, CELT_SPREAD_ICDF[..], 5);
    }

    // Dynamic allocation + trim.
    var cap: i32[21] = [0; 21];
    celt_init_caps(cap[..], lm, coded_ch);
    var offsets:       i32[21] = [0; 21];
    var dynalloc_logp: i32     = 6;
    var total_bits_q3 = total_bits << CELT_BITRES;
    var tell_q3 = ec.ec_tell_frac() as! i32;
    for i in start_band..end_band {
        let w0:    i32 = CELT_EBANDS_48K[i + 1] - CELT_EBANDS_48K[i];
        let width: i32 = ((coded_ch as! i32) * w0) << lm;
        let quanta = min(width << CELT_BITRES, max(6 << CELT_BITRES, width));
        var dynalloc_loop_logp = dynalloc_logp;
        var boost: i32 = 0;
        while tell_q3 + (dynalloc_loop_logp << CELT_BITRES) < total_bits_q3 && boost < cap[i] {
            let flag = ec.ec_dec_bit_logp(pkt, dynalloc_loop_logp as! u32);
            tell_q3 = ec.ec_tell_frac() as! i32;
            if flag == 0 {
                break;
            }
            boost += quanta;
            total_bits_q3 -= quanta;
            dynalloc_loop_logp = 1;
        }
        if boost > 0 {
            dynalloc_logp = max(2, dynalloc_logp - 1);
        }
        offsets[i] = boost;
    }

    var alloc_trim: i32 = 5;
    if ec.ec_tell() + 6 <= total_bits {
        alloc_trim = ec.ec_dec_icdf(pkt, CELT_TRIM_ICDF[..], 7);
    }

    let bits_left_q3 = ((total_bits << CELT_BITRES) - (ec.ec_tell_frac() as! i32)) - 1;
    let anti_collapse_rsv: i32 = if is_transient && lm >= 2 && bits_left_q3 >= ((lm + 2) << CELT_BITRES) {
        1 << CELT_BITRES
    } else {
        0
    };
    let alloc_bits = bits_left_q3 - anti_collapse_rsv;

    var pulses:        i32[21] = [0; 21];
    var fine_quant:    i32[21] = [0; 21];
    var fine_priority: i32[21] = [0; 21];
    let coded_bands, intensity, dual_stereo, balance = celt_compute_allocation(
        start_band, end_band, offsets[..], cap[..], alloc_trim, alloc_bits,
        pulses[..], fine_quant[..], fine_priority[..], coded_ch, lm, ec, pkt,
    );

    // Fine energy decoding.
    celt_unquant_fine_energy(start_band, end_band, st.old_band_e[..], fine_quant[..], ec, pkt, coded_ch);

    // PVQ spectral decoding (`celt_quant_all_bands` overwrites every bin in `start_band..end_band`,
    // and `celt_denormalise_bands` zeroes outside `start_band..end_band`).
    var collapse_masks: u8[42] = [0; 42];
    st.rng = celt_quant_all_bands(
        start_band, end_band,
        st.x_buf[0..960], st.x_buf[960..1920],
        st.norm_x[..], st.norm_y[..], st.band_scratch[..],
        st.pvq_iy[..], st.had_tmp[..],
        coded_ch == 2,
        collapse_masks[..], pulses[..], short_blocks, spread, dual_stereo, intensity,
        tf_res[..], (total_bits << CELT_BITRES) - anti_collapse_rsv, balance, ec, pkt, lm, coded_bands, st.rng,
    );

    var anti_collapse_on: i32 = 0;
    if anti_collapse_rsv > 0 {
        anti_collapse_on = ec.ec_dec_bits(pkt, 1) as! i32;
    }

    // Final energy bits.
    celt_unquant_energy_finalise(start_band, end_band, st.old_band_e[..], fine_quant[..], fine_priority[..], total_bits - ec.ec_tell(), ec, pkt, coded_ch);

    if anti_collapse_on != 0 {
        st.rng = celt_anti_collapse(
            st.x_buf[..], collapse_masks[..], lm, coded_ch, start_band, end_band,
            st.old_band_e[..], st.old_log_e[..], st.old_log_e2[..], pulses[..], st.rng,
        );
    }

    // Update energy history.
    for i in 42 {
        st.old_log_e2[i] = st.old_log_e[i];
        st.old_log_e[i] = max(-28.0, st.old_band_e[i]);
    }

    // Denormalise -> IMDCT + overlap-add -> Comb postfilter -> De-emphasis.
    guard coded_ch >= 1 && coded_ch <= 2 && frame_size > 0 && frame_size <= CELT_MAX_FRAME_SIZE else {
        return CodecError.InvalidHeader;
    }
    guard short_blocks == 0 || (short_blocks > 0 && short_blocks * CELT_SHORT_MDCT_SIZE == frame_size) else {
        return CodecError.CorruptedBitstream;
    }
    let pf_active = st.postfilter_gain != 0.0 || pf_gain != 0.0;
    for c in coded_ch {
        let x_off = c * CELT_MAX_FRAME_SIZE;
        let e_off = c * CELT_NB_EBANDS;
        celt_denormalise_bands(
            st.x_buf[x_off..x_off + frame_size],
            st.freq[..],
            st.old_band_e[e_off..e_off + CELT_NB_EBANDS],
            start_band, end_band, m_blk, frame_size,
        );

        let ov_base = c * CELT_OVERLAP;
        let pf_ch = c * CELT_PF_STRIDE;
        let pf_cur = pf_ch + CELT_POSTFILTER_HIST;
        let pf_s = st.postfilter_mem[pf_cur..pf_cur + frame_size + CELT_OVERLAP];
        let ov_s = st.overlap_mem[ov_base..ov_base + CELT_OVERLAP];
        if short_blocks != 0 {
            for i in CELT_OVERLAP {
                pf_s[i] = ov_s[i];
            }
            for i in CELT_OVERLAP..(frame_size + CELT_OVERLAP) {
                pf_s[i] = 0.0;
            }
            let short_n = CELT_SHORT_MDCT_SIZE;
            var sb_tmp: f32[240] = [0.0; 240];
            for b in short_blocks {
                celt_mdct_backward(st.freq[..], b, short_blocks, short_n, st.mdct_buf[..], sb_tmp[..], 0);
                let b_off = b * short_n;
                let pf_b = pf_s[b_off..b_off + short_n + CELT_OVERLAP];
                for i in (short_n + CELT_OVERLAP) {
                    pf_b[i] += sb_tmp[i];
                }
            }
        } else {
            // Long block: write IMDCT output directly into `st.postfilter_mem[pf_cur..]` and add TDAC overlap head in-place.
            celt_mdct_backward(st.freq[..], 0, 1, frame_size, st.mdct_buf[..], st.postfilter_mem[..], pf_cur);
            for i in CELT_OVERLAP {
                pf_s[i] += ov_s[i];
            }
        }

        // Save new TDAC overlap tail.
        let pf_tail = pf_s[frame_size..frame_size + CELT_OVERLAP];
        for i in CELT_OVERLAP {
            ov_s[i] = pf_tail[i];
        }

        let pf_sl = st.postfilter_mem[pf_ch..pf_ch + CELT_PF_STRIDE];
        if channels == 2 && coded_ch == 2 {
            if pf_active {
                celt_comb_filter_inplace(
                    pf_sl, CELT_POSTFILTER_HIST,
                    st.postfilter_period, st.postfilter_period, CELT_OVERLAP,
                    st.postfilter_gain, st.postfilter_gain,
                    st.postfilter_tapset, st.postfilter_tapset,
                );
                if frame_size > CELT_OVERLAP {
                    celt_comb_filter_inplace(
                        pf_sl, CELT_POSTFILTER_HIST + CELT_OVERLAP,
                        st.postfilter_period, pf_period, frame_size - CELT_OVERLAP,
                        st.postfilter_gain, pf_gain,
                        st.postfilter_tapset, pf_tapset,
                    );
                }
            }
        } else {
            // In-place IIR comb postfilter + de-emphasis + interleave + history shift (`checkfree`).
            celt_postfilter_deemph_out(
                pf_sl,
                pf_active,
                st.postfilter_period, pf_period,
                st.postfilter_gain, pf_gain,
                st.postfilter_tapset, pf_tapset,
                frame_size,
                st.deemph_mem[c],
                out_pcm,
                channels,
                coded_ch,
                c,
                out_stride,
                slot0,
                slot1,
            );
        }
    }
    if channels == 2 && coded_ch == 2 {
        celt_deemph_stereo_out(
            st.postfilter_mem[0..CELT_PF_STRIDE],
            st.postfilter_mem[CELT_PF_STRIDE..CELT_PF_STRIDE * 2],
            frame_size,
            st.deemph_mem[0],
            st.deemph_mem[1],
            out_pcm,
            out_stride,
            slot0,
            slot1,
        );
    }

    st.postfilter_period_old = st.postfilter_period;
    st.postfilter_gain_old = st.postfilter_gain;
    st.postfilter_tapset_old = st.postfilter_tapset;
    st.postfilter_period = pf_period;
    st.postfilter_gain = pf_gain;
    st.postfilter_tapset = pf_tapset;
    if frame_size < CELT_OVERLAP {
        st.postfilter_period_old = pf_period;
        st.postfilter_gain_old = pf_gain;
        st.postfilter_tapset_old = pf_tapset;
    }
    return CodecError.None;
}

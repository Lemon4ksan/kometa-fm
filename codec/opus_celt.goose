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
const CELT_PREEMPH_COEF:      f32 = 0.85000610;
const CELT_INV_SIG_SCALE:     f32 = 1.0 / 32768.0;
const CELT_INV_SQRT2:         f32 = 0.7071067811865475;
const CELT_EPSILON:           f32 = 1e-15;
const CELT_VERY_SMALL:        f32 = 1e-30;

// Stateful zero-allocation RFC 6716 CELT decoder state (~11 KiB inline).
// All fields have valid RFC 6716 initial defaults so `OpusCeltState { .. }` is ready to use.
struct OpusCeltState {
    old_band_e:            f32[42]   = [0.0; 42],
    old_log_e:             f32[42]   = [-28.0; 42],
    old_log_e2:            f32[42]   = [-28.0; 42],
    bg_e:                  f32[42]   = [0.0; 42],
    overlap_mem:           f32[240]  = [0.0; 240],
    postfilter_mem:        f32[2048] = [0.0; 2048],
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
    for i in 2048 {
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
    if n < 0 {
        return -((-n) / d);
    }
    return n / d;
}

inline fn celt_frac_mul16(a: i32, b: i32) -> i32 {
    return (16384 + a * b) >> 15;
}

// RFC 6716 bit-exact Q15 cosine approximation for `x in [0, 16384]`.
fn celt_bitexact_cos(x: i32) -> i32 {
    let tmp = (4096 + x * x) >> 13;
    let x2 = clamp(tmp, 0, 32767);
    let inner: i32 = -626;
    let p1 = 8277 + celt_frac_mul16(inner, x2);
    let p2 = -7651 + celt_frac_mul16(x2, p1);
    let res = (32767 - x2) + celt_frac_mul16(x2, p2);
    return 1 + res;
}

// RFC 6716 bit-exact log2(tan(theta)) used for mid/side and split bit allocation.
fn celt_bitexact_log2tan(isin_in: i32, icos_in: i32) -> i32 {
    let lc = ec_ilog(icos_in as! u32);
    let ls = ec_ilog(isin_in as! u32);
    let icos = icos_in << (15 - lc);
    let isin = isin_in << (15 - ls);
    let t_sin = celt_frac_mul16(isin, celt_frac_mul16(isin, -2597) + 7932);
    let t_cos = celt_frac_mul16(icos, celt_frac_mul16(icos, -2597) + 7932);
    return ((ls - lc) << 11) + t_sin - t_cos;
}

// Exact integer floor(sqrt(val)) for `val > 0` (used by triangular theta PDF).
fn celt_isqrt32(val_in: u32) -> u32 {
    guard val_in > 0 else { return 0; }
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

// Looks up pseudo-pulse index `q` for `bits` (1/8-bit units) in band `band` at level `lm`.
fn celt_bits2pulses(band: i64, lm: i32, bits_in: i32) -> i32 {
    let row_idx: i64 = ((lm + 1)) * CELT_NB_EBANDS + band;
    guard row_idx >= 0 && row_idx < 105 else { return 0; }
    let base: i64 = CELT_CACHE_INDEX50[row_idx];
    guard base >= 0 && base < 392 else { return 0; }

    var lo: i32 = 0;
    var hi: i32 = CELT_CACHE_BITS50[base];
    let bits = bits_in - 1;
    for _ in CELT_LOG_MAX_PSEUDO {
        let mid = (lo + hi + 1) >> 1;
        let cval: i32 = CELT_CACHE_BITS50[base + mid];
        if cval >= bits {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    let lo_val: i32 = if lo == 0 { -1 } else { CELT_CACHE_BITS50[base + lo] };
    let hi_val: i32 = CELT_CACHE_BITS50[base + hi];
    if bits - lo_val <= hi_val - bits {
        return lo;
    }
    return hi;
}

// Returns the required 1/8-bit cost for pseudo-pulse index `pulses` in band `band` at level `lm`.
inline fn celt_pulses2bits(band: i64, lm: i32, pulses: i32) -> i32 {
    if pulses == 0 {
        return 0;
    }
    let row_idx: i64 = ((lm + 1)) * CELT_NB_EBANDS + band;
    guard row_idx >= 0 && row_idx < 105 else { return 0; }
    let base: i64 = CELT_CACHE_INDEX50[row_idx];
    guard base >= 0 && base + pulses < 392 else { return 0; }
    return (CELT_CACHE_BITS50[base + pulses] as i32) + 1;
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

fn celt_cwrsi(n_in: i64, k_in: i64, idx_in: u32, y: i32[:]) -> f32 {
    var n = n_in;
    var k = k_in;
    var idx = idx_in;
    var pos: i64 = 0;
    var yy:  f32 = 0.0;

    while n > 2 {
        if k >= n {
            let row_off: i64 = CELT_PVQ_U_ROW_OFF[n];
            var p: u32 = CELT_PVQ_U_DATA[row_off + k + 1];
            var neg = false;
            if idx >= p {
                neg = true;
                idx -= p;
            }
            let k0 = k;
            let q: u32 = CELT_PVQ_U_DATA[row_off + n];
            if q > idx {
                k = n;
                loop {
                    k -= 1;
                    p = CELT_PVQ_U_DATA[CELT_PVQ_U_ROW_OFF[k] + n];
                    if p <= idx {
                        break;
                    }
                }
            } else {
                p = CELT_PVQ_U_DATA[row_off + k];
                while p > idx {
                    k -= 1;
                    p = CELT_PVQ_U_DATA[row_off + k];
                }
            }
            idx -= p;
            let mag: i32 = (k0 - k) as! i32;
            let val: i32 = if neg { -mag } else { mag };
            y[pos] = val;
            pos += 1;
            let vf = val as f32;
            yy += vf * vf;
        } else {
            var p: u32 = CELT_PVQ_U_DATA[CELT_PVQ_U_ROW_OFF[k] + n];
            let q: u32 = CELT_PVQ_U_DATA[(CELT_PVQ_U_ROW_OFF[k + 1]) + n];
            if p <= idx && idx < q {
                idx -= p;
                y[pos] = 0;
                pos += 1;
            } else {
                var neg = false;
                if idx >= q {
                    neg = true;
                    idx -= q;
                }
                let k0 = k;
                loop {
                    k -= 1;
                    p = CELT_PVQ_U_DATA[CELT_PVQ_U_ROW_OFF[k] + n];
                    if p <= idx {
                        break;
                    }
                }
                idx -= p;
                let mag: i32 = (k0 - k) as! i32;
                let val: i32 = if neg { -mag } else { mag };
                y[pos] = val;
                pos += 1;
                let vf = val as f32;
                yy += vf * vf;
            }
        }
        n -= 1;
    }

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
    let mag2: i32 = (k0_2 - k) as! i32;
    let val2: i32 = if neg2 { -mag2 } else { mag2 };
    y[pos] = val2;
    pos += 1;
    let vf2 = val2 as f32;
    yy += vf2 * vf2;

    // n == 1
    let val1: i32 = if idx != 0 { -(k as! i32) } else { k as! i32 };
    y[pos] = val1;
    let vf1 = val1 as f32;
    yy += vf1 * vf1;
    return yy;
}

fn celt_decode_pulses(y: i32[:], n: i64, k: i64, ec: OpusRangeDec&, pkt: const u8[:]) -> f32 {
    let v = celt_pvq_v(n, k);
    let idx = ec.ec_dec_uint(pkt, v);
    return celt_cwrsi(n, k, idx, y);
}

fn celt_renormalise_vector(x: f32[:], n: i64, gain: f32) {
    var energy: f32 = CELT_EPSILON;
    for i in n {
        energy += x[i] * x[i];
    }
    let g: f32 = gain / opus_sqrt_f32(energy);
    for i in n {
        x[i] *= g;
    }
}

fn celt_exp_rotation1(x: f32[:], len: i64, stride: i64, c: f32, s: f32) {
    let ms = -s;
    for i in 0..(len - stride) {
        let x1 = x[i];
        let x2 = x[i + stride];
        x[i + stride] = c * x2 + s * x1;
        x[i] = c * x1 + ms * x2;
    }
    var i = len - 2 * stride - 1;
    while i >= 0 {
        let x1 = x[i];
        let x2 = x[i + stride];
        x[i + stride] = c * x2 + s * x1;
        x[i] = c * x1 + ms * x2;
        i -= 1;
    }
}

fn celt_exp_rotation(x: f32[:], len_in: i64, dir: i32, stride: i64, k: i64, spread: i32) {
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
    let gain:    f32 = (len_in as f32) / ((len_in + factor * k));
    let theta:   f32 = 0.5 * gain * gain;
    let half_pi: f32 = 1.5707963267948966;
    let c = opus_cos_f32(half_pi * theta);
    let s = opus_cos_f32(half_pi * (1.0 - theta));

    var stride2: i64 = 0;
    if len_in >= 8 * stride {
        stride2 = 1;
        while (stride2 * stride2 + stride2) * stride + (stride >> 2) < len_in {
            stride2 += 1;
        }
    }
    let sub_len = len_in / stride;
    for i in stride {
        let off = i * sub_len;
        if dir < 0 {
            if stride2 != 0 {
                celt_exp_rotation1(x[off..off + sub_len], sub_len, stride2, s, c);
            }
            celt_exp_rotation1(x[off..off + sub_len], sub_len, 1, c, s);
        } else {
            celt_exp_rotation1(x[off..off + sub_len], sub_len, 1, c, -s);
            if stride2 != 0 {
                celt_exp_rotation1(x[off..off + sub_len], sub_len, stride2, s, -c);
            }
        }
    }
}

fn celt_extract_collapse_mask(iy: const i32[:], n: i64, b_blocks: i64) -> u32 {
    if b_blocks <= 1 {
        return 1;
    }
    let n0 = n / b_blocks;
    var mask: u32 = 0;
    let one: u32 = 1;
    for i in b_blocks {
        var tmp: i32 = 0;
        for j in n0 {
            tmp |= iy[i * n0 + j];
        }
        if tmp != 0 {
            mask |= one << (i as! u32);
        }
    }
    return mask;
}

fn celt_alg_unquant(
    x:        f32[:],
    n:        i64,
    k:        i64,
    spread:   i32,
    b_blocks: i64,
    ec:       OpusRangeDec&,
    pkt:      const u8[:],
    gain:     f32,
) -> u32 {
    var iy: i32[176] = [0; 176];
    guard n >= 2 && n <= 176 && k > 0 else { return 0; }
    let ryy = celt_decode_pulses(iy[..n], n, k, ec, pkt);
    let g: f32 = gain / opus_sqrt_f32(ryy);
    for i in n {
        x[i] = g * iy[i];
    }
    celt_exp_rotation(x[..n], n, -1, b_blocks, k, spread);
    return celt_extract_collapse_mask(iy[..n], n, b_blocks);
}

// ---- hadamard, stereo merge, & band recursion ------------------------------

fn celt_haar1(x: f32[:], n0_in: i64, stride: i64) {
    let n0 = n0_in >> 1;
    for i in stride {
        for j in n0 {
            let idx0 = stride * 2 * j + i;
            let idx1 = stride * (2 * j + 1) + i;
            let t1 = CELT_INV_SQRT2 * x[idx0];
            let t2 = CELT_INV_SQRT2 * x[idx1];
            x[idx0] = t1 + t2;
            x[idx1] = t1 - t2;
        }
    }
}

fn celt_deinterleave_hadamard(x: f32[:], n0: i64, stride: i64, hadamard: bool) {
    let n = n0 * stride;
    guard n <= 176 else { return; }
    var tmp: f32[176] = [0.0; 176];
    if hadamard {
        let ord_base = stride - 2;
        for i in stride {
            let dst_row: i64 = CELT_ORDERY_TABLE[ord_base + i];
            for j in n0 {
                tmp[dst_row * n0 + j] = x[j * stride + i];
            }
        }
    } else {
        for i in stride {
            for j in n0 {
                tmp[i * n0 + j] = x[j * stride + i];
            }
        }
    }
    for i in n {
        x[i] = tmp[i];
    }
}

fn celt_interleave_hadamard(x: f32[:], n0: i64, stride: i64, hadamard: bool) {
    let n = n0 * stride;
    guard n <= 176 else { return; }
    var tmp: f32[176] = [0.0; 176];
    if hadamard {
        let ord_base = stride - 2;
        for i in stride {
            let src_row: i64 = CELT_ORDERY_TABLE[ord_base + i];
            for j in n0 {
                tmp[j * stride + i] = x[src_row * n0 + j];
            }
        }
    } else {
        for i in stride {
            for j in n0 {
                tmp[j * stride + i] = x[i * n0 + j];
            }
        }
    }
    for i in n {
        x[i] = tmp[i];
    }
}

fn celt_stereo_merge(x: f32[:], y: f32[:], mid: f32, n: i64) {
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
    let lgain: f32 = 1.0 / opus_sqrt_f32(el);
    let rgain: f32 = 1.0 / opus_sqrt_f32(er);
    for j in n {
        let l = mid * x[j];
        let r = y[j];
        x[j] = lgain * (l - r);
        y[j] = rgain * (l + r);
    }
}

fn celt_compute_qn(n: i32, b: i32, offset: i32, pulse_cap: i32, stereo: bool) -> i32 {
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
            let x0: i32 = qn / 2;
            let ft: i32 = p0 * (x0 + 1) + x0;
            let fs: i32 = ec.ec_decode(ft as! u32) as! i32;
            let x: i32 = if fs < (x0 + 1) * p0 {
                fs / p0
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
        itheta = (itheta * 16384) / qn;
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

    let row_idx:        i64 = ((lm + 1)) * CELT_NB_EBANDS + ctx.band;
    let cache_base:     i64 = CELT_CACHE_INDEX50[row_idx];
    let max_idx:        i64 = CELT_CACHE_BITS50[cache_base];
    let max_cache_bits: i32 = CELT_CACHE_BITS50[cache_base + max_idx];

    if lm != -1 && b > max_cache_bits + 12 && n > 2 {
        n >>= 1;
        lm -= 1;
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
                delta = min(0, delta + (((n as! i32) << CELT_BITRES) >> (5 - lm)));
            }
        }
        var mbits = max(0, min(b, celt_sudiv(b - delta, 2)));
        var sbits = b - mbits;
        ctx.remaining_bits -= sctx.qalloc;

        let x_lo = x[0..n];
        let x_hi = x[n..2 * n];
        let lb_lo = if has_lowband { lowband[0..n] } else { lowband };
        let lb_hi = if has_lowband { lowband[n..2 * n] } else { lowband };
        let b_u32 = b_blk as! u32;
        let b0_half_u32 = (b0 >> 1) as! u32;

        var rebalance = ctx.remaining_bits;
        if mbits >= sbits {
            cm = celt_quant_partition(ctx, x_lo, n, mbits, b_blk, lb_lo, has_lowband, lm, gain * mid, fill, ec, pkt);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 0 {
                sbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_partition(
                ctx, x_hi, n, sbits, b_blk, lb_hi, has_lowband, lm, gain * side, fill >> b_u32, ec, pkt,
            ) << b0_half_u32;
        } else {
            cm = celt_quant_partition(
                ctx, x_hi, n, sbits, b_blk, lb_hi, has_lowband, lm, gain * side, fill >> b_u32, ec, pkt,
            ) << b0_half_u32;
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 16384 {
                mbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_partition(ctx, x_lo, n, mbits, b_blk, lb_lo, has_lowband, lm, gain * mid, fill, ec, pkt);
        }
    } else {
        var q = celt_bits2pulses(ctx.band, lm, b);
        var curr_bits = celt_pulses2bits(ctx.band, lm, q);
        ctx.remaining_bits -= curr_bits;

        while ctx.remaining_bits < 0 && q > 0 {
            ctx.remaining_bits += curr_bits;
            q -= 1;
            curr_bits = celt_pulses2bits(ctx.band, lm, q);
            ctx.remaining_bits -= curr_bits;
        }

        if q != 0 {
            let k: i64 = celt_get_pulses(q);
            cm = celt_alg_unquant(x, n, k, ctx.spread, b_blk, ec, pkt, gain);
        } else {
            let one:     u32 = 1;
            let cm_mask: u32 = (one << (b_blk as! u32)) - 1;
            fill &= cm_mask;
            if fill == 0 {
                for j in n {
                    x[j] = 0.0;
                }
            } else {
                if !has_lowband {
                    for j in n {
                        ctx.seed = celt_lcg_rand(ctx.seed);
                        let rv: i32 = (ctx.seed as! i32) >> 20;
                        x[j] = rv;
                    }
                    cm = cm_mask;
                } else {
                    for j in n {
                        ctx.seed = celt_lcg_rand(ctx.seed);
                        let tmp: f32 = if (ctx.seed & 0x8000) != 0 { 1.0 / 256.0 } else { -1.0 / 256.0 };
                        x[j] = lowband[j] + tmp;
                    }
                    cm = fill;
                }
                celt_renormalise_vector(x, n, gain);
            }
        }
    }
    return cm;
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
    ec:                  OpusRangeDec&,
    pkt:                 const u8[:],
) -> u32 {
    if n == 1 {
        return celt_quant_band_n1(ctx, x, x, false, lowband_out, has_lowband_out, ec, pkt);
    }

    let n0 = n;
    var b_blk = b_blk_in;
    var b0 = b_blk_in;
    let long_blocks = b0 == 1;
    var n_b = n / b_blk;
    var tf_change = ctx.tf_change;
    var recombine:   i64 = if tf_change > 0 { tf_change } else { 0 };
    var time_divide: i64 = 0;
    var fill = fill_in;

    var use_scratch = false;
    if has_lowband_scratch && has_lowband && (recombine != 0 || ((n_b & 1) == 0 && tf_change < 0) || b0 > 1) {
        for j in n {
            lowband_scratch[j] = lowband_in[j];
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
        celt_deinterleave_hadamard(lb, n_b >> recombine, b0 << recombine, long_blocks);
    }

    var cm = celt_quant_partition(ctx, x, n, b, b_blk, lb, has_lowband, lm, gain, fill, ec, pkt);

    if b0 > 1 {
        celt_interleave_hadamard(x, n_b >> recombine, b0 << recombine, long_blocks);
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
        let scale = opus_sqrt_f32(n0);
        for j in n0 {
            lowband_out[j] = scale * x[j];
        }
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
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, orig_fill, ec, pkt,
            );
            x[0] = -sign * y[1];
            x[1] = sign * y[0];
        } else {
            cm = celt_quant_band(
                ctx, x, n, mbits, b_blk, lowband, has_lowband, lm,
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, orig_fill, ec, pkt,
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
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, fill, ec, pkt,
            );
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 0 {
                sbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_band(
                ctx, y, n, sbits, b_blk, y, false, lm,
                y, false, side, y, false, fill >> b_u32, ec, pkt,
            );
        } else {
            cm = celt_quant_band(
                ctx, y, n, sbits, b_blk, y, false, lm,
                y, false, side, y, false, fill >> b_u32, ec, pkt,
            );
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if rebalance > (3 << CELT_BITRES) && sctx.itheta != 16384 {
                mbits += rebalance - (3 << CELT_BITRES);
            }
            cm |= celt_quant_band(
                ctx, x, n, mbits, b_blk, lowband, has_lowband, lm,
                lowband_out, has_lowband_out, 1.0, lowband_scratch, has_lowband_scratch, fill, ec, pkt,
            );
        }
        celt_stereo_merge(x, y, mid, n);
    }

    if sctx.inv {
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
    let m_blk:    i64 = 1 << (lm as! u32);
    let b_blk:    i64 = if short_blocks != 0 { m_blk } else { 1 };
    let norm_len: i64 = (CELT_EBANDS_48K[end] as i64) << (lm as! u32);
    var norm_x:  f32[960] = [0.0; 960];
    var norm_y:  f32[960] = [0.0; 960];
    var scratch: f32[256] = [0.0; 256];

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
            let curr_balance = celt_sudiv(balance, min(3, (coded_bands - i) as! i32));
            b = clamp(pulses[i] + curr_balance, 0, 16383);
        }
        if i == end - 1 {
            last = 1;
        }
        let _ = last;

        let e0: i64 = (CELT_EBANDS_48K[i] as i64) << (lm as! u32);
        let e1: i64 = (CELT_EBANDS_48K[i + 1] as i64) << (lm as! u32);
        let n:  i64 = e1 - e0;

        if (CELT_EBANDS_48K[i] as i64) - (CELT_EBANDS_48K[i + 1]) != 0 && update_lowband {
            lowband_offset = i;
        }
        let has_lb = lowband_offset != 0 && (i >= 1 || lowband_offset > 0) &&
            ((CELT_EBANDS_48K[i] as i64) >= CELT_EBANDS_48K[lowband_offset]);
        var lb_pos: i64 = 0;
        var effective_lowband = false;
        if lowband_offset != 0 {
            let cand = e0 - n;
            if cand >= 0 && cand + n <= norm_len && lowband_offset < i {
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
            var k: i64 = start;
            while k < i {
                let k0: i64 = (CELT_EBANDS_48K[k] as i64) << (lm as! u32);
                let k1: i64 = (CELT_EBANDS_48K[k + 1] as i64) << (lm as! u32);
                if k1 > lb_pos && k0 < lb_end {
                    if has_y {
                        fill_x |= collapse_masks[k * 2];
                        fill_y |= collapse_masks[k * 2 + 1];
                    } else {
                        fill_x |= collapse_masks[k];
                    }
                }
                k += 1;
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
        let has_scratch = n <= 256;

        if has_y {
            let y_sl = y_buf[e0..e1];
            let lb_y = if effective_lowband { norm_y[lb_pos..lb_pos + n] } else { norm_y[0..n] };
            let out_y = norm_y[e0..e1];
            if dual_stereo != 0 && i == intensity {
                for j in e0 {
                    norm_x[j] = 0.5 * (norm_x[j] + norm_y[j]);
                }
            }
            if dual_stereo != 0 && i < intensity {
                let b_half = b / 2;
                let cm0 = celt_quant_band(
                    ctx, x_sl, n, b_half, b_blk, lb_x, effective_lowband, lm,
                    out_x, true, 1.0, scratch[..], has_scratch, fill_x, ec, pkt,
                );
                let cm1 = celt_quant_band(
                    ctx, y_sl, n, b_half, b_blk, lb_y, effective_lowband, lm,
                    out_y, true, 1.0, scratch[..], has_scratch, fill_y, ec, pkt,
                );
                collapse_masks[i * 2] = cm0 as! u8;
                collapse_masks[i * 2 + 1] = cm1 as! u8;
            } else {
                let fill_st = fill_x | (fill_y << (b_blk as! u32));
                let cm = celt_quant_band_stereo(
                    ctx, x_sl, y_sl, n, b, b_blk, lb_x, effective_lowband, lm,
                    out_x, true, scratch[..], has_scratch, fill_st, ec, pkt,
                );
                collapse_masks[i * 2] = cm as! u8;
                collapse_masks[i * 2 + 1] = cm as! u8;
            }
        } else {
            let cm = celt_quant_band(
                ctx, x_sl, n, b, b_blk, lb_x, effective_lowband, lm,
                out_x, true, 1.0, scratch[..], has_scratch, fill_x, ec, pkt,
            );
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
            let sqrt_1: f32 = 1.0 / opus_sqrt_f32((n0 << (lm as! u32)));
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
fn celt_denormalise_bands(
    x:          const f32[:],
    freq:       f32[:],
    old_band_e: const f32[:],
    start:      i64,
    end:        i64,
    m_blk:      i64,
    n_tot:      i64,
) {
    let start_bin = CELT_EBANDS_48K[start] * m_blk;
    for j in start_bin {
        freq[j] = 0.0;
    }
    for i in start..end {
        let e0 = CELT_EBANDS_48K[i] * m_blk;
        let e1 = min((CELT_EBANDS_48K[i + 1]) * m_blk, n_tot);
        let g = opus_exp2_f32(min(32.0, old_band_e[i] + CELT_E_MEANS[i]));
        for j in e0..e1 {
            freq[j] = x[j] * g;
        }
    }
    let end_bin = min(CELT_EBANDS_48K[end] * m_blk, n_tot);
    for j in end_bin..n_tot {
        freq[j] = 0.0;
    }
}

// Mixed-radix DIT Kiss-FFT butterfly stage (radix 2, 3, 4, or 5) using `CELT_FFT_TWIDDLES_RE/IM`.
fn celt_fft_stage(re: f32[:], im: f32[:], n: i64, m: i64, r: i64) {
    let step = 480 / (m * r);
    let grp = m * r;
    var base: i64 = 0;

    if r == 2 {
        while base < n {
            for k in m {
                let i0 = base + k;
                let i1 = i0 + m;
                let ti = (k * step) % 480;
                let wr = CELT_FFT_TWIDDLES_RE[ti];
                let wi = CELT_FFT_TWIDDLES_IM[ti];
                let tr = re[i1] * wr - im[i1] * wi;
                let ti_v = re[i1] * wi + im[i1] * wr;
                let ur = re[i0];
                let ui = im[i0];
                re[i0] = ur + tr;
                im[i0] = ui + ti_v;
                re[i1] = ur - tr;
                im[i1] = ui - ti_v;
            }
            base += grp;
        }
        return;
    }

    if r == 4 {
        while base < n {
            for k in m {
                let i0 = base + k;
                let i1 = i0 + m;
                let i2 = i1 + m;
                let i3 = i2 + m;

                let t1 = (k * step) % 480;
                let t2 = (2 * k * step) % 480;
                let t3 = (3 * k * step) % 480;

                let r0 = re[i0];
                let m0 = im[i0];
                let r1 = re[i1] * CELT_FFT_TWIDDLES_RE[t1] - im[i1] * CELT_FFT_TWIDDLES_IM[t1];
                let m1 = re[i1] * CELT_FFT_TWIDDLES_IM[t1] + im[i1] * CELT_FFT_TWIDDLES_RE[t1];
                let r2 = re[i2] * CELT_FFT_TWIDDLES_RE[t2] - im[i2] * CELT_FFT_TWIDDLES_IM[t2];
                let m2 = re[i2] * CELT_FFT_TWIDDLES_IM[t2] + im[i2] * CELT_FFT_TWIDDLES_RE[t2];
                let r3 = re[i3] * CELT_FFT_TWIDDLES_RE[t3] - im[i3] * CELT_FFT_TWIDDLES_IM[t3];
                let m3 = re[i3] * CELT_FFT_TWIDDLES_IM[t3] + im[i3] * CELT_FFT_TWIDDLES_RE[t3];

                let s0r = r0 + r2;
                let s0i = m0 + m2;
                let s1r = r0 - r2;
                let s1i = m0 - m2;
                let s2r = r1 + r3;
                let s2i = m1 + m3;
                let s3r = r1 - r3;
                let s3i = m1 - m3;

                re[i0] = s0r + s2r;
                im[i0] = s0i + s2i;
                re[i2] = s0r - s2r;
                im[i2] = s0i - s2i;
                re[i1] = s1r + s3i;
                im[i1] = s1i - s3r;
                re[i3] = s1r - s3i;
                im[i3] = s1i + s3r;
            }
            base += grp;
        }
        return;
    }

    if r == 3 {
        let c3: f32 = -0.5;
        let s3: f32 = -0.8660254037844386;
        while base < n {
            for k in m {
                let i0 = base + k;
                let i1 = i0 + m;
                let i2 = i1 + m;
                let t1 = (k * step) % 480;
                let t2 = (2 * k * step) % 480;

                let r0 = re[i0];
                let m0 = im[i0];
                let r1 = re[i1] * CELT_FFT_TWIDDLES_RE[t1] - im[i1] * CELT_FFT_TWIDDLES_IM[t1];
                let m1 = re[i1] * CELT_FFT_TWIDDLES_IM[t1] + im[i1] * CELT_FFT_TWIDDLES_RE[t1];
                let r2 = re[i2] * CELT_FFT_TWIDDLES_RE[t2] - im[i2] * CELT_FFT_TWIDDLES_IM[t2];
                let m2 = re[i2] * CELT_FFT_TWIDDLES_IM[t2] + im[i2] * CELT_FFT_TWIDDLES_RE[t2];

                let tr = r1 + r2;
                let ti = m1 + m2;
                let dr = r1 - r2;
                let di = m1 - m2;

                re[i0] = r0 + tr;
                im[i0] = m0 + ti;
                re[i1] = r0 + c3 * tr - s3 * di;
                im[i1] = m0 + c3 * ti + s3 * dr;
                re[i2] = r0 + c3 * tr + s3 * di;
                im[i2] = m0 + c3 * ti - s3 * dr;
            }
            base += grp;
        }
        return;
    }

    // Radix 5 (innermost stage m == 1).
    let ya_r: f32 = 0.30901699437494745;
    let ya_i: f32 = -0.9510565162951535;
    let yb_r: f32 = -0.8090169943749475;
    let yb_i: f32 = -0.5877852522924731;
    while base < n {
        for k in m {
            let i0 = base + k;
            let i1 = i0 + m;
            let i2 = i1 + m;
            let i3 = i2 + m;
            let i4 = i3 + m;

            let r0 = re[i0];
            let m0 = im[i0];
            let r1 = re[i1];
            let m1 = im[i1];
            let r2 = re[i2];
            let m2 = im[i2];
            let r3 = re[i3];
            let m3 = im[i3];
            let r4 = re[i4];
            let m4 = im[i4];

            let s14r = r1 + r4;
            let s14i = m1 + m4;
            let d14r = r1 - r4;
            let d14i = m1 - m4;
            let s23r = r2 + r3;
            let s23i = m2 + m3;
            let d23r = r2 - r3;
            let d23i = m2 - m3;

            re[i0] = r0 + s14r + s23r;
            im[i0] = m0 + s14i + s23i;

            let a1r = r0 + ya_r * s14r + yb_r * s23r;
            let a1i = m0 + ya_r * s14i + yb_r * s23i;
            let b1r = ya_i * d14i + yb_i * d23i;
            let b1i = ya_i * d14r + yb_i * d23r;
            re[i1] = a1r - b1r;
            im[i1] = a1i + b1i;
            re[i4] = a1r + b1r;
            im[i4] = a1i - b1i;

            let a2r = r0 + yb_r * s14r + ya_r * s23r;
            let a2i = m0 + yb_r * s14i + ya_r * s23i;
            let b2r = yb_i * d14i - ya_i * d23i;
            let b2i = yb_i * d14r - ya_i * d23r;
            re[i2] = a2r - b2r;
            im[i2] = a2i + b2i;
            re[i3] = a2r + b2r;
            im[i3] = a2i - b2i;
        }
        base += grp;
    }
}

// Forward complex mixed-radix Kiss-FFT for CELT sizes `60, 120, 240, 480`.
fn celt_fft_forward(re: f32[:], im: f32[:], n: i64) {
    celt_fft_stage(re, im, n, 1, 5);
    celt_fft_stage(re, im, n, 5, 3);
    if n == 60 {
        celt_fft_stage(re, im, n, 15, 4);
    } else if n == 120 {
        celt_fft_stage(re, im, n, 15, 2);
        celt_fft_stage(re, im, n, 30, 4);
    } else if n == 240 {
        celt_fft_stage(re, im, n, 15, 4);
        celt_fft_stage(re, im, n, 60, 4);
    } else {
        celt_fft_stage(re, im, n, 15, 4);
        celt_fft_stage(re, im, n, 60, 2);
        celt_fft_stage(re, im, n, 120, 4);
    }
}

// RFC 6716 / libopus `clt_mdct_backward` with overlap-add window into `out[out_off .. out_off + n2 + CELT_OVERLAP]`.
fn celt_mdct_backward(
    in_spec: const f32[:],
    in_off:  i64,
    stride:  i64,
    n2:      i64,
    out:     f32[:],
    out_off: i64,
) {
    let n4 = n2 >> 1;
    let m2 = n4 >> 1;
    let n_full = n2 << 1;
    var tw_off: i64 = 0;
    if n2 == 960 {
        tw_off = 0;
    } else if n2 == 480 {
        tw_off = 960;
    } else if n2 == 240 {
        tw_off = 1440;
    } else {
        tw_off = 1680;
    }

    var re: f32[480] = [0.0; 480];
    var im: f32[480] = [0.0; 480];

    // Pre-rotate `(X[2j] + i*X[N2-1-2j]) * exp(-i*theta)` gathering via `CELT_FFT_BITREV*`.
    for i in n4 {
        var j: i64 = 0;
        if n4 == 480 {
            j = CELT_FFT_BITREV480[i];
        } else if n4 == 240 {
            j = CELT_FFT_BITREV240[i];
        } else if n4 == 120 {
            j = CELT_FFT_BITREV120[i];
        } else {
            j = CELT_FFT_BITREV60[i];
        }
        let xr = in_spec[in_off + (2 * j) * stride];
        let xi = in_spec[in_off + (n2 - 1 - 2 * j) * stride];
        let t0 = CELT_MDCT_TWIDDLES[tw_off + j];
        let t1 = CELT_MDCT_TWIDDLES[tw_off + n4 + j];
        re[i] = xr * t0 - xi * t1;
        im[i] = xr * t1 + xi * t0;
    }

    celt_fft_forward(re[..], im[..], n4);

    // Post-rotate and unfold exact 2*n2-sample IMDCT output `full_out[0 .. 2*n2]`.
    var full_out: f32[1920] = [0.0; 1920];
    let scale: f32 = 1.0;
    for r in n4 {
        let t0 = CELT_MDCT_TWIDDLES[tw_off + r];
        let t1 = CELT_MDCT_TWIDDLES[tw_off + n4 + r];
        let cr = (re[r] * t0 - im[r] * t1) * scale;
        let ci = (re[r] * t1 + im[r] * t0) * scale;
        if r < m2 {
            full_out[3 * n4 + 2 * r] = -cr;
            full_out[3 * n4 - 1 - 2 * r] = -cr;
            full_out[n4 - 1 - 2 * r] = -ci;
            full_out[n4 + 2 * r] = ci;
        } else {
            let idx = 2 * r - n4;
            full_out[idx] = cr;
            full_out[2 * n4 - 1 - idx] = -cr;
            full_out[5 * n4 - 1 - 2 * r] = ci;
            full_out[n4 + 2 * r] = ci;
        }
    }

    // Apply CELT 120-sample TDAC window centered in `full_out[pad_l .. pad_l + n2 + 120]`.
    let pad_l = (n2 - CELT_OVERLAP) >> 1;
    let _ = n_full;
    for i in CELT_OVERLAP {
        out[out_off + i] = full_out[pad_l + i] * CELT_WINDOW120[i];
    }
    for i in CELT_OVERLAP..n2 {
        out[out_off + i] = full_out[pad_l + i];
    }
    for i in CELT_OVERLAP {
        out[out_off + n2 + i] = full_out[pad_l + n2 + i] * CELT_WINDOW120[CELT_OVERLAP - 1 - i];
    }
}

// RFC 6716 Section 4.3.6 IIR comb postfilter operating in-place on `buf[x_off .. x_off + n]`
// (with `buf[0 .. x_off]` holding the previous postfiltered history).
fn celt_comb_filter_inplace(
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
    let p0: i64 = max(15, t0);
    let p1: i64 = max(15, t1);
    let g00 = g0 * CELT_POSTFILTER_TAPS[tapset0 * 3];
    let g01 = g0 * CELT_POSTFILTER_TAPS[tapset0 * 3 + 1];
    let g02 = g0 * CELT_POSTFILTER_TAPS[tapset0 * 3 + 2];
    let g10 = g1 * CELT_POSTFILTER_TAPS[tapset1 * 3];
    let g11 = g1 * CELT_POSTFILTER_TAPS[tapset1 * 3 + 1];
    let g12 = g1 * CELT_POSTFILTER_TAPS[tapset1 * 3 + 2];

    let ov = min(CELT_OVERLAP, n);
    for i in ov {
        let f = CELT_WINDOW120[i] * CELT_WINDOW120[i];
        let o0 = x_off + i - p0;
        let o1 = x_off + i - p1;
        let v0 = g00 * buf[o0] + g01 * (buf[o0 + 1] + buf[o0 - 1]) + g02 * (buf[o0 + 2] + buf[o0 - 2]);
        let v1 = g10 * buf[o1] + g11 * (buf[o1 + 1] + buf[o1 - 1]) + g12 * (buf[o1 + 2] + buf[o1 - 2]);
        buf[x_off + i] = buf[x_off + i] + (1.0 - f) * v0 + f * v1;
    }
    for i in ov..n {
        let o1 = x_off + i - p1;
        buf[x_off + i] = buf[x_off + i] + g10 * buf[o1] + g11 * (buf[o1 + 1] + buf[o1 - 1]) + g12 * (buf[o1 + 2] + buf[o1 - 2]);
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
) -> CodecError {
    guard frame_size == 120 || frame_size == 240 || frame_size == 480 || frame_size == 960 else {
        return CodecError.UnsupportedBlockSize;
    }
    guard (channels == 1 || channels == 2) && (coded_ch == 1 || coded_ch == 2) else {
        return CodecError.UnsupportedChannelLayout;
    }
    guard out_pcm.len >= frame_size * channels else { return CodecError.OutputBufferTooSmall; }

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
        for i in (frame_size * channels) {
            out_pcm[i] = 0.0;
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
        let width: i32 = ((CELT_EBANDS_48K[i + 1] - CELT_EBANDS_48K[i]) as i32) << lm;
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

    // PVQ spectral decoding.
    var x_buf:          f32[1920] = [0.0; 1920];
    var collapse_masks: u8[42]    = [0; 42];
    let _ = balance;
    st.rng = celt_quant_all_bands(
        start_band, end_band,
        x_buf[0..960], x_buf[960..1920], coded_ch == 2,
        collapse_masks[..], pulses[..], short_blocks, spread, dual_stereo, intensity,
        tf_res[..], (total_bits << CELT_BITRES) - anti_collapse_rsv, 0, ec, pkt, lm, coded_bands, st.rng,
    );

    var anti_collapse_on: i32 = 0;
    if anti_collapse_rsv > 0 {
        anti_collapse_on = ec.ec_dec_bits(pkt, 1) as! i32;
    }

    // Final energy bits.
    celt_unquant_energy_finalise(start_band, end_band, st.old_band_e[..], fine_quant[..], fine_priority[..], total_bits - ec.ec_tell(), ec, pkt, coded_ch);

    if anti_collapse_on != 0 {
        st.rng = celt_anti_collapse(
            x_buf[..], collapse_masks[..], lm, coded_ch, start_band, end_band,
            st.old_band_e[..], st.old_log_e[..], st.old_log_e2[..], pulses[..], st.rng,
        );
    }

    // Update energy history.
    for i in 42 {
        st.old_log_e2[i] = st.old_log_e[i];
        st.old_log_e[i] = max(-28.0, st.old_band_e[i]);
    }

    // Denormalise -> IMDCT + overlap-add -> Comb postfilter -> De-emphasis.
    var freq:   f32[960]  = [0.0; 960];
    var syn:    f32[2048] = [0.0; 2048];
    var pf_out: f32[960]  = [0.0; 960];

    for c in coded_ch {
        celt_denormalise_bands(
            x_buf[c * CELT_MAX_FRAME_SIZE..c * CELT_MAX_FRAME_SIZE + frame_size],
            freq[..],
            st.old_band_e[c * CELT_NB_EBANDS..c * CELT_NB_EBANDS + CELT_NB_EBANDS],
            start_band, end_band, m_blk, frame_size,
        );

        let ov_base = c * CELT_OVERLAP;
        for i in (frame_size + CELT_OVERLAP) {
            syn[i] = if i < CELT_OVERLAP { st.overlap_mem[ov_base + i] } else { 0.0 };
        }

        if short_blocks != 0 {
            let short_n = CELT_SHORT_MDCT_SIZE;
            for b in short_blocks {
                var sb_tmp: f32[240] = [0.0; 240];
                celt_mdct_backward(freq[..], b, short_blocks, short_n, sb_tmp[..], 0);
                for i in (short_n + CELT_OVERLAP) {
                    syn[b * short_n + i] += sb_tmp[i];
                }
            }
        } else {
            var lb_tmp: f32[1080] = [0.0; 1080];
            celt_mdct_backward(freq[..], 0, 1, frame_size, lb_tmp[..], 0);
            for i in (frame_size + CELT_OVERLAP) {
                syn[i] += lb_tmp[i];
            }
        }

        // Save new TDAC overlap tail.
        for i in CELT_OVERLAP {
            st.overlap_mem[ov_base + i] = syn[frame_size + i];
        }

        // IIR comb postfilter in-place using `postfilter_mem` history.
        let pf_base = c * CELT_POSTFILTER_HIST;
        var pf_work: f32[1984] = [0.0; 1984]; // 1024 hist + 960 cur
        for i in CELT_POSTFILTER_HIST {
            pf_work[i] = st.postfilter_mem[pf_base + i];
        }
        for i in frame_size {
            pf_work[CELT_POSTFILTER_HIST + i] = syn[i];
        }
        celt_comb_filter_inplace(
            pf_work[..], CELT_POSTFILTER_HIST,
            st.postfilter_period, st.postfilter_period, CELT_OVERLAP,
            st.postfilter_gain, st.postfilter_gain,
            st.postfilter_tapset, st.postfilter_tapset,
        );
        if frame_size > CELT_OVERLAP {
            celt_comb_filter_inplace(
                pf_work[..], CELT_POSTFILTER_HIST + CELT_OVERLAP,
                st.postfilter_period, pf_period, frame_size - CELT_OVERLAP,
                st.postfilter_gain, pf_gain,
                st.postfilter_tapset, pf_tapset,
            );
        }
        // Shift postfiltered history.
        for i in CELT_POSTFILTER_HIST {
            st.postfilter_mem[pf_base + i] = pf_work[frame_size + i];
        }

        // De-emphasis + scale to `[-1.0, 1.0]` and interleave into `out_pcm`.
        var mem = st.deemph_mem[c];
        for i in frame_size {
            let v = pf_work[CELT_POSTFILTER_HIST + i] + CELT_PREEMPH_COEF * mem;
            mem = v;
            let s = v * CELT_INV_SIG_SCALE;
            if channels == 1 {
                out_pcm[i] = s;
            } else if coded_ch == 1 {
                out_pcm[i * 2] = s;
                out_pcm[i * 2 + 1] = s;
            } else {
                out_pcm[i * 2 + c] = s;
            }
        }
        st.deemph_mem[c] = mem;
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

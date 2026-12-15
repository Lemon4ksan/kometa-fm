// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 6716 Section 4.2 Opus SILK decoder (NB 8 kHz, MB 12 kHz, WB/Hybrid 16 kHz).
// Supports 10/20/40/60 ms frames, mono & MS stereo, LTP+LPC synthesis, and 8/12/16->48 kHz resampling.
// Zero heap allocations, zero libm, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;
import .opus_ec;
import .opus_tables;
import .opus_silk_tables;

const SILK_MAX_ORDER:       i64 = 16;
const SILK_MAX_SUBFRAMES:   i64 = 4;
const SILK_MAX_FRAME_LEN:   i64 = 320; // 20 ms at 16 kHz
const SILK_OUT_HIST_LEN:    i64 = 640; // 320 history + 320 current
const SILK_LTP_ORDER:       i64 = 5;
const SILK_SHELL_BLOCK_LEN: i64 = 16;
const SILK_TYPE_INACTIVE:   i32 = 0;
const SILK_TYPE_UNVOICED:   i32 = 1;
const SILK_TYPE_VOICED:     i32 = 2;

// Frame conditional-coding mode per RFC 6716 Section 4.2.7 (`CODE_INDEPENDENTLY` / `CODE_INDEPENDENTLY_NO_LTP_SCALING` / `CODE_CONDITIONALLY`).
enum SilkCondCoding {
    Independent,
    IndependentNoLtpScale,
    Conditional,
}

// EC state shared by regular channel decode and LBRR side-info skip.
struct SilkEcState {
    last_gain_index:     i32     = 10,
    ec_prev_signal_type: i32     = 0,
    ec_prev_lag_index:   i32     = 100,
    prev_nlsf_q15:       i16[16] = [0; 16],
    first_frame:         bool    = true,
}

fn reset_silk_ec(e: SilkEcState&) {
    e.last_gain_index = 10;
    e.ec_prev_signal_type = 0;
    e.ec_prev_lag_index = 100;
    e.first_frame = true;
    for i in 16 {
        e.prev_nlsf_q15[i] = 0;
    }
}

// Per-channel SILK decoder state (one for mid/mono, one for side in stereo).
struct SilkChannelState {
    prev_gain_q16: i32         = 65536,
    lag_prev:      i32         = 100,
    ec_st:         SilkEcState = SilkEcState { .. },
    s_lpc_q14_buf: i32[16]     = [0; 16],
    out_buf:       f32[640]    = [0.0; 640],
    ltp_buf:       f32[640]    = [0.0; 640],
    // 2x HQ allpass resampler state (2 stages for 12->48, 3 stages for 8->48, 1+frac for 16->48).
    up2_s0:    f32[18] = [0.0; 18],
    up2_s1:    f32[18] = [0.0; 18],
    frac_hist: f32[16] = [0.0; 16],
    // Fixed 48 kHz alignment delay line matching libopus `silk_resampler` output timing.
    out_delay: f32[32] = [0.0; 32],
}

// Stateful zero-allocation RFC 6716 SILK decoder (mono & stereo).
struct OpusSilkState {
    ch:              SilkChannelState[2] = [SilkChannelState { .. }; 2],
    prev_pred_q13:   i32[2]              = [0; 2],
    prev_mid_hist:   f32[2]              = [0.0; 2],
    prev_side_hist:  f32                 = 0.0,
    last_fs_khz:     i64                 = 0,
    prev_coded_ch:   i64                 = 0,
    prev_mid_only:   bool                = false,
    prev_mode:       i32                 = -1,
    prev_redundancy: bool                = false,
}

fn reset_silk_channel(c: SilkChannelState&) {
    c.prev_gain_q16 = 65536;
    c.lag_prev = 100;
    reset_silk_ec(c.ec_st);
    for i in 16 {
        c.s_lpc_q14_buf[i] = 0;
        c.frac_hist[i] = 0.0;
    }
    for i in 640 {
        c.out_buf[i] = 0.0;
        c.ltp_buf[i] = 0.0;
    }
    for i in 18 {
        c.up2_s0[i] = 0.0;
        c.up2_s1[i] = 0.0;
    }
    for i in 32 {
        c.out_delay[i] = 0.0;
    }
}

// Resets all SILK channel, stereo predictor, and resampler states.
fn reset(st: OpusSilkState&) {
    reset_silk_channel(st.ch[0]);
    reset_silk_channel(st.ch[1]);
    st.prev_pred_q13[0] = 0;
    st.prev_pred_q13[1] = 0;
    st.prev_mid_hist[0] = 0.0;
    st.prev_mid_hist[1] = 0.0;
    st.prev_side_hist = 0.0;
    st.last_fs_khz = 0;
    st.prev_coded_ch = 0;
    st.prev_mid_only = false;
    st.prev_mode = -1;
    st.prev_redundancy = false;
}

// Converts log-domain SILK gain index (0..63) to linear `f32` gain (`2^(idx/16)`-based RFC 6716 formula).
inline fn silk_log2lin(in_log_q7: i32) -> f32 {
    // RFC 6716 Section 4.2.7.2: `gain = 2^(log_gain_q7 / 128)`.
    return opus_exp2_f32(in_log_q7 * (1.0 / 128.0));
}

// Stabilizes an ordered Q15 NLSF vector per RFC 6716 Section 4.2.7.5.4.
fn silk_nlsf_stabilize(nlsf: i16[:], delta_min: const i16[:], order: i64) {
    for _ in 20 {
        var min_diff: i32 = 32767;
        var idx:      i64 = 0;
        for i in (order + 1) {
            var diff: i32 = 0;
            if i == 0 {
                diff = (nlsf[0] as i32) - delta_min[0];
            } else if i == order {
                diff = 32768 - (nlsf[order - 1] as i32) - delta_min[order];
            } else {
                diff = (nlsf[i] as i32) - (nlsf[i - 1]) - delta_min[i];
            }
            if diff < min_diff {
                min_diff = diff;
                idx = i;
            }
        }
        if min_diff >= 0 {
            return;
        }
        if idx == 0 {
            nlsf[0] = delta_min[0];
        } else if idx == order {
            nlsf[order - 1] = (32768 - (delta_min[order] as i32)) as! i16;
        } else {
            var min_center: i32 = 0;
            for k in idx {
                min_center += delta_min[k];
            }
            min_center += (delta_min[idx] as i32) >> 1;

            var max_center: i32 = 32768;
            for k in (idx + 1)..(order + 1) {
                max_center -= delta_min[k];
            }
            max_center -= (delta_min[idx] as i32) >> 1;

            let mid = ((nlsf[idx - 1] as i32) + nlsf[idx] + 1) >> 1;
            let center = clamp(mid, min_center, max_center);
            nlsf[idx - 1] = (center - ((delta_min[idx] as i32) >> 1)) as! i16;
            nlsf[idx] = ((nlsf[idx - 1] as i32) + delta_min[idx]) as! i16;
        }
    }
    // Fallback monotonic clamp.
    for i in 1..order {
        let lo = (nlsf[i - 1] as i32) + delta_min[i];
        if nlsf[i] < lo {
            nlsf[i] = lo as! i16;
        }
    }
}

// Decodes a 2-stage NLSF vector (NB/MB order 10 or WB order 16) from the range coder.
fn silk_decode_nlsf(
    ec:       OpusRangeDec&,
    pkt:      const u8[:],
    sig_type: i32,
    is_wb:    bool,
    nlsf_out: i16[:],
) {
    guard nlsf_out.len >= 16 else { return; }
    let order:        i64 = if is_wb { 16 } else { 10 };
    let cb1_icdf_off: i64 = if sig_type == SILK_TYPE_VOICED { 32 } else { 0 };
    let raw_idx1 = if is_wb {
        ec.ec_dec_icdf(pkt, SILK_NLSF_CB1_WB_ICDF[cb1_icdf_off..cb1_icdf_off + 32], 8)
    } else {
        ec.ec_dec_icdf(pkt, SILK_NLSF_CB1_NB_MB_ICDF[cb1_icdf_off..cb1_icdf_off + 32], 8)
    };
    let idx1: i64 = raw_idx1 & 31;

    var res_q10:  i32[16] = [0; 16];
    var pred_sel: u8[16]  = [0; 16];
    let step_q16: i32 = if is_wb { SILK_NLSF_QUANT_STEP_WB_Q16 } else { SILK_NLSF_QUANT_STEP_NB_MB_Q16 };
    let half_ord = order >> 1;

    for i in order {
        let byte_idx = idx1 * half_ord + (i >> 1);
        let packed: u8  = if is_wb { SILK_NLSF_CB2_WB_SEL[byte_idx] } else { SILK_NLSF_CB2_NB_MB_SEL[byte_idx] };
        let nib:    i64 = if (i & 1) == 0 { packed & 0x0F } else { (packed >> 4) & 0x0F };
        let ec_ix:  i64 = (nib >> 1) & 7;
        pred_sel[i] = (nib & 1) as! u8;
        let icdf_off = ec_ix * 9;
        var q: i32 = 0;
        if is_wb {
            q = ec.ec_dec_icdf(pkt, SILK_NLSF_CB2_WB_ICDF[icdf_off..icdf_off + 9], 8) - 4;
        } else {
            q = ec.ec_dec_icdf(pkt, SILK_NLSF_CB2_NB_MB_ICDF[icdf_off..icdf_off + 9], 8) - 4;
        }
        if q == -4 {
            q -= ec.ec_dec_icdf(pkt, SILK_NLSF_EXT_ICDF[..], 8);
        } else if q == 4 {
            q += ec.ec_dec_icdf(pkt, SILK_NLSF_EXT_ICDF[..], 8);
        }
        // RFC 6716 Section 4.2.7.5.2 dead-zone offset (`0.1` in Q10 = 102) scaled by quant_step_size_Q16 before prediction.
        var q10 = q << 10;
        if q < 0 {
            q10 += 102;
        } else if q > 0 {
            q10 -= 102;
        }
        res_q10[i] = (((q10 as i64) * step_q16) >> 16) as! i32;
    }

    // Backward intra-frame prediction across NLSF dimensions (`silk_NLSF_residual_dequant` + `silk_NLSF_decode`).
    var pred_q10: i64 = 0;
    var i = order - 1;
    while i >= 0 {
        var w_q9:   i64 = 1;
        var cb_q8:  i32 = 0;
        var pred_c: i64 = 0;
        if is_wb {
            w_q9 = SILK_NLSF_CB1_WB_WGHT_Q9[idx1 * 16 + i];
            cb_q8 = SILK_NLSF_CB1_WB_Q8[idx1 * 16 + i];
            if i + 1 < order {
                let ps: i64 = pred_sel[i] & 1;
                pred_c = SILK_NLSF_PRED_WB_Q8[ps * 15 + i];
            }
        } else {
            w_q9 = SILK_NLSF_CB1_NB_MB_WGHT_Q9[idx1 * 10 + i];
            cb_q8 = SILK_NLSF_CB1_NB_MB_Q8[idx1 * 10 + i];
            if i + 1 < order {
                let ps: i64 = pred_sel[i] & 1;
                pred_c = SILK_NLSF_PRED_NB_MB_Q8[ps * 9 + i];
            }
        }
        let val_q10 = res_q10[i] + ((pred_q10 * pred_c) >> 8);
        pred_q10 = val_q10;
        let scaled = if w_q9 > 0 {
            ((val_q10 << 14) / w_q9) as! i32
        } else {
            0
        };
        let nlsf_v = clamp((cb_q8 << 7) + scaled, 0, 32767);
        nlsf_out[i] = nlsf_v as! i16;
        i -= 1;
    }

    if is_wb {
        silk_nlsf_stabilize(nlsf_out, SILK_NLSF_DELTA_MIN_WB_Q15[..], 16);
    } else {
        silk_nlsf_stabilize(nlsf_out, SILK_NLSF_DELTA_MIN_NB_MB_Q15[..], 10);
    }
}

inline fn silk_rshift_round64(a: i64, shift: i64) -> i64 {
    return (a + (1 << (shift - 1))) >> shift;
}

// Evaluates step-down Schur inverse prediction gain in Q12 LPC domain (`inv_gain >= 1e-4`).
fn silk_lpc_inv_pred_gain_q12(a_q12: const i32[:], order: i64) -> bool {
    var at: f64[16] = [0.0; 16];
    for i in order {
        at[i] = (-a_q12[i] as f64) * (1.0 / 4096.0);
    }
    var inv_g: f64 = 1.0;
    var k = order - 1;
    while k >= 0 {
        let rc = -at[k];
        if rc >= 1.0 || rc <= -1.0 {
            return false;
        }
        let rc2 = rc * rc;
        inv_g *= (1.0 - rc2);
        if inv_g <= 1.0e-4 {
            return false;
        }
        let mult = 1.0 / (1.0 - rc2);
        let half = (k + 1) >> 1;
        for j in half {
            let mirror = k - 1 - j;
            if j == mirror {
                at[j] = (at[j] + rc * at[j]) * mult;
            } else {
                let aj = at[j];
                let am = at[mirror];
                at[j] = (aj + rc * am) * mult;
                at[mirror] = (am + rc * aj) * mult;
            }
        }
        k -= 1;
    }
    return true;
}

// Converts stabilized Q15 NLSFs to RFC 6716 Section 4.2.7.5.5 fixed-point Q12 LPC coefficients (`-A_{k+1}` in float).
fn silk_nlsf2a(nlsf: const i16[:], order: i64, a_out: f32[:]) {
    guard (order == 10 || order == 16) && nlsf.len >= 16 && a_out.len >= 16 else { return; }
    let half = order >> 1;
    var cos_lsf_qa: i64[16] = [0; 16];
    for i in order {
        let idx:   i64 = if order == 16 { SILK_NLSF2A_ORDERING_16[i] & 15 } else { SILK_NLSF2A_ORDERING_10[i] & 15 };
        let f_q15: i64 = clamp(nlsf[idx] as i32, 0, 32767);
        let f_int: i64 = f_q15 >> 8;
        let f_frc: i64 = f_q15 - (f_int << 8);
        let c0:    i64 = SILK_LSF_COS_TAB_Q12[f_int];
        let delta: i64 = SILK_LSF_COS_TAB_Q12[f_int + 1] - c0;
        // `SILK_LSF_COS_TAB_Q12` stores `2*cos(w)` in Q12; convert to QA=16 (`1.0 == 1<<16`).
        cos_lsf_qa[i] = (c0 << 4) + silk_rshift_round64(delta * f_frc, 4);
    }

    var p: i64[9] = [0; 9];
    var q: i64[9] = [0; 9];
    p[0] = 65536;
    p[1] = -cos_lsf_qa[0];
    q[0] = 65536;
    q[1] = -cos_lsf_qa[1];
    for k in 1..half {
        let fp = cos_lsf_qa[2 * k];
        let fq = cos_lsf_qa[2 * k + 1];
        p[k + 1] = (p[k - 1] << 1) - silk_rshift_round64(fp * p[k], 16);
        q[k + 1] = (q[k - 1] << 1) - silk_rshift_round64(fq * q[k], 16);
        var n = k;
        while n >= 2 {
            p[n] += p[n - 2] - silk_rshift_round64(fp * p[n - 1], 16);
            q[n] += q[n - 2] - silk_rshift_round64(fq * q[n - 1], 16);
            n -= 1;
        }
        p[1] -= fp;
        q[1] -= fq;
    }

    var a32_qa1: i64[16] = [0; 16];
    for k in half {
        let p_tmp = p[k + 1] + p[k];
        let q_tmp = q[k + 1] - q[k];
        a32_qa1[k] = -q_tmp - p_tmp;
        a32_qa1[order - k - 1] = q_tmp - p_tmp;
    }

    // Overflow guard: shrink pole radius via bandwidth expansion until `maxabs <= 32767` in Q12 (`<= 32767 << 5` in QA1).
    for it in 10 {
        var maxabs: i64 = 0;
        for k in order {
            let v = if a32_qa1[k] < 0 { -a32_qa1[k] } else { a32_qa1[k] };
            if v > maxabs {
                maxabs = v;
            }
        }
        if maxabs <= (32767 << 5) {
            break;
        }
        let chirp_q16: i64 = 65536 - ((1 << it) * 66);
        var c_q16 = chirp_q16;
        for k in order {
            a32_qa1[k] = silk_rshift_round64(a32_qa1[k] * c_q16, 16);
            c_q16 = silk_rshift_round64(c_q16 * chirp_q16, 16);
        }
    }

    // Stability guard: ensure minimum prediction gain `inv_gain >= 1e-4` in quantized Q12 filter.
    var a_q12: i32[16] = [0; 16];
    for it in 16 {
        for k in order {
            a_q12[k] = clamp(silk_rshift_round64(a32_qa1[k], 5) as! i32, -32767, 32767);
        }
        if silk_lpc_inv_pred_gain_q12(a_q12[..], order) {
            break;
        }
        let chirp_q16: i64 = 65536 - ((2 << it) * 10);
        var c_q16 = chirp_q16;
        for k in order {
            a32_qa1[k] = silk_rshift_round64(a32_qa1[k] * c_q16, 16);
            c_q16 = silk_rshift_round64(c_q16 * chirp_q16, 16);
        }
    }

    for k in order {
        a_out[k] = a_q12[k] * (1.0 / 4096.0);
    }
}

// Decodes the left-half pulse count `lo` (`0..total`) using one 152-byte SILK shell-code table.
inline fn silk_shell_split_lo(ec: OpusRangeDec&, pkt: const u8[:], total: i32, tbl: const u8[152]&) -> i32 {
    if total <= 0 {
        return 0;
    }
    let off: i64 = min(SILK_SHELL_CODE_OFFSETS[min(total as i64, 16)] as i64, 151);
    return ec.ec_dec_icdf(pkt, tbl[off..], 8);
}

// Decodes one 16-sample SILK shell block in RFC 6716 Section 4.2.7.8.2 depth-first pre-order.
fn silk_decode_shell_block(ec: OpusRangeDec&, pkt: const u8[:], sum_pulses: i32, out: i32[:]) {
    guard out.len >= 16 else { return; }
    if sum_pulses <= 0 {
        for i in 16 {
            out[i] = 0;
        }
        return;
    }

    let p8_0 = silk_shell_split_lo(ec, pkt, sum_pulses, SILK_SHELL_CODE_TABLE3);
    let p8_1 = sum_pulses - p8_0;

    // Left half (samples 0..7), depth-first.
    let p4_0 = silk_shell_split_lo(ec, pkt, p8_0, SILK_SHELL_CODE_TABLE2);
    let p4_1 = p8_0 - p4_0;
    let p2_0 = silk_shell_split_lo(ec, pkt, p4_0, SILK_SHELL_CODE_TABLE1);
    let p2_1 = p4_0 - p2_0;
    let s0 = silk_shell_split_lo(ec, pkt, p2_0, SILK_SHELL_CODE_TABLE0);
    out[0] = s0;
    out[1] = p2_0 - s0;
    let s2 = silk_shell_split_lo(ec, pkt, p2_1, SILK_SHELL_CODE_TABLE0);
    out[2] = s2;
    out[3] = p2_1 - s2;

    let p2_2 = silk_shell_split_lo(ec, pkt, p4_1, SILK_SHELL_CODE_TABLE1);
    let p2_3 = p4_1 - p2_2;
    let s4 = silk_shell_split_lo(ec, pkt, p2_2, SILK_SHELL_CODE_TABLE0);
    out[4] = s4;
    out[5] = p2_2 - s4;
    let s6 = silk_shell_split_lo(ec, pkt, p2_3, SILK_SHELL_CODE_TABLE0);
    out[6] = s6;
    out[7] = p2_3 - s6;

    // Right half (samples 8..15), depth-first.
    let p4_2 = silk_shell_split_lo(ec, pkt, p8_1, SILK_SHELL_CODE_TABLE2);
    let p4_3 = p8_1 - p4_2;
    let p2_4 = silk_shell_split_lo(ec, pkt, p4_2, SILK_SHELL_CODE_TABLE1);
    let p2_5 = p4_2 - p2_4;
    let s8 = silk_shell_split_lo(ec, pkt, p2_4, SILK_SHELL_CODE_TABLE0);
    out[8] = s8;
    out[9] = p2_4 - s8;
    let s10 = silk_shell_split_lo(ec, pkt, p2_5, SILK_SHELL_CODE_TABLE0);
    out[10] = s10;
    out[11] = p2_5 - s10;

    let p2_6 = silk_shell_split_lo(ec, pkt, p4_3, SILK_SHELL_CODE_TABLE1);
    let p2_7 = p4_3 - p2_6;
    let s12 = silk_shell_split_lo(ec, pkt, p2_6, SILK_SHELL_CODE_TABLE0);
    out[12] = s12;
    out[13] = p2_6 - s12;
    let s14 = silk_shell_split_lo(ec, pkt, p2_7, SILK_SHELL_CODE_TABLE0);
    out[14] = s14;
    out[15] = p2_7 - s14;
}

// Decodes the SILK pulse excitation vector `pulses[0..frame_len]` (RFC 6716 Section 4.2.7.8).
fn silk_decode_pulses(
    ec:        OpusRangeDec&,
    pkt:       const u8[:],
    sig_type:  i32,
    q_offset:  i32,
    frame_len: i64,
    pulses:    i32[:],
) {
    let rate_off:   i64 = if sig_type == SILK_TYPE_VOICED { 9 } else { 0 };
    let rate_level: i64 = ec.ec_dec_icdf(pkt, SILK_RATE_LEVELS_ICDF[rate_off..rate_off + 9], 8);
    let n_blocks = (frame_len + SILK_SHELL_BLOCK_LEN - 1) / SILK_SHELL_BLOCK_LEN;

    var sum_pulses: i32[20] = [0; 20];
    var n_lshifts:  i32[20] = [0; 20];
    let ppb_off = rate_level * 18;
    for i in n_blocks {
        var sp = ec.ec_dec_icdf(pkt, SILK_PULSES_PER_BLOCK_ICDF[ppb_off..ppb_off + 18], 8);
        var ls: i32 = 0;
        while sp == 17 {
            ls += 1;
            let esc_off = if ls == 10 { 9 * 18 } else { 9 * 18 };
            sp = ec.ec_dec_icdf(pkt, SILK_PULSES_PER_BLOCK_ICDF[esc_off..esc_off + 18], 8);
            if ls == 10 {
                break;
            }
        }
        sum_pulses[i] = sp;
        n_lshifts[i] = ls;
    }

    for i in n_blocks {
        let base = i * SILK_SHELL_BLOCK_LEN;
        if sum_pulses[i] > 0 {
            silk_decode_shell_block(ec, pkt, sum_pulses[i], pulses[base..base + 16]);
        } else {
            for k in 16 {
                pulses[base + k] = 0;
            }
        }
    }

    for i in n_blocks {
        let ls = n_lshifts[i];
        if ls > 0 {
            let base = i * SILK_SHELL_BLOCK_LEN;
            for k in 16 {
                var abs_q = pulses[base + k];
                for _ in ls {
                    abs_q = (abs_q << 1) | ec.ec_dec_icdf(pkt, SILK_LSB_ICDF[..], 8);
                }
                pulses[base + k] = abs_q;
            }
        }
    }

    // Decode signs (RFC 6716 Section 4.2.7.8.4): ICDF index is `min(sum_pulses[blk] & 0x1F, 6)` per 16-sample block.
    let sign_base: i64 = (7 * (q_offset + (sig_type << 1)));
    for blk in n_blocks {
        var p_blk = sum_pulses[blk];
        if p_blk > 0 || n_lshifts[blk] > 0 {
            let icdf_idx = sign_base + min((p_blk & 0x1F) as i64, 6);
            let icdf_pair: u8[2] = [SILK_SIGN_ICDF[icdf_idx], 0];
            let base = blk * SILK_SHELL_BLOCK_LEN;
            for k in SILK_SHELL_BLOCK_LEN {
                let idx = base + k;
                if idx < frame_len {
                    let q = pulses[idx];
                    if q > 0 {
                        if ec.ec_dec_icdf(pkt, icdf_pair[..], 8) == 0 {
                            pulses[idx] = -q;
                        }
                    }
                }
            }
        }
    }
}

// 2x HQ allpass upsampler stage (`SILK_RESAMPLER_UP2_HQ_0/1`, exact RFC 6716 / libopus 3-section allpass).
fn silk_resampler_up2_hq(s0: f32[:], s1: f32[:], in_buf: const f32[:], n_in: i64, out_buf: f32[:]) {
    let a0: f32 = SILK_RESAMPLER_UP2_HQ_0[0] / 65536.0;
    let a1: f32 = SILK_RESAMPLER_UP2_HQ_0[1] / 65536.0;
    let a2: f32 = 1.0 + SILK_RESAMPLER_UP2_HQ_0[2] / 65536.0;
    let b0: f32 = SILK_RESAMPLER_UP2_HQ_1[0] / 65536.0;
    let b1: f32 = SILK_RESAMPLER_UP2_HQ_1[1] / 65536.0;
    let b2: f32 = 1.0 + SILK_RESAMPLER_UP2_HQ_1[2] / 65536.0;

    for i in n_in {
        let x = in_buf[i];
        // Branch 0 (even output sample): allpass section `Y = x - S; X = a*Y; out = S + X; S = x + X`.
        var y = x - s0[0];
        var t = y * a0;
        var v = s0[0] + t;
        s0[0] = x + t;

        y = v - s0[1];
        t = y * a1;
        var v2 = s0[1] + t;
        s0[1] = v + t;

        y = v2 - s0[2];
        t = y * a2;
        out_buf[2 * i] = s0[2] + t;
        s0[2] = v2 + t;

        // Branch 1 (odd output sample).
        y = x - s1[0];
        t = y * b0;
        v = s1[0] + t;
        s1[0] = x + t;

        y = v - s1[1];
        t = y * b1;
        v2 = s1[1] + t;
        s1[1] = v + t;

        y = v2 - s1[2];
        t = y * b2;
        out_buf[2 * i + 1] = s1[2] + t;
        s1[2] = v2 + t;
    }
}

const SILK_48K_ALIGN_DELAY: i64 = 29;

// Computes the 48 kHz resampler alignment delay (`0..32`) matching `libopus` across NB/MB/WB and mono/stereo.
inline fn silk_48k_align_delay(fs_khz: i64, coded_ch: i64) -> i64 {
    let base:   i64 = if fs_khz == 8 { 15 } else { SILK_48K_ALIGN_DELAY };
    let st_sub: i64 = if coded_ch == 2 { 2 * (48 / fs_khz) } else { 0 };
    return max(0, base - st_sub);
}

// Applies variable `delay_48k` (`0..32`) 48 kHz alignment delay in-place using `c.out_delay[0..32]` tail history.
fn silk_apply_48k_delay(c: SilkChannelState&, buf: f32[:], n: i64, delay_48k: i64) {
    guard n >= 32 && n <= buf.len else { return; }
    var tmp: f32[32] = [0.0; 32];
    for i in 32 {
        tmp[i] = buf[n - 32 + i];
    }
    if delay_48k > 0 && delay_48k <= 32 {
        var i = n - 1;
        while i >= delay_48k {
            buf[i] = buf[i - delay_48k];
            i -= 1;
        }
        let h_off = 32 - delay_48k;
        for j in delay_48k {
            buf[j] = c.out_delay[h_off + j];
        }
    }
    for i in 32 {
        c.out_delay[i] = tmp[i];
    }
}

const SILK_RESAMP_SCRATCH_LEN: i64 = 3216; // 640 (tmp1) + 1280 (tmp2) + 1296 (work)

// Upsamples SILK channel audio from `fs_khz` (8, 12, or 16 kHz) to 48 kHz (`n_in * (48 / fs_khz)` samples).
fn silk_resample_to_48k(
    c:        SilkChannelState&,
    fs_khz:   i64,
    coded_ch: i64,
    in_buf:   const f32[:],
    n_in:     i64,
    out_48k:  f32[:],
    scratch:  f32[:],
) {
    guard n_in > 0 && n_in <= 320 && in_buf.len >= n_in else { return; }
    guard scratch.len >= SILK_RESAMP_SCRATCH_LEN else { return; }
    let tmp1 = scratch[0..640];
    let tmp2 = scratch[640..1920];
    let work = scratch[1920..3216];
    let align_d = silk_48k_align_delay(fs_khz, coded_ch);

    if fs_khz == 12 {
        // 12 -> 24 -> 48 kHz (exact 4x via 2 HQ 2x stages).
        guard out_48k.len >= n_in * 4 else { return; }
        silk_resampler_up2_hq(c.up2_s0[0..3], c.up2_s1[0..3], in_buf, n_in, tmp1);
        silk_resampler_up2_hq(c.up2_s0[3..6], c.up2_s1[3..6], tmp1, n_in * 2, out_48k);
        silk_apply_48k_delay(c, out_48k, n_in * 4, align_d);
        return;
    }

    // For 8 kHz (6x = 2x -> 16 kHz -> 3x -> 48 kHz) or 16 kHz (3x -> 48 kHz):
    // First bring 8 kHz up to 16 kHz via one 2x HQ stage, then 3x polyphase interpolation (16 -> 48 kHz).
    var src16_len = n_in;
    if fs_khz == 8 {
        silk_resampler_up2_hq(c.up2_s0[0..3], c.up2_s1[0..3], in_buf, n_in, tmp1);
        src16_len = n_in * 2;
    } else {
        for i in n_in {
            tmp1[i] = in_buf[i];
        }
    }
    guard src16_len <= 320 && out_48k.len >= src16_len * 3 else { return; }

    // 16 -> 32 kHz (2x HQ), then linear/cubic 32 -> 48 kHz (ratio 2/3) using `SILK_RESAMPLER_FRAC_FIR_12`.
    silk_resampler_up2_hq(c.up2_s0[3..6], c.up2_s1[3..6], tmp1, src16_len, tmp2);
    let n32 = src16_len * 2;

    // 32 -> 48 kHz: every 2 input samples produce 3 output samples via 4-point Catmull-Rom cubic interpolation.
    for i in 4 {
        work[i] = c.frac_hist[i];
    }
    for i in n32 {
        work[4 + i] = tmp2[i];
    }
    for i in 4 {
        c.frac_hist[i] = work[n32 + i];
    }

    let n48 = (n32 * 3) >> 1;
    for k in n48 {
        let num = k * 2;
        let ip = num / 3;
        let rem = num - ip * 3;
        let p0 = work[ip];
        let p1 = work[ip + 1];
        let p2 = work[ip + 2];
        let p3 = work[ip + 3];
        if rem == 0 {
            out_48k[k] = p1;
        } else {
            let t: f32 = if rem == 1 { 0.33333334 } else { 0.6666667 };
            let t2 = t * t;
            let t3 = t2 * t;
            let c0 = -0.5 * p0 + 1.5 * p1 - 1.5 * p2 + 0.5 * p3;
            let c1 = p0 - 2.5 * p1 + 2.0 * p2 - 0.5 * p3;
            let c2 = -0.5 * p0 + 0.5 * p2;
            out_48k[k] = ((c0 * t + c1) * t + c2) * t + p1;
        }
    }
    silk_apply_48k_delay(c, out_48k, n48, align_d);
}

// Decodes SILK side-info and pulse indices into `ec_st`, `out_*`, and `pulses`.
// Returns `(sig_type, q_offset, interp_q2, ltp_scale)`.
fn silk_decode_channel_indices(
    ec_st:      SilkEcState&,
    ec:         OpusRangeDec&,
    pkt:        const u8[:],
    fs_khz:     i64,
    nb_subfr:   i64,
    vad_flag:   i32,
    cond:       SilkCondCoding,
    gains:      f32[:],
    cur_nlsf:   i16[:],
    prev_nlsf:  i16[:],
    pitch_lags: i32[:],
    ltp_coef:   f32[:],
    pulses:     i32[:],
) -> i32, i32, i32, f32, u32 {
    let is_wb = fs_khz == 16;
    let lpc_order: i64 = if is_wb { 16 } else { 10 };
    let subfr_len: i64 = fs_khz * 5;
    let frame_len: i64 = subfr_len * nb_subfr;
    let is_cond = cond == SilkCondCoding.Conditional;

    // 1. Signal type & quantization offset.
    var sig_type: i32 = SILK_TYPE_INACTIVE;
    var q_offset: i32 = 0;
    if vad_flag != 0 {
        let sym = ec.ec_dec_icdf(pkt, SILK_TYPE_OFFSET_VAD_ICDF[..], 8);
        sig_type = (sym >> 1) + 1;
        q_offset = sym & 1;
    } else {
        sig_type = SILK_TYPE_INACTIVE;
        q_offset = ec.ec_dec_icdf(pkt, SILK_TYPE_OFFSET_NO_VAD_ICDF[..], 8);
    }

    // 2. Subframe gains (RFC 6716 Section 4.2.7.2 log-domain Q7 -> linear).
    var gain_idx = ec_st.last_gain_index;
    for sf in nb_subfr {
        if sf == 0 && !is_cond {
            let msb_off: i64 = (sig_type as i64) * 8;
            let msb = ec.ec_dec_icdf(pkt, SILK_GAIN_ICDF[msb_off..msb_off + 8], 8);
            let lsb = ec.ec_dec_icdf(pkt, SILK_UNIFORM8_ICDF[..], 8);
            let raw_idx = (msb << 3) | lsb;
            gain_idx = max(raw_idx, gain_idx - 16);
        } else {
            let delta = ec.ec_dec_icdf(pkt, SILK_DELTA_GAIN_ICDF[..], 8);
            gain_idx = max(2 * delta - 16, gain_idx + delta - 4);
        }
        gain_idx = clamp(gain_idx, 0, 63);
        let log_q7: i32 = ((gain_idx * 1835) / 63) + 42;
        gains[sf] = silk_log2lin(log_q7) * (1.0 / 32768.0);
    }
    ec_st.last_gain_index = gain_idx;

    // 3. NLSF & interpolation factor.
    for i in lpc_order {
        prev_nlsf[i] = ec_st.prev_nlsf_q15[i];
    }
    silk_decode_nlsf(ec, pkt, sig_type, is_wb, cur_nlsf);
    var interp_q2: i32 = 4;
    if nb_subfr == 4 {
        interp_q2 = ec.ec_dec_icdf(pkt, SILK_NLSF_INTERP_FACTOR_ICDF[..], 8);
    }
    if ec_st.first_frame {
        interp_q2 = 4;
    }
    for i in lpc_order {
        ec_st.prev_nlsf_q15[i] = cur_nlsf[i];
    }
    ec_st.first_frame = false;

    // 4. Pitch lags & 5-tap LTP filter (for voiced frames).
    var ltp_scale_idx: i64 = 0;
    if sig_type == SILK_TYPE_VOICED {
        var lag_idx: i32 = 0;
        let decode_abs = !is_cond || ec_st.ec_prev_signal_type != SILK_TYPE_VOICED;
        if !decode_abs {
            let delta = ec.ec_dec_icdf(pkt, SILK_PITCH_DELTA_ICDF[..], 8);
            if delta == 0 {
                let hi = ec.ec_dec_icdf(pkt, SILK_PITCH_LAG_ICDF[..], 8);
                let lo = if fs_khz == 8 {
                    ec.ec_dec_icdf(pkt, SILK_UNIFORM4_ICDF[..], 8)
                } else if fs_khz == 12 {
                    ec.ec_dec_icdf(pkt, SILK_UNIFORM6_ICDF[..], 8)
                } else {
                    ec.ec_dec_icdf(pkt, SILK_UNIFORM8_ICDF[..], 8)
                };
                let scale: i32 = (fs_khz >> 1) as! i32;
                lag_idx = hi * scale + lo;
            } else {
                lag_idx = ec_st.ec_prev_lag_index + delta - 9;
            }
        } else {
            let hi = ec.ec_dec_icdf(pkt, SILK_PITCH_LAG_ICDF[..], 8);
            let lo = if fs_khz == 8 {
                ec.ec_dec_icdf(pkt, SILK_UNIFORM4_ICDF[..], 8)
            } else if fs_khz == 12 {
                ec.ec_dec_icdf(pkt, SILK_UNIFORM6_ICDF[..], 8)
            } else {
                ec.ec_dec_icdf(pkt, SILK_UNIFORM8_ICDF[..], 8)
            };
            let scale: i32 = (fs_khz >> 1) as! i32;
            lag_idx = hi * scale + lo;
        }
        let min_lag: i32 = (fs_khz * 2) as! i32;
        let max_lag: i32 = (fs_khz * 18) as! i32;
        let base_lag = clamp(min_lag + lag_idx, min_lag, max_lag);
        ec_st.ec_prev_lag_index = lag_idx;

        var contour: i64 = 0;
        if fs_khz == 8 {
            if nb_subfr == 2 {
                contour = ec.ec_dec_icdf(pkt, SILK_PITCH_CONTOUR_10MS_NB_ICDF[..], 8);
                for sf in 2 {
                    pitch_lags[sf] = clamp(base_lag + (SILK_CB_LAGS_STAGE2_10MS[sf * 3 + contour]), min_lag, max_lag);
                }
            } else {
                contour = ec.ec_dec_icdf(pkt, SILK_PITCH_CONTOUR_NB_ICDF[..], 8);
                for sf in 4 {
                    pitch_lags[sf] = clamp(base_lag + (SILK_CB_LAGS_STAGE2[sf * 11 + contour]), min_lag, max_lag);
                }
            }
        } else {
            if nb_subfr == 2 {
                contour = ec.ec_dec_icdf(pkt, SILK_PITCH_CONTOUR_10MS_ICDF[..], 8);
                for sf in 2 {
                    pitch_lags[sf] = clamp(base_lag + (SILK_CB_LAGS_STAGE3_10MS[sf * 12 + contour]), min_lag, max_lag);
                }
            } else {
                contour = ec.ec_dec_icdf(pkt, SILK_PITCH_CONTOUR_ICDF[..], 8);
                for sf in 4 {
                    pitch_lags[sf] = clamp(base_lag + (SILK_CB_LAGS_STAGE3[sf * 34 + contour]), min_lag, max_lag);
                }
            }
        }

        let per_idx = ec.ec_dec_icdf(pkt, SILK_LTP_PER_INDEX_ICDF[..], 8);
        for sf in nb_subfr {
            var vq_i: i64 = 0;
            if per_idx == 0 {
                vq_i = ec.ec_dec_icdf(pkt, SILK_LTP_GAIN_ICDF_0[..], 8);
                for t in 5 {
                    ltp_coef[sf * 5 + t] = (SILK_LTP_VQ_0[vq_i * 5 + t]) * (1.0 / 128.0);
                }
            } else if per_idx == 1 {
                vq_i = ec.ec_dec_icdf(pkt, SILK_LTP_GAIN_ICDF_1[..], 8);
                for t in 5 {
                    ltp_coef[sf * 5 + t] = (SILK_LTP_VQ_1[vq_i * 5 + t]) * (1.0 / 128.0);
                }
            } else {
                vq_i = ec.ec_dec_icdf(pkt, SILK_LTP_GAIN_ICDF_2[..], 8);
                for t in 5 {
                    ltp_coef[sf * 5 + t] = (SILK_LTP_VQ_2[vq_i * 5 + t]) * (1.0 / 128.0);
                }
            }
        }

        if cond == SilkCondCoding.Independent {
            ltp_scale_idx = ec.ec_dec_icdf(pkt, SILK_LTP_SCALE_ICDF[..], 8);
        }
    }
    let ltp_scale: f32 = (SILK_LTP_SCALES_Q14[clamp(ltp_scale_idx, 0, 2)]) * (1.0 / 16384.0);
    ec_st.ec_prev_signal_type = sig_type;

    // 5. Seed + shell/pulse excitation decoding.
    let seed: u32 = ec.ec_dec_icdf(pkt, SILK_UNIFORM4_ICDF[..], 8) as! u32;
    silk_decode_pulses(ec, pkt, sig_type, q_offset, frame_len, pulses);
    return sig_type, q_offset, interp_q2, ltp_scale, seed;
}

// Decodes one 10 ms or 20 ms SILK sub-frame for channel `c` into `out_native[0..frame_len]`.
fn silk_decode_channel_frame(
    c:          SilkChannelState&,
    ec:         OpusRangeDec&,
    pkt:        const u8[:],
    fs_khz:     i64,
    nb_subfr:   i64,
    vad_flag:   i32,
    cond:       SilkCondCoding,
    out_native: f32[:],
) {
    let is_wb = fs_khz == 16;
    let lpc_order: i64 = if is_wb { 16 } else { 10 };
    let subfr_len: i64 = fs_khz * 5;
    let frame_len: i64 = subfr_len * nb_subfr;

    var gains:      f32[4]   = [0.0; 4];
    var cur_nlsf:   i16[16]  = [0; 16];
    var prev_nlsf:  i16[16]  = [0; 16];
    var pitch_lags: i32[4]   = [0; 4];
    var ltp_coef:   f32[20]  = [0.0; 20];
    var pulses:     i32[320] = [0; 320];

    let sig_type, q_offset, interp_q2, ltp_scale, seed_init = silk_decode_channel_indices(
        c.ec_st, ec, pkt, fs_khz, nb_subfr, vad_flag, cond,
        gains[..], cur_nlsf[..], prev_nlsf[..], pitch_lags[..], ltp_coef[..], pulses[..],
    );
    var seed: u32 = seed_init;

    var lpc_cur: f32[16] = [0.0; 16];
    var lpc_int: f32[16] = [0.0; 16];
    silk_nlsf2a(cur_nlsf[..], lpc_order, lpc_cur[..]);
    if interp_q2 < 4 {
        var mid_nlsf: i16[16] = [0; 16];
        for i in lpc_order {
            let p = prev_nlsf[i] as i32;
            let n = cur_nlsf[i] as i32;
            mid_nlsf[i] = (p + (((n - p) * interp_q2) >> 2)) as! i16;
        }
        silk_nlsf2a(mid_nlsf[..], lpc_order, lpc_int[..]);
    } else {
        for i in lpc_order {
            lpc_int[i] = lpc_cur[i];
        }
    }

    // 6. Excitation reconstruction + LTP + LPC synthesis into `c.out_buf`.
    let q_off_f: f32 = (SILK_QUANT_OFFSETS_Q10[(sig_type >> 1) * 2 + q_offset]) * (1.0 / 1024.0);
    // Shift history in `c.out_buf` and `c.ltp_buf` left by `frame_len`.
    let hist_keep = SILK_OUT_HIST_LEN - frame_len;
    for i in hist_keep {
        c.out_buf[i] = c.out_buf[frame_len + i];
        c.ltp_buf[i] = c.ltp_buf[frame_len + i];
    }

    var exc: f32[320] = [0.0; 320];

    for sf in nb_subfr {
        let sf_off = sf * subfr_len;
        let g = gains[sf];
        let use_int = sf < 2;

        // RFC 6716 Section 4.2.7.9.2 (`silk/decode_core.c`): rewhiten `c.ltp_buf` from `c.out_buf`
        // at subframe 0 (scaled by `LTP_scale` per `SILK_LTP_SCALES_Q14`) and at subframe 2 when NLSFs interpolate.
        if sig_type == SILK_TYPE_VOICED && (sf == 0 || (sf == 2 && interp_q2 < 4)) {
            let end_rw = hist_keep + sf_off;
            let start_rw = max(lpc_order, end_rw - pitch_lags[sf] - 4);
            let rw_scale: f32 = if sf == 0 { ltp_scale } else { 1.0 };
            for n in start_rw..end_rw {
                var w = c.out_buf[n];
                for k in lpc_order {
                    let a = if use_int { lpc_int[k] } else { lpc_cur[k] };
                    w -= a * c.out_buf[n - 1 - k];
                }
                c.ltp_buf[n] = w * rw_scale;
            }
        }

        for i in subfr_len {
            let p = pulses[sf_off + i];
            var e_val: f32 = p;
            if p > 0 {
                e_val -= 0.078125;
            } else if p < 0 {
                e_val += 0.078125;
            }
            e_val += q_off_f;
            seed = seed * 196314165 + 907633515;
            if (seed & 0x80000000) != 0 {
                e_val = -e_val;
            }
            seed += (p as! u32);
            exc[sf_off + i] = e_val;
        }

        // Apply LTP + LPC synthesis for this subframe.
        for i in subfr_len {
            let pos = hist_keep + sf_off + i;
            var res = exc[sf_off + i] * g;
            if sig_type == SILK_TYPE_VOICED {
                let lag: i64 = pitch_lags[sf];
                var ltp_sum: f32 = 0.0;
                for t in 5 {
                    let src_i = pos - lag + 2 - t;
                    if src_i >= 0 && src_i < SILK_OUT_HIST_LEN {
                        ltp_sum += c.ltp_buf[src_i] * ltp_coef[sf * 5 + t];
                    }
                }
                res += ltp_sum;
            }
            c.ltp_buf[pos] = res;

            var lpc_sum: f32 = res;
            for k in lpc_order {
                let a = if use_int { lpc_int[k] } else { lpc_cur[k] };
                lpc_sum += a * c.out_buf[pos - 1 - k];
            }
            c.out_buf[pos] = clamp(lpc_sum, -2.0, 2.0);
            out_native[sf_off + i] = c.out_buf[pos];
        }
    }
}

fn silk_decode_ms_weights(
    ec:       OpusRangeDec&,
    pkt:      const u8[:],
    side_vad: i32,
    pred_q13: i32[:],
) -> i32 {
    guard pred_q13.len >= 2 else { return 0; }
    let joint = ec.ec_dec_icdf(pkt, SILK_STEREO_PRED_JOINT_ICDF[..], 8);
    var n0 = 3 * (joint / 5) + ec.ec_dec_icdf(pkt, SILK_UNIFORM3_ICDF[..], 8);
    let f0 = ec.ec_dec_icdf(pkt, SILK_UNIFORM5_ICDF[..], 8);
    var n1 = 3 * (joint % 5) + ec.ec_dec_icdf(pkt, SILK_UNIFORM3_ICDF[..], 8);
    let f1 = ec.ec_dec_icdf(pkt, SILK_UNIFORM5_ICDF[..], 8);
    n0 = clamp(n0, 0, 14);
    n1 = clamp(n1, 0, 14);
    let p0_lo: i32 = SILK_STEREO_PRED_QUANT_Q13[n0];
    let p0_hi: i32 = SILK_STEREO_PRED_QUANT_Q13[n0 + 1];
    let p1_lo: i32 = SILK_STEREO_PRED_QUANT_Q13[n1];
    let p1_hi: i32 = SILK_STEREO_PRED_QUANT_Q13[n1 + 1];
    pred_q13[0] = p0_lo + ((p0_hi - p0_lo) * (2 * f0 + 1)) / 10;
    pred_q13[1] = p1_lo + ((p1_hi - p1_lo) * (2 * f1 + 1)) / 10;
    pred_q13[0] -= pred_q13[1];
    return if side_vad == 0 {
        ec.ec_dec_icdf(pkt, SILK_STEREO_ONLY_CODE_MID_ICDF[..], 8)
    } else {
        0
    };
}

fn silk_finish_subframe(
    st:           OpusSilkState&,
    mid_nat:      f32[:],
    side_nat:     f32[:],
    fs_khz:       i64,
    native_len:   i64,
    coded_ch:     i64,
    channels:     i64,
    mid_only:     i32,
    pred_q13:     const i32[:],
    pcm48_l:      f32[:],
    pcm48_r:      f32[:],
    out_48k_pcm:  f32[:],
    dst_off:      i64,
    out48_per_fr: i64,
    scratch:      f32[:],
) -> CodecError {
    if coded_ch == 2 {
        let p0_old: f32 = st.prev_pred_q13[0] * (1.0 / 8192.0);
        let p1_old: f32 = st.prev_pred_q13[1] * (1.0 / 8192.0);
        let p0_cur: f32 = pred_q13[0] * (1.0 / 8192.0);
        let p1_cur: f32 = pred_q13[1] * (1.0 / 8192.0);
        let trans_n = min(fs_khz * 8, native_len);
        let inv_trans: f32 = if trans_n > 0 { 1.0 / trans_n } else { 1.0 };
        var m_m2 = st.prev_mid_hist[0];
        var m_m1 = st.prev_mid_hist[1];
        var s_m1 = st.prev_side_hist;
        for i in native_len {
            let m0 = mid_nat[i];
            let s0 = side_nat[i];
            let w: f32 = if i < trans_n { i * inv_trans } else { 1.0 };
            let p0 = p0_old + (p0_cur - p0_old) * w;
            let p1 = p1_old + (p1_cur - p1_old) * w;
            let pred = p0 * m_m1 + p1 * (0.25 * (m_m2 + 2.0 * m_m1 + m0));
            let s = s_m1 + pred;
            mid_nat[i] = clamp(m_m1 + s, -1.0, 1.0);
            side_nat[i] = clamp(m_m1 - s, -1.0, 1.0);
            m_m2 = m_m1;
            m_m1 = m0;
            s_m1 = s0;
        }
        st.prev_mid_hist[0] = m_m2;
        st.prev_mid_hist[1] = m_m1;
        st.prev_side_hist = s_m1;
        st.prev_pred_q13[0] = pred_q13[0];
        st.prev_pred_q13[1] = pred_q13[1];
        st.prev_mid_only = mid_only != 0;
    }
    st.prev_coded_ch = coded_ch;

    silk_resample_to_48k(st.ch[0], fs_khz, coded_ch, mid_nat[..], native_len, pcm48_l[..], scratch);
    guard pcm48_l.len >= out48_per_fr && pcm48_r.len >= out48_per_fr else {
        return CodecError.OutputBufferTooSmall;
    }
    if coded_ch == 2 {
        silk_resample_to_48k(st.ch[1], fs_khz, coded_ch, side_nat[..], native_len, pcm48_r[..], scratch);
    }

    if channels == 1 {
        guard dst_off >= 0 && dst_off + out48_per_fr <= out_48k_pcm.len else {
            return CodecError.OutputBufferTooSmall;
        }
        let out_s = out_48k_pcm[dst_off..dst_off + out48_per_fr];
        if coded_ch == 2 {
            for i in out48_per_fr {
                out_s[i] = 0.5 * (pcm48_l[i] + pcm48_r[i]);
            }
        } else {
            for i in out48_per_fr {
                out_s[i] = pcm48_l[i];
            }
        }
    } else {
        let d0 = dst_off * 2;
        let d1 = (dst_off + out48_per_fr) * 2;
        guard d0 >= 0 && d1 <= out_48k_pcm.len else { return CodecError.OutputBufferTooSmall; }
        let out_s = out_48k_pcm[d0..d1];
        if coded_ch == 1 {
            for i in out48_per_fr {
                let s = pcm48_l[i];
                out_s[i * 2] = s;
                out_s[i * 2 + 1] = s;
            }
        } else {
            for i in out48_per_fr {
                out_s[i * 2] = pcm48_l[i];
                out_s[i * 2 + 1] = pcm48_r[i];
            }
        }
    }
    return CodecError.None;
}

fn silk_read_header_flags(
    ec:            OpusRangeDec&,
    pkt:           const u8[:],
    n_silk_frames: i64,
    coded_ch:      i64,
    vad_flags:     i32[:],
    lbrr_flags:    i32[:],
    lbrr_present:  i32[:],
) -> bool {
    for ch in coded_ch {
        let base = ch * 3;
        guard base >= 0 && base + n_silk_frames <= 6 else { return false; }
        for f in n_silk_frames {
            vad_flags[base + f] = ec.ec_dec_bit_logp(pkt, 1);
        }
        lbrr_flags[ch] = ec.ec_dec_bit_logp(pkt, 1);
    }
    for ch in coded_ch {
        if lbrr_flags[ch] != 0 {
            let base = ch * 3;
            guard base >= 0 && base + n_silk_frames <= 6 else { return false; }
            if n_silk_frames == 1 {
                lbrr_present[base] = 1;
            } else {
                let mask = if n_silk_frames == 2 {
                    ec.ec_dec_icdf(pkt, SILK_LBRR_FLAGS_2_ICDF[..], 8) + 1
                } else {
                    ec.ec_dec_icdf(pkt, SILK_LBRR_FLAGS_3_ICDF[..], 8) + 1
                };
                for f in n_silk_frames {
                    lbrr_present[base + f] = (mask >> f) & 1;
                }
            }
        }
    }
    return true;
}

// Public RFC 6716 Section 4.2 SILK frame decoder matching the contract required by `codec/opus.goose`.
fn silk_decode_frame(
    st:          OpusSilkState&,
    ec:          OpusRangeDec&,
    pkt:         const u8[:],
    fs_khz:      i64,
    frame_ms:    i64,
    channels:    i64,
    coded_ch:    i64,
    out_48k_pcm: f32[:],
    scratch:     f32[:],
) -> CodecError {
    guard scratch.len >= SILK_RESAMP_SCRATCH_LEN else { return CodecError.OutputBufferTooSmall; }
    guard fs_khz == 8 || fs_khz == 12 || fs_khz == 16 else { return CodecError.UnsupportedSampleRate; }
    guard frame_ms == 10 || frame_ms == 20 || frame_ms == 40 || frame_ms == 60 else {
        return CodecError.UnsupportedBlockSize;
    }
    guard (channels == 1 || channels == 2) && (coded_ch == 1 || coded_ch == 2) else {
        return CodecError.UnsupportedChannelLayout;
    }
    let out_frames = frame_ms * 48;
    guard out_48k_pcm.len >= out_frames * channels else { return CodecError.OutputBufferTooSmall; }

    if st.last_fs_khz != fs_khz {
        st.reset();
        st.last_fs_khz = fs_khz;
    }

    let n_silk_frames: i64 = if frame_ms <= 20 { 1 } else { frame_ms / 20 };
    let nb_subfr:      i64 = if frame_ms == 10 { 2 } else { 4 };
    let native_len:    i64 = fs_khz * (if frame_ms == 10 { 10 } else { 20 });
    let out48_per_fr:  i64 = (if frame_ms == 10 { 10 } else { 20 }) * 48;
    guard n_silk_frames >= 1 && n_silk_frames <= 3 && native_len > 0 && native_len <= 320 && out48_per_fr > 0 && out48_per_fr <= 960 else {
        return CodecError.UnsupportedBlockSize;
    }
    guard n_silk_frames * out48_per_fr * channels <= out_48k_pcm.len else {
        return CodecError.OutputBufferTooSmall;
    }

    // 1. Read per-channel VAD flags and LBRR flags (RFC 6716 Sections 4.2.3 & 4.2.4).
    var vad_flags:    i32[6] = [0; 6];
    var lbrr_flags:   i32[2] = [0; 2];
    var lbrr_present: i32[6] = [0; 6];
    guard silk_read_header_flags(ec, pkt, n_silk_frames, coded_ch, vad_flags[..], lbrr_flags[..], lbrr_present[..]) else {
        return CodecError.CorruptedBitstream;
    }

    // Skip embedded LBRR frames in range coder before decoding regular frames (RFC 6716 Section 4.2.4).
    if lbrr_flags[0] != 0 || (coded_ch == 2 && lbrr_flags[1] != 0) {
        var lbrr_ec:    SilkEcState[2] = [SilkEcState { .. }; 2];
        var d_gains:    f32[4]         = [0.0; 4];
        var d_cur_nlsf: i16[16]        = [0; 16];
        var d_prv_nlsf: i16[16]        = [0; 16];
        var d_lags:     i32[4]         = [0; 4];
        var d_ltp:      f32[20]        = [0.0; 20];
        var d_pulses:   i32[320]       = [0; 320];
        for f in n_silk_frames {
            guard f >= 0 && f + 3 < 6 else { break; }
            let has_m = lbrr_present[f] != 0;
            let has_s = coded_ch == 2 && lbrr_present[3 + f] != 0;
            if coded_ch == 2 && has_m {
                let joint = ec.ec_dec_icdf(pkt, SILK_STEREO_PRED_JOINT_ICDF[..], 8);
                let _ = ec.ec_dec_icdf(pkt, SILK_UNIFORM3_ICDF[..], 8);
                let _ = ec.ec_dec_icdf(pkt, SILK_UNIFORM5_ICDF[..], 8);
                let _ = ec.ec_dec_icdf(pkt, SILK_UNIFORM3_ICDF[..], 8);
                let _ = ec.ec_dec_icdf(pkt, SILK_UNIFORM5_ICDF[..], 8);
                let _ = joint;
                if !has_s {
                    let _ = ec.ec_dec_icdf(pkt, SILK_STEREO_ONLY_CODE_MID_ICDF[..], 8);
                }
            }
            for ch in coded_ch {
                let base = ch * 3;
                guard base >= 0 && base + f < 6 else { break; }
                if lbrr_present[base + f] != 0 {
                    let prev_has = f > 0 && lbrr_present[base + f - 1] != 0;
                    let lbrr_cond = if prev_has { SilkCondCoding.Conditional } else { SilkCondCoding.Independent };
                    let _, _, _, _, _ = silk_decode_channel_indices(
                        lbrr_ec[ch], ec, pkt, fs_khz, nb_subfr, 1, lbrr_cond,
                        d_gains[..], d_cur_nlsf[..], d_prv_nlsf[..], d_lags[..], d_ltp[..], d_pulses[..],
                    );
                }
            }
        }
    }

    // 2. Decode each 10/20 ms SILK frame and resample to 48 kHz.
    var mid_nat:  f32[320] = [0.0; 320];
    var side_nat: f32[320] = [0.0; 320];
    var pcm48_l:  f32[960] = [0.0; 960];
    var pcm48_r:  f32[960] = [0.0; 960];

    if coded_ch == 1 && st.prev_coded_ch == 2 {
        st.prev_mid_hist[0] = 0.0;
        st.prev_mid_hist[1] = 0.0;
        st.prev_side_hist = 0.0;
        st.prev_pred_q13[0] = 0;
        st.prev_pred_q13[1] = 0;
    }

    for f in n_silk_frames {
        let cond_m = if f > 0 { SilkCondCoding.Conditional } else { SilkCondCoding.Independent };
        var mid_only: i32    = 0;
        var pred_q13: i32[2] = [0; 2];

        if coded_ch == 2 {
            mid_only = silk_decode_ms_weights(ec, pkt, vad_flags[3 + f], pred_q13[..]);
        }

        silk_decode_channel_frame(st.ch[0], ec, pkt, fs_khz, nb_subfr, vad_flags[f], cond_m, mid_nat[..]);
        if coded_ch == 2 {
            let cond_s = if f > 0 && !st.prev_mid_only { SilkCondCoding.Conditional } else { SilkCondCoding.Independent };
            if mid_only == 0 {
                silk_decode_channel_frame(st.ch[1], ec, pkt, fs_khz, nb_subfr, vad_flags[3 + f], cond_s, side_nat[..]);
            } else {
                reset_silk_ec(st.ch[1].ec_st);
                st.ch[1].lag_prev = 100;
                for i in 640 {
                    st.ch[1].out_buf[i] = 0.0;
                    st.ch[1].ltp_buf[i] = 0.0;
                }
                for i in native_len {
                    side_nat[i] = 0.0;
                }
            }
        }

        let dst_off = f * out48_per_fr;
        guard dst_off + out48_per_fr <= out_frames else { return CodecError.OutputBufferTooSmall; }
        let ferr = silk_finish_subframe(
            st, mid_nat[..], side_nat[..], fs_khz, native_len, coded_ch, channels,
            mid_only, pred_q13[..], pcm48_l[..], pcm48_r[..], out_48k_pcm, dst_off, out48_per_fr, scratch,
        );
        guard ferr.ok() else { return ferr; }
    }

    return CodecError.None;
}

// Decodes embedded RFC 6716 Section 4.2.4 LBRR (Low-Bitrate Redundancy) FEC frames when present
// in `next_pkt`; returns `(has_lbrr, CodecError.None)`. Leaves `st` ready for subsequent decoding.
fn silk_decode_lbrr_frame(
    st:          OpusSilkState&,
    ec:          OpusRangeDec&,
    pkt:         const u8[:],
    fs_khz:      i64,
    frame_ms:    i64,
    channels:    i64,
    coded_ch:    i64,
    out_48k_pcm: f32[:],
    scratch:     f32[:],
) -> bool, CodecError {
    guard scratch.len >= SILK_RESAMP_SCRATCH_LEN else { return false, CodecError.OutputBufferTooSmall; }
    guard fs_khz == 8 || fs_khz == 12 || fs_khz == 16 else { return false, CodecError.UnsupportedSampleRate; }
    guard frame_ms == 10 || frame_ms == 20 || frame_ms == 40 || frame_ms == 60 else {
        return false, CodecError.UnsupportedBlockSize;
    }
    guard (channels == 1 || channels == 2) && (coded_ch == 1 || coded_ch == 2) else {
        return false, CodecError.UnsupportedChannelLayout;
    }
    let out_frames = frame_ms * 48;
    guard out_48k_pcm.len >= out_frames * channels else { return false, CodecError.OutputBufferTooSmall; }

    if st.last_fs_khz != fs_khz {
        st.reset();
        st.last_fs_khz = fs_khz;
    }

    let n_silk_frames: i64 = if frame_ms <= 20 { 1 } else { frame_ms / 20 };
    let nb_subfr:      i64 = if frame_ms == 10 { 2 } else { 4 };
    let native_len:    i64 = fs_khz * (if frame_ms == 10 { 10 } else { 20 });
    let out48_per_fr:  i64 = (if frame_ms == 10 { 10 } else { 20 }) * 48;
    guard n_silk_frames >= 1 && n_silk_frames <= 3 && native_len > 0 && native_len <= 320 && out48_per_fr > 0 && out48_per_fr <= 960 else {
        return false, CodecError.UnsupportedBlockSize;
    }

    var vad_flags:    i32[6] = [0; 6];
    var lbrr_flags:   i32[2] = [0; 2];
    var lbrr_present: i32[6] = [0; 6];
    guard silk_read_header_flags(ec, pkt, n_silk_frames, coded_ch, vad_flags[..], lbrr_flags[..], lbrr_present[..]) else {
        return false, CodecError.CorruptedBitstream;
    }
    if lbrr_flags[0] == 0 && (coded_ch == 1 || lbrr_flags[1] == 0) {
        return false, CodecError.None;
    }

    var mid_nat:  f32[320] = [0.0; 320];
    var side_nat: f32[320] = [0.0; 320];
    var pcm48_l:  f32[960] = [0.0; 960];
    var pcm48_r:  f32[960] = [0.0; 960];

    for f in n_silk_frames {
        let has_m = lbrr_present[f] != 0;
        let has_s = coded_ch == 2 && lbrr_present[3 + f] != 0;
        let dst_off = f * out48_per_fr;
        guard dst_off + out48_per_fr <= out_frames else { return false, CodecError.OutputBufferTooSmall; }

        if !has_m && !has_s {
            let s0 = dst_off * channels;
            let s1 = (dst_off + out48_per_fr) * channels;
            guard s0 >= 0 && s1 <= out_48k_pcm.len else { return false, CodecError.OutputBufferTooSmall; }
            for i in s0..s1 {
                out_48k_pcm[i] = 0.0;
            }
            continue;
        }

        var mid_only: i32    = 0;
        var pred_q13: i32[2] = [0; 2];
        if coded_ch == 2 && has_m {
            mid_only = silk_decode_ms_weights(ec, pkt, if has_s { 1 } else { 0 }, pred_q13[..]);
        }

        if has_m {
            let prev_has_m = f > 0 && lbrr_present[f - 1] != 0;
            let cond_m = if prev_has_m { SilkCondCoding.Conditional } else { SilkCondCoding.Independent };
            silk_decode_channel_frame(st.ch[0], ec, pkt, fs_khz, nb_subfr, 1, cond_m, mid_nat[..]);
        } else {
            for i in native_len { mid_nat[i] = 0.0; }
        }

        if coded_ch == 2 {
            if has_s && mid_only == 0 {
                let prev_has_s = f > 0 && lbrr_present[3 + f - 1] != 0;
                let cond_s = if prev_has_s && !st.prev_mid_only { SilkCondCoding.Conditional } else { SilkCondCoding.Independent };
                silk_decode_channel_frame(st.ch[1], ec, pkt, fs_khz, nb_subfr, 1, cond_s, side_nat[..]);
            } else {
                for i in native_len { side_nat[i] = 0.0; }
            }
        }

        let ferr = silk_finish_subframe(
            st, mid_nat[..], side_nat[..], fs_khz, native_len, coded_ch, channels,
            mid_only, pred_q13[..], pcm48_l[..], pcm48_r[..], out_48k_pcm, dst_off, out48_per_fr, scratch,
        );
        guard ferr.ok() else { return false, ferr; }
    }

    return true, CodecError.None;
}

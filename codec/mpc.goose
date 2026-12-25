// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Musepack (SV7 `MP+\x07`/`MP+\x17` and SV8 `MPCK`) audio decoder.
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, UFCS method API.
namespace kometa_codec;

import std;
import .types;
import .mpc_tables;

const MPC_SUBBANDS:         i64 = 32;
const MPC_SLOTS:            i64 = 36;
const MPC_FRAME_SAMPLES:    i64 = 1152;
const MPC_MAX_CHANNELS:     i64 = 2;
const MPC_SYNTH_RING_LEN:   i64 = 1024;
const MPC_SYNTH_RING_MASK:  i64 = 1023;
const MPC_SV7_HEADER_BYTES: i64 = 24;
const MPC_MAX_SEEKPOINTS:   i64 = 512;

// Bitstream major format of a Musepack stream.
enum MpcVersion {
    Unknown,
    Sv7,
    Sv8,
}

// Parsed Musepack SV7 or SV8 stream header metadata.
struct MpcHeader {
    version:            MpcVersion = MpcVersion.Unknown,
    sample_rate:        u32        = 0,
    channels:           u8         = 0,
    max_band:           u8         = 0,
    ms_used:            bool       = false,
    is_used:            bool       = false,
    true_gapless:       bool       = false,
    pns:                bool       = false,
    profile:            u8         = 0,
    last_frame_samples: u16        = 1152,
    frames_per_packet:  i64        = 1,
    frame_count:        u64        = 0,
    raw_samples:        u64        = 0,
    beg_silence:        u64        = 0,
    total_frames:       u64        = 0,
    data_offset:        i64        = 0,
    sh_offset:          i64        = 0,
    st_offset:          i64        = -1,
    has_replay_gain:    bool       = false,
    rg_title_gain:      i16        = 0,
    rg_title_peak:      u16        = 0,
    rg_album_gain:      i16        = 0,
    rg_album_peak:      u16        = 0,
}

// Stateful zero-allocation Musepack SV7/SV8 streaming decoder (pass by `MpcDecoder&`).
// Keeps `0 data stacks + 0 global stacks = 0 regions`.
struct MpcDecoder {
    header:          MpcHeader = MpcHeader { .. },
    initialized:     bool      = false,
    eos:             bool      = false,
    byte_pos:        i64       = 0,
    data_end:        i64       = -1,
    sv7_bit_pos:     i64       = 0,
    sv7_frame_idx:   u64       = 0,
    ap_chunk_off:    i64       = 0,
    ap_chunk_end:    i64       = 0,
    ap_bit_pos:      i64       = 0,
    ap_frame_rem:    i64       = 0,
    sv8_prev_mb:     i64       = 0,
    emitted_samples: u64       = 0,
    skip_samples:    u64       = 0,
    res:             i32[64]   = [0; 64],
    ms_flags:        u8[32]    = [0; 32],
    old_scf:         i32[64]   = [0; 64],
    scf_valid:       u8[64]    = [0; 64],
    scf:             i32[192]  = [0; 192],
    synth_v:         f32[2048] = [0.0; 2048],
    synth_v_pos:     i64[2]    = [0; 2],
    seek_table_off:  u64[512]  = [0; 512],
    seek_table_len:  i64       = 0,
    seek_pwr:        u8        = 0,
    rng_state:       u32       = 0x55555555,
}

// ---- 32-band MPEG-1 / Musepack PQMF synthesis filterbank --------------------

inline fn mpc_dct2_4(x0: f32, x1: f32, x2: f32, x3: f32, out: f32[:], off: i64) {
    let e0 = x0 + x3;
    let e1 = x1 + x2;
    let o0 = (x0 - x3) * MPC_DCT_C4[0];
    let o1 = (x1 - x2) * MPC_DCT_C4[1];
    let y0 = e0 + e1;
    let y2 = (e0 - e1) * MPC_DCT_C2;
    let z0 = o0 + o1;
    let z1 = (o0 - o1) * MPC_DCT_C2;
    out[off] = y0;
    out[off + 1] = z0 + z1;
    out[off + 2] = y2;
    out[off + 3] = z1;
}

inline fn mpc_dct2_8(x: const f32[:], x_off: i64, out: f32[:], o_off: i64) {
    var ev: f32[4] = [0.0; 4];
    var od: f32[4] = [0.0; 4];
    for i in 4 {
        let a = x[x_off + i];
        let b = x[x_off + 7 - i];
        ev[i] = a + b;
        od[i] = (a - b) * MPC_DCT_C8[i];
    }
    var e_out: f32[4] = [0.0; 4];
    var o_out: f32[4] = [0.0; 4];
    mpc_dct2_4(ev[0], ev[1], ev[2], ev[3], e_out[..], 0);
    mpc_dct2_4(od[0], od[1], od[2], od[3], o_out[..], 0);
    out[o_off] = e_out[0];
    out[o_off + 1] = o_out[0] + o_out[1];
    out[o_off + 2] = e_out[1];
    out[o_off + 3] = o_out[1] + o_out[2];
    out[o_off + 4] = e_out[2];
    out[o_off + 5] = o_out[2] + o_out[3];
    out[o_off + 6] = e_out[3];
    out[o_off + 7] = o_out[3];
}

inline fn mpc_dct2_16(x: const f32[:], x_off: i64, out: f32[:], o_off: i64) {
    var ev: f32[8] = [0.0; 8];
    var od: f32[8] = [0.0; 8];
    for i in 8 {
        let a = x[x_off + i];
        let b = x[x_off + 15 - i];
        ev[i] = a + b;
        od[i] = (a - b) * MPC_DCT_C16[i];
    }
    var e_out: f32[8] = [0.0; 8];
    var o_out: f32[8] = [0.0; 8];
    mpc_dct2_8(ev[..], 0, e_out[..], 0);
    mpc_dct2_8(od[..], 0, o_out[..], 0);
    for i in 7 {
        out[o_off + 2 * i] = e_out[i];
        out[o_off + 2 * i + 1] = o_out[i] + o_out[i + 1];
    }
    out[o_off + 14] = e_out[7];
    out[o_off + 15] = o_out[7];
}

inline fn mpc_dct2_32(x: const f32[:], out: f32[32]&) {
    var ev: f32[16] = [0.0; 16];
    var od: f32[16] = [0.0; 16];
    for i in 16 {
        let a = x[i];
        let b = x[31 - i];
        ev[i] = a + b;
        od[i] = (a - b) * MPC_DCT_C32[i];
    }
    var e_out: f32[16] = [0.0; 16];
    var o_out: f32[16] = [0.0; 16];
    mpc_dct2_16(ev[..], 0, e_out[..], 0);
    mpc_dct2_16(od[..], 0, o_out[..], 0);
    for i in 15 {
        out[2 * i] = e_out[i];
        out[2 * i + 1] = o_out[i] + o_out[i + 1];
    }
    out[30] = e_out[15];
    out[31] = o_out[15];
}

inline fn mpc_dct2_32_16(x: const f32[:], out: f32[32]&) {
    var od: f32[16] = [0.0; 16];
    for i in 16 {
        od[i] = x[i] * MPC_DCT_C32[i];
    }
    var e_out: f32[16] = [0.0; 16];
    var o_out: f32[16] = [0.0; 16];
    mpc_dct2_16(x, 0, e_out[..], 0);
    mpc_dct2_16(od[..], 0, o_out[..], 0);
    for i in 15 {
        out[2 * i] = e_out[i];
        out[2 * i + 1] = o_out[i] + o_out[i + 1];
    }
    out[30] = e_out[15];
    out[31] = o_out[15];
}

// Computes ring-ordered `[d32[16..31], -d32[0], -d32[15..1]]` for `active_bands > 8`.
fn mpc_dct2_32_hi_ring(slot_in: const f32[:], row: f32[32]&, active_bands: i64) {
    var d32: f32[32] = [0.0; 32];
    if active_bands <= 16 {
        mpc_dct2_32_16(slot_in, d32);
    } else {
        mpc_dct2_32(slot_in, d32);
    }
    for j in 16 {
        row[j] = d32[16 + j];
    }
    row[16] = -d32[0];
    for j in 1..16 {
        row[16 + j] = -d32[16 - j];
    }
}

// Runs 32-subband polyphase synthesis over 36 contiguous slots (`sb_buf[slot * 32 + sb]`)
// into interleaved `out_pcm` (`ch_stride` = 1 or 2).
// Uses a 16-slot x 32-float double-buffered half-ring inside `v_buf[..1024]` (`[d32[16..31], -d32[0], -d32[15..1]]`).
// `active_bands` is a guaranteed upper bound on non-zero subbands (`0..32`).
checkfree fn mpc_synth_polyphase(
    sb_buf:       const f32[:],
    v_buf:        f32[:],
    v_pos:        i64&,
    out_pcm:      f32[:],
    ch_idx:       i64,
    ch_stride:    i64,
    active_bands: i64,
) {
    guard sb_buf.len >= MPC_FRAME_SAMPLES && v_buf.len >= MPC_SYNTH_RING_LEN else { return; }
    guard ch_stride == 1 || ch_stride == 2 else { return; }
    guard ch_idx == 0 || (ch_stride == 2 && ch_idx == 1) else { return; }
    let need_out = MPC_FRAME_SAMPLES * ch_stride;
    guard need_out > 0 && out_pcm.len >= need_out else { return; }

    var pos = v_pos & 511;
    var row: f32[32] = [0.0; 32];
    var lo:  f32[16] = [0.0; 16];
    var hi:  f32[16] = [0.0; 16];
    let v = v_buf[..MPC_SYNTH_RING_LEN];
    let sb = sb_buf[..MPC_FRAME_SAMPLES];
    let out_s = out_pcm[..need_out];
    let c_off = ch_idx & 1;
    let ab = clamp(active_bands, 0, MPC_SUBBANDS);
    var slot_off: i64 = 0;

    for ss in MPC_SLOTS {
        guard slot_off >= 0 && slot_off <= sb.len - MPC_SUBBANDS else { return; }
        let slot_in = sb[slot_off..slot_off + MPC_SUBBANDS];

        pos = (pos - 32) & 511;
        let base = pos & 480;

        if ab <= 8 {
            for j in 32 {
                row[j] = 0.0;
            }
            var boff: i64 = 0;
            for b in ab {
                guard boff >= 0 && boff <= MPC_DCT32_8_RING.len - 32 else { break; }
                let x = slot_in[b];
                let basis = MPC_DCT32_8_RING[boff..boff + 32];
                for j in 32 {
                    row[j] += x * basis[j];
                }
                boff += 32;
            }
        } else {
            mpc_dct2_32_hi_ring(slot_in, row, ab);
        }
        v[base..base + 32].copy_from(row[..]);
        v[base + 512..base + 544].copy_from(row[..]);

        let r = v[base..base + 512];
        for j in 16 {
            let e0 = r[j];       let o0 = r[48 + j];
            let e1 = r[64 + j];  let o1 = r[112 + j];
            let e2 = r[128 + j]; let o2 = r[176 + j];
            let e3 = r[192 + j]; let o3 = r[240 + j];
            let e4 = r[256 + j]; let o4 = r[304 + j];
            let e5 = r[320 + j]; let o5 = r[368 + j];
            let e6 = r[384 + j]; let o6 = r[432 + j];
            let e7 = r[448 + j]; let o7 = r[496 + j];

            let l0 = (e0 * MPC_SYNTH_WE[j] + o0 * MPC_SYNTH_WO[j])
                   + (e1 * MPC_SYNTH_WE[16 + j] + o1 * MPC_SYNTH_WO[16 + j]);
            let l1 = (e2 * MPC_SYNTH_WE[32 + j] + o2 * MPC_SYNTH_WO[32 + j])
                   + (e3 * MPC_SYNTH_WE[48 + j] + o3 * MPC_SYNTH_WO[48 + j]);
            let l2 = (e4 * MPC_SYNTH_WE[64 + j] + o4 * MPC_SYNTH_WO[64 + j])
                   + (e5 * MPC_SYNTH_WE[80 + j] + o5 * MPC_SYNTH_WO[80 + j]);
            let l3 = (e6 * MPC_SYNTH_WE[96 + j] + o6 * MPC_SYNTH_WO[96 + j])
                   + (e7 * MPC_SYNTH_WE[112 + j] + o7 * MPC_SYNTH_WO[112 + j]);
            lo[j] = (l0 + l1) + (l2 + l3);

            let h0 = (e0 * MPC_SYNTH_WER[j] + o0 * MPC_SYNTH_WOR[j])
                   + (e1 * MPC_SYNTH_WER[16 + j] + o1 * MPC_SYNTH_WOR[16 + j]);
            let h1 = (e2 * MPC_SYNTH_WER[32 + j] + o2 * MPC_SYNTH_WOR[32 + j])
                   + (e3 * MPC_SYNTH_WER[48 + j] + o3 * MPC_SYNTH_WOR[48 + j]);
            let h2 = (e4 * MPC_SYNTH_WER[64 + j] + o4 * MPC_SYNTH_WOR[64 + j])
                   + (e5 * MPC_SYNTH_WER[80 + j] + o5 * MPC_SYNTH_WOR[80 + j]);
            let h3 = (e6 * MPC_SYNTH_WER[96 + j] + o6 * MPC_SYNTH_WOR[96 + j])
                   + (e7 * MPC_SYNTH_WER[112 + j] + o7 * MPC_SYNTH_WOR[112 + j]);
            hi[j] = (h0 + h1) + (h2 + h3);
        }

        lo[0] += ((r[32] * MPC_SYNTH_WO0[0] + r[96] * MPC_SYNTH_WO0[1])
                + (r[160] * MPC_SYNTH_WO0[2] + r[224] * MPC_SYNTH_WO0[3]))
               + ((r[288] * MPC_SYNTH_WO0[4] + r[352] * MPC_SYNTH_WO0[5])
                + (r[416] * MPC_SYNTH_WO0[6] + r[480] * MPC_SYNTH_WO0[7]));
        let mid = ((r[48] * MPC_SYNTH_WO16[0] + r[112] * MPC_SYNTH_WO16[1])
                 + (r[176] * MPC_SYNTH_WO16[2] + r[240] * MPC_SYNTH_WO16[3]))
                + ((r[304] * MPC_SYNTH_WO16[4] + r[368] * MPC_SYNTH_WO16[5])
                 + (r[432] * MPC_SYNTH_WO16[6] + r[496] * MPC_SYNTH_WO16[7]));

        if ch_stride == 1 {
            guard slot_off <= out_s.len - 32 else { return; }
            let dst = out_s[slot_off..slot_off + 32];
            guard dst.len >= 32 else { return; }
            dst[..16].copy_from(lo[..]);
            dst[16] = mid;
            for k in 15 {
                let hk = 15 - k;
                guard hk >= 0 && hk < 16 else { return; }
                dst[17 + k] = hi[hk];
            }
        } else {
            let out_off = slot_off * 2;
            guard out_off >= 0 && out_off <= out_s.len - 64 else { return; }
            let dst = out_s[out_off..out_off + 64];
            let dst_ch = dst[c_off..64];
            guard dst_ch.len >= 63 else { return; }
            for j in 16 {
                let d0 = j * 2;
                guard d0 >= 0 && d0 < 63 else { return; }
                dst_ch[d0] = lo[j];
            }
            dst_ch[32] = mid;
            for k in 15 {
                let d1 = 34 + k * 2;
                let hk = 15 - k;
                guard d1 >= 0 && d1 < 63 && hk >= 0 && hk < 16 else { return; }
                dst_ch[d1] = hi[hk];
            }
        }
        slot_off += MPC_SUBBANDS;
    }

    v_pos = pos;
}

// ---- sv7 32-bit little-endian bitstream reader -----------------------------

// Reads SV7 bitstreams as 32-bit little-endian words consumed MSB-first within each word.
struct Sv7BitReader {
    byte_pos:  i64 = 0,
    bit_buf:   u64 = 0,
    bit_count: i32 = 0,
}

checkfree fn refill(r: Sv7BitReader&, src: const u8[:], end_off: i64) {
    let win = if end_off >= 0 && end_off <= src.len { src[..end_off] } else { src };
    let start = r.byte_pos;
    guard start >= 0 && start < win.len else { return; }
    let rest = win[start..];
    let rlen = rest.len;
    var i: i64 = 0;
    while r.bit_count <= 32 && i + 4 <= rlen {
        let w: u32 = rest[i] | ((rest[i + 1] as u32) << 8) | ((rest[i + 2] as u32) << 16) | ((rest[i + 3] as u32) << 24);
        r.bit_buf |= (w as u64) << ((32 - r.bit_count) as! u32);
        r.bit_count += 32;
        i += 4;
    }
    if r.bit_count <= 32 && i < rlen {
        let tail = rest[i..];
        var w: u32 = 0;
        for b, k in tail {
            w |= (b as u32) << ((k * 8) as! u32);
        }
        r.bit_buf |= (w as u64) << ((32 - r.bit_count) as! u32);
        r.bit_count += 32;
        i = rlen;
    }
    r.byte_pos = start + i;
}

inline fn peek_u32(r: const Sv7BitReader&, n: i32) -> u32 {
    guard n > 0 && n <= 32 else { return 0; }
    let shift: u64 = (64 - n) as! u64;
    return (r.bit_buf >> shift) as! u32;
}

inline fn consume(r: Sv7BitReader&, n: i32) {
    guard n > 0 else { return; }
    if n >= 64 {
        r.bit_buf = 0;
        r.bit_count = 0;
        return;
    }
    r.bit_buf <<= (n as! u64);
    r.bit_count -= n;
}

fn read_u32(r: Sv7BitReader&, src: const u8[:], end_off: i64, n: i32) -> u32, bool {
    guard n >= 0 && n <= 32 else { return 0, false; }
    if n == 0 {
        return 0, true;
    }
    if r.bit_count < n {
        r.refill(src, end_off);
    }
    guard r.bit_count >= n else { return 0, false; }
    let v = r.peek_u32(n);
    r.consume(n);
    return v, true;
}

fn sv7_seek_abs_bit(data_off: i64, abs_bit: i64, src: const u8[:], end_off: i64) -> Sv7BitReader, bool {
    guard abs_bit >= 0 else { return Sv7BitReader { .. }, false; }
    let word_idx = abs_bit >> 5;
    let bit_in_word = (abs_bit & 31) as! i32;
    let byte_off = data_off + word_idx * 4;
    let lim = if end_off >= 0 && end_off <= src.len { end_off } else { src.len };
    guard byte_off >= data_off && byte_off <= lim else { return Sv7BitReader { .. }, false; }
    var br = Sv7BitReader { byte_pos: byte_off };
    if bit_in_word > 0 {
        let _, ok = br.read_u32(src, lim, bit_in_word);
        guard ok else { return Sv7BitReader { .. }, false; }
    }
    return br, true;
}

inline fn sv7_bit_pos(br: const Sv7BitReader&, data_off: i64) -> i64 {
    return (br.byte_pos - data_off) * 8 - br.bit_count;
}

fn sv7_huff_decode(
    r:         Sv7BitReader&,
    src:       const u8[:],
    end_off:   i64,
    root_off:  i64,
    root_bits: i32,
) -> u32, bool {
    guard root_bits >= 1 && root_bits <= 7 else { return 0, false; }
    if r.bit_count < 14 {
        r.refill(src, end_off);
    }
    guard r.bit_count >= root_bits else { return 0, false; }
    let idx0: i64 = r.peek_u32(root_bits);
    let lut_idx0 = root_off + idx0;
    guard lut_idx0 >= 0 && lut_idx0 < MPC_SV7_HUFF_LUT.len else { return 0, false; }
    let entry0 = MPC_SV7_HUFF_LUT[lut_idx0];
    if (entry0 & 0x80000000) == 0 {
        let clen: i32 = ((entry0 >> 24) & 0x7F) as! i32;
        guard clen > 0 && clen <= r.bit_count else { return 0, false; }
        r.consume(clen);
        return entry0 & 0x00FFFFFF, true;
    }
    r.consume(root_bits);
    let sub_bits: i32 = ((entry0 >> 24) & 0x7F) as! i32;
    let sub_off:  i64 = entry0 & 0x00FFFFFF;
    guard sub_bits >= 1 && sub_bits <= 7 else { return 0, false; }
    if r.bit_count < sub_bits {
        r.refill(src, end_off);
    }
    guard r.bit_count >= sub_bits else { return 0, false; }
    let idx1: i64 = r.peek_u32(sub_bits);
    let lut_idx1 = sub_off + idx1;
    guard lut_idx1 >= 0 && lut_idx1 < MPC_SV7_HUFF_LUT.len else { return 0, false; }
    let entry1 = MPC_SV7_HUFF_LUT[lut_idx1];
    let clen1: i32 = ((entry1 >> 24) & 0x7F) as! i32;
    guard (entry1 & 0x80000000) == 0 && clen1 > 0 && clen1 <= r.bit_count else { return 0, false; }
    r.consume(clen1);
    return entry1 & 0x00FFFFFF, true;
}

// ---- common container & tag helpers ----------------------------------------

fn mpc_skip_id3v2(src: const u8[:]) -> i64, CodecError {
    let slen = src.len;
    var pos: i64 = 0;
    while pos + 3 <= slen && src[pos] == 'I' && src[pos + 1] == 'D' && src[pos + 2] == '3' {
        guard pos + 10 <= slen else { return 0, CodecError.NeedMoreInput; }
        let b6 = src[pos + 6];
        let b7 = src[pos + 7];
        let b8 = src[pos + 8];
        let b9 = src[pos + 9];
        guard src[pos + 3] != 0xFF && src[pos + 4] != 0xFF && ((b6 | b7 | b8 | b9) & 0x80) == 0 else {
            return 0, CodecError.InvalidHeader;
        }
        let body_len: i64 = ((b6 as i64) << 21) | ((b7 as i64) << 14) | ((b8 as i64) << 7) | b9;
        let footer:   i64 = if (src[pos + 5] & 0x10) != 0 { 10 } else { 0 };
        let next_pos = pos + 10 + body_len + footer;
        guard next_pos <= slen else { return 0, CodecError.NeedMoreInput; }
        pos = next_pos;
    }
    if pos < slen && slen - pos < 3 {
        if src[pos] == 'I' && (slen - pos == 1 || src[pos + 1] == 'D') {
            return 0, CodecError.NeedMoreInput;
        }
    }
    return pos, CodecError.None;
}

// Strips trailing ID3v1 (`TAG` 128B) and APEv2 (`APETAGEX` footer) metadata bytes if present at EOF.
fn mpc_strip_trailing_tags(src: const u8[:], start_off: i64) -> i64 {
    var end_off = src.len;
    if end_off - start_off >= 128 {
        let id3_off = end_off - 128;
        if src[id3_off] == 'T' && src[id3_off + 1] == 'A' && src[id3_off + 2] == 'G' {
            end_off = id3_off;
        }
    }
    if end_off - start_off >= 32 {
        let ape_off = end_off - 32;
        if src[ape_off] == 'A' && src[ape_off + 1] == 'P' && src[ape_off + 2] == 'E' && src[ape_off + 3] == 'T' &&
           src[ape_off + 4] == 'A' && src[ape_off + 5] == 'G' && src[ape_off + 6] == 'E' && src[ape_off + 7] == 'X' {
            let tag_size: i64 = codec_read_le_u32(src, ape_off + 12);
            let flags = codec_read_le_u32(src, ape_off + 20);
            let hdr_bytes: i64 = if (flags & 0x80000000) != 0 { 32 } else { 0 };
            let total_ape = tag_size + hdr_bytes;
            if total_ape >= 32 && total_ape <= end_off - start_off {
                end_off -= total_ape;
            }
        }
    }
    return end_off;
}

// ---- sv7 stream header & frame decoder -------------------------------------

// Parses a Musepack SV7 (`MP+\x07` / `MP+\x17`) header (plus optional leading ID3v2 tags).
fn mpc_parse_sv7_header(src: const u8[:]) -> MpcHeader, CodecError {
    var hdr = MpcHeader { .. };
    let id3_off, id3_err = mpc_skip_id3v2(src);
    guard id3_err.ok() else { return hdr, id3_err; }
    guard src.len - id3_off >= 4 else { return hdr, CodecError.NeedMoreInput; }

    let rem = src[id3_off..];
    guard rem[0] == 'M' && rem[1] == 'P' && rem[2] == '+' else {
        return hdr, CodecError.InvalidMagic;
    }
    let ver = rem[3];
    guard ver == 0x07 || ver == 0x17 else {
        return hdr, CodecError.UnsupportedFormat;
    }
    guard rem.len >= MPC_SV7_HEADER_BYTES else {
        return hdr, CodecError.NeedMoreInput;
    }

    let w1 = codec_read_le_u32(rem, 4);
    let w2 = codec_read_le_u32(rem, 8);
    let w3 = codec_read_le_u32(rem, 12);
    let w4 = codec_read_le_u32(rem, 16);
    let w5 = codec_read_le_u32(rem, 20);

    let sr_idx:   i64 = (w2 >> 16) & 0x03;
    let max_band: u8  = ((w2 >> 24) & 0x3F) as! u8;
    guard max_band < 32 else { return hdr, CodecError.InvalidHeader; }

    let true_gapless = ((w5 >> 31) & 1) != 0;
    let lfs: u16 = ((w5 >> 20) & 0x7FF) as! u16;
    if true_gapless {
        guard lfs <= 1152 else { return hdr, CodecError.InvalidHeader; }
    }

    let frame_count: u64 = w1;
    let total_frames: u64 = if frame_count == 0 {
        0
    } else if true_gapless {
        (frame_count - 1) * (MPC_FRAME_SAMPLES as u64) + lfs
    } else {
        frame_count * (MPC_FRAME_SAMPLES as u64)
    };

    hdr.version = MpcVersion.Sv7;
    hdr.sample_rate = MPC_SAMPLE_RATES[sr_idx];
    hdr.channels = 2;
    hdr.max_band = max_band;
    hdr.ms_used = ((w2 >> 30) & 1) != 0;
    hdr.is_used = ((w2 >> 31) & 1) != 0;
    hdr.profile = ((w2 >> 20) & 0x0F) as! u8;
    hdr.true_gapless = true_gapless;
    hdr.last_frame_samples = if true_gapless { lfs } else { 1152 };
    hdr.frame_count = frame_count;
    hdr.total_frames = total_frames;
    hdr.data_offset = id3_off + MPC_SV7_HEADER_BYTES;
    hdr.rg_title_gain = ((w3 >> 16) & 0xFFFF) as! i16;
    hdr.rg_title_peak = (w3 & 0xFFFF) as! u16;
    hdr.rg_album_gain = ((w4 >> 16) & 0xFFFF) as! i16;
    hdr.rg_album_peak = (w4 & 0xFFFF) as! u16;
    hdr.has_replay_gain = w3 != 0 || w4 != 0;
    return hdr, CodecError.None;
}

// Decodes one Musepack SV7 frame into `sb_buf` (`2 * 1152` floats, `[ch * 1152 + slot * 32 + b]`)
// and returns the next `sv7_bit_pos` (`frame_start + 20 + frame_bits`).
fn mpc_sv7_decode_frame_sb(
    dec:     MpcDecoder&,
    src:     const u8[:],
    end_off: i64,
    sb_buf:  f32[:],
) -> i64, CodecError {
    let data_off = dec.header.data_offset;
    let total_bits = (end_off - data_off) * 8;
    guard dec.sv7_bit_pos >= 0 && dec.sv7_bit_pos + 20 <= total_bits else {
        return dec.sv7_bit_pos, CodecError.NeedMoreInput;
    }

    var br, ok_seek = sv7_seek_abs_bit(data_off, dec.sv7_bit_pos, src, end_off);
    guard ok_seek else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }

    let frame_bits_u, ok_fl = br.read_u32(src, end_off, 20);
    guard ok_fl else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
    let frame_bits: i64 = frame_bits_u;
    let frame_end_bit = dec.sv7_bit_pos + 20 + frame_bits;
    guard frame_end_bit <= total_bits else {
        return dec.sv7_bit_pos, CodecError.NeedMoreInput;
    }

    let max_band: i64 = dec.header.max_band;
    let ms_used = dec.header.ms_used;
    let is_used = dec.header.is_used;

    // 1. Decode band resolutions & MS flags.
    let r0L, ok0L = br.read_u32(src, end_off, 4);
    let r0R, ok0R = br.read_u32(src, end_off, 4);
    guard ok0L && ok0R else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
    dec.res[0] = r0L as i32;
    dec.res[1] = r0R as i32;
    if ms_used {
        let ms0, okm0 = br.read_u32(src, end_off, 1);
        guard okm0 else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
        dec.ms_flags[0] = ms0 as! u8;
    } else {
        dec.ms_flags[0] = 0;
    }

    for b in 1..(max_band + 1) {
        for ch in 2 {
            let prev = dec.res[(b - 1) * 2 + ch];
            let sym, oks = br.sv7_huff_decode(src, end_off, MPC_SV7_HDR_OFF, MPC_SV7_HDR_BITS);
            guard oks else { return dec.sv7_bit_pos, CodecError.InvalidHuffmanCode; }
            var r_val: i32 = 0;
            if sym == 127 {
                let raw4, ok4 = br.read_u32(src, end_off, 4);
                guard ok4 else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
                r_val = raw4 as i32;
            } else {
                r_val = prev + ((sym as i32) - 32);
            }
            guard r_val >= -1 && r_val <= 17 else { return dec.sv7_bit_pos, CodecError.CorruptedBitstream; }
            if r_val == -1 && (!is_used || ch == 0) {
                return dec.sv7_bit_pos, CodecError.CorruptedBitstream;
            }
            dec.res[b * 2 + ch] = r_val;
        }
        if ms_used && (dec.res[b * 2] != 0 || dec.res[b * 2 + 1] != 0) {
            let msb, okmb = br.read_u32(src, end_off, 1);
            guard okmb else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
            dec.ms_flags[b] = msb as! u8;
        } else {
            dec.ms_flags[b] = 0;
        }
    }
    for b in (max_band + 1)..MPC_SUBBANDS {
        dec.res[b * 2] = 0;
        dec.res[b * 2 + 1] = 0;
        dec.ms_flags[b] = 0;
    }

    // 2. Decode SCFI per active (band, channel).
    var scfi_arr: u8[64] = [0; 64];
    for b in 0..(max_band + 1) {
        for ch in 2 {
            let r = dec.res[b * 2 + ch];
            if r > 0 || (is_used && ch == 1 && r == -1) {
                let sc, oksc = br.sv7_huff_decode(src, end_off, MPC_SV7_SCFI_OFF, MPC_SV7_SCFI_BITS);
                guard oksc else { return dec.sv7_bit_pos, CodecError.InvalidHuffmanCode; }
                scfi_arr[b * 2 + ch] = sc as! u8;
            }
        }
    }

    // 3. Decode DSCF & assign 3 scalefactors per active (band, channel).
    for b in 0..(max_band + 1) {
        for ch in 2 {
            let idx = b * 2 + ch;
            let r = dec.res[idx];
            if r > 0 || (is_used && ch == 1 && r == -1) {
                let scfi:  i64 = scfi_arr[idx];
                let count: i64 = if scfi == 0 { 3 } else if scfi == 3 { 1 } else { 2 };
                var vals: i32[3] = [0; 3];
                var prev_scf = dec.old_scf[idx];
                for k in count {
                    let ds, okds = br.sv7_huff_decode(src, end_off, MPC_SV7_DSCF_OFF, MPC_SV7_DSCF_BITS);
                    guard okds else { return dec.sv7_bit_pos, CodecError.InvalidHuffmanCode; }
                    var cur: i32 = 0;
                    if ds == 127 {
                        let raw6, ok6 = br.read_u32(src, end_off, 6);
                        guard ok6 else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
                        cur = raw6 as i32;
                    } else {
                        cur = prev_scf + ((ds as i32) - 32);
                    }
                    vals[k] = cur;
                    prev_scf = cur;
                }
                dec.old_scf[idx] = prev_scf;
                let sbase = idx * 3;
                if scfi == 0 {
                    dec.scf[sbase] = vals[0];
                    dec.scf[sbase + 1] = vals[1];
                    dec.scf[sbase + 2] = vals[2];
                } else if scfi == 1 {
                    dec.scf[sbase] = vals[0];
                    dec.scf[sbase + 1] = vals[1];
                    dec.scf[sbase + 2] = vals[1];
                } else if scfi == 2 {
                    dec.scf[sbase] = vals[0];
                    dec.scf[sbase + 1] = vals[0];
                    dec.scf[sbase + 2] = vals[1];
                } else {
                    dec.scf[sbase] = vals[0];
                    dec.scf[sbase + 1] = vals[0];
                    dec.scf[sbase + 2] = vals[0];
                }
            }
        }
    }

    // 4. Decode & requantize 36 subband samples per active band, plus MS / IS stereo.
    // Caller passes a zero-initialized `sb_buf` (`MPC_FRAME_SAMPLES * 2` floats).

    for b in 0..(max_band + 1) {
        let rL = dec.res[b * 2];
        let rR = dec.res[b * 2 + 1];
        for ch in 2 {
            let r = if ch == 0 { rL } else { rR };
            if r == 0 || r < -1 {
                continue;
            }
            let sbase = (b * 2 + ch) * 3;
            let sc0 = MPC_SCF[clamp(dec.scf[sbase] + MPC_SCF_BIAS_SV7, 0, 143)];
            let sc1 = MPC_SCF[clamp(dec.scf[sbase + 1] + MPC_SCF_BIAS_SV7, 0, 143)];
            let sc2 = MPC_SCF[clamp(dec.scf[sbase + 2] + MPC_SCF_BIAS_SV7, 0, 143)];
            let ch_off = ch * MPC_FRAME_SAMPLES;
            if r == -1 {
                let n0 = 0.57735027 * sc0;
                let n1 = 0.57735027 * sc1;
                let n2 = 0.57735027 * sc2;
                for s in 12 {
                    sb_buf[ch_off + s * MPC_SUBBANDS + b] = mpc_pns_next(dec.rng_state) * n0;
                }
                for s in 12..24 {
                    sb_buf[ch_off + s * MPC_SUBBANDS + b] = mpc_pns_next(dec.rng_state) * n1;
                }
                for s in 24..36 {
                    sb_buf[ch_off + s * MPC_SUBBANDS + b] = mpc_pns_next(dec.rng_state) * n2;
                }
                continue;
            }
            let cc = MPC_CC[r];

            var q_vals: i32[36] = [0; 36];
            if r == 1 {
                let tc, oktc = br.read_u32(src, end_off, 1);
                guard oktc else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
                let roff = MPC_SV7_Q_OFF[tc as i64];
                let rbits = MPC_SV7_Q_BITS[tc as i64];
                for g in 12 {
                    let sym, okq = br.sv7_huff_decode(src, end_off, roff, rbits);
                    guard okq else { return dec.sv7_bit_pos, CodecError.InvalidHuffmanCode; }
                    q_vals[g * 3] = ((sym & 3) as i32) - 1;
                    q_vals[g * 3 + 1] = (((sym >> 2) & 3) as i32) - 1;
                    q_vals[g * 3 + 2] = (((sym >> 4) & 3) as i32) - 1;
                }
            } else if r == 2 {
                let tc, oktc = br.read_u32(src, end_off, 1);
                guard oktc else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
                let roff = MPC_SV7_Q_OFF[2 + (tc as i64)];
                let rbits = MPC_SV7_Q_BITS[2 + (tc as i64)];
                for g in 18 {
                    let sym, okq = br.sv7_huff_decode(src, end_off, roff, rbits);
                    guard okq else { return dec.sv7_bit_pos, CodecError.InvalidHuffmanCode; }
                    q_vals[g * 2] = ((sym & 7) as i32) - 2;
                    q_vals[g * 2 + 1] = (((sym >> 3) & 7) as i32) - 2;
                }
            } else if r <= 7 {
                let tc, oktc = br.read_u32(src, end_off, 1);
                guard oktc else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
                let tbl_idx = (r as i64 - 1) * 2 + tc;
                let roff = MPC_SV7_Q_OFF[tbl_idx];
                let rbits = MPC_SV7_Q_BITS[tbl_idx];
                for s in 36 {
                    let sym, okq = br.sv7_huff_decode(src, end_off, roff, rbits);
                    guard okq else { return dec.sv7_bit_pos, CodecError.InvalidHuffmanCode; }
                    q_vals[s] = (sym as i32) - 32;
                }
            } else {
                let nb:   i32 = r - 1;
                let bias: i32 = (1 << (nb - 1)) - 1;
                for s in 36 {
                    let raw, okq = br.read_u32(src, end_off, nb);
                    guard okq else { return dec.sv7_bit_pos, CodecError.NeedMoreInput; }
                    q_vals[s] = (raw as i32) - bias;
                }
            }

            for s in 12 {
                sb_buf[ch_off + s * MPC_SUBBANDS + b] = q_vals[s] * cc * sc0;
            }
            for s in 12..24 {
                sb_buf[ch_off + s * MPC_SUBBANDS + b] = q_vals[s] * cc * sc1;
            }
            for s in 24..36 {
                sb_buf[ch_off + s * MPC_SUBBANDS + b] = q_vals[s] * cc * sc2;
            }
        }

        if ms_used && dec.ms_flags[b] != 0 {
            for s in MPC_SLOTS {
                let off = s * MPC_SUBBANDS + b;
                let m = sb_buf[off];
                let side = sb_buf[MPC_FRAME_SAMPLES + off];
                sb_buf[off] = m + side;
                sb_buf[MPC_FRAME_SAMPLES + off] = m - side;
            }
        }
    }

    guard sv7_bit_pos(br, data_off) <= frame_end_bit else {
        return dec.sv7_bit_pos, CodecError.CorruptedBitstream;
    }
    return frame_end_bit, CodecError.None;
}

// ---- sv8 container, varint, crc32, and metadata chunks ----------------------

// Computes IEEE CRC-32 (`0xEDB88320`, reflected) for Musepack SV8 `"SH"` header verification.
checkfree fn mpc_crc32(data: const u8[:]) -> u32 {
    var crc: u32 = 0xFFFFFFFF;
    for i in data.len {
        let b: u32 = data[i];
        crc ^= b;
        for _ in 8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0xEDB88320;
            } else {
                crc >>= 1;
            }
        }
    }
    return crc ^ 0xFFFFFFFF;
}

// Reads a big-endian Musepack SV8 7-bit varint starting at `pos`. Returns `(value, next_pos, err)`.
fn mpc_read_varint_u64(src: const u8[:], pos: i64) -> u64, i64, CodecError {
    let slen = src.len;
    guard pos >= 0 && pos < slen else { return 0, pos, CodecError.NeedMoreInput; }
    var hi: u32 = 0;
    var lo: u32 = 0;
    var p = pos;
    for step in 10 {
        guard p < slen else { return 0, pos, CodecError.NeedMoreInput; }
        let b = src[p];
        p += 1;
        guard (hi >> 25) == 0 else { return 0, pos, CodecError.InvalidHeader; }
        hi = (hi << 7) | (lo >> 25);
        lo = (lo << 7) | (b & 0x7F);
        if (b & 0x80) == 0 {
            return ((hi as u64) << 32) | lo, p, CodecError.None;
        }
        if step == 9 {
            return 0, pos, CodecError.InvalidHeader;
        }
    }
    return 0, pos, CodecError.InvalidHeader;
}

// Parsed SV8 chunk header: 2-byte tag, payload bounds `[payload_off..chunk_end]`, and total chunk end.
struct MpcSv8Chunk {
    tag0:        u8  = 0,
    tag1:        u8  = 0,
    chunk_off:   i64 = 0,
    payload_off: i64 = 0,
    chunk_end:   i64 = 0,
}

fn mpc_read_sv8_chunk(src: const u8[:], pos: i64, end_off: i64) -> MpcSv8Chunk, CodecError {
    var c = MpcSv8Chunk { chunk_off: pos, .. };
    let lim = if end_off >= 0 && end_off <= src.len { end_off } else { src.len };
    guard pos >= 0 && pos < lim else { return c, CodecError.NeedMoreInput; }
    guard pos + 3 <= lim else { return c, CodecError.NeedMoreInput; }

    c.tag0 = src[pos];
    c.tag1 = src[pos + 1];
    let size_u64, pay_off, verr = mpc_read_varint_u64(src[..lim], pos + 2);
    guard verr.ok() else { return c, verr; }

    let hdr_bytes = pay_off - pos;
    guard size_u64 >= (hdr_bytes as u64) && size_u64 <= 0x7FFF_FFFF_FFFF_FFFF else {
        return c, CodecError.InvalidHeader;
    }
    let size_i = size_u64 as! i64;
    guard size_i <= lim - pos else { return c, CodecError.NeedMoreInput; }

    c.payload_off = pay_off;
    c.chunk_end = pos + size_i;
    return c, CodecError.None;
}

// Parses a Musepack SV8 `"MPCK"` stream header starting from `"SH"` and scanning leading metadata chunks.
fn mpc_parse_sv8_header(src: const u8[:], dec: MpcDecoder&) -> CodecError {
    var hdr = MpcHeader { .. };
    let id3_off, id3_err = mpc_skip_id3v2(src);
    guard id3_err.ok() else { return id3_err; }
    let end_off = mpc_strip_trailing_tags(src, id3_off);
    guard end_off - id3_off >= 4 else { return CodecError.NeedMoreInput; }

    guard src[id3_off] == 'M' && src[id3_off + 1] == 'P' &&
          src[id3_off + 2] == 'C' && src[id3_off + 3] == 'K' else {
        return CodecError.InvalidMagic;
    }

    var pos = id3_off + 4;
    let sh, sh_err = mpc_read_sv8_chunk(src, pos, end_off);
    guard sh_err.ok() else { return sh_err; }
    guard sh.tag0 == 'S' && sh.tag1 == 'H' else { return CodecError.InvalidHeader; }

    let pay = src[sh.payload_off..sh.chunk_end];
    guard pay.len >= 9 else { return CodecError.InvalidHeader; }
    let want_crc = codec_read_be_u32(pay, 0);
    let got_crc = mpc_crc32(pay[4..]);
    guard want_crc == got_crc else { return CodecError.ChecksumMismatch; }

    let st_ver = pay[4];
    guard st_ver == 8 else { return CodecError.UnsupportedFormat; }

    let raw_samples, p1, e1 = mpc_read_varint_u64(pay, 5);
    guard e1.ok() else { return CodecError.InvalidHeader; }
    let beg_silence, p2, e2 = mpc_read_varint_u64(pay, p1);
    guard e2.ok() else { return CodecError.InvalidHeader; }
    guard p2 + 2 <= pay.len else { return CodecError.InvalidHeader; }

    let b0 = pay[p2];
    let b1 = pay[p2 + 1];
    let sr_idx: i64 = ((b0 >> 5) & 7);
    guard sr_idx < 4 else { return CodecError.UnsupportedSampleRate; }
    let max_band: u8 = b0 & 0x1F;
    let channels: u8 = ((b1 >> 4) & 0x0F) + 1;
    guard channels >= 1 && channels <= 2 else { return CodecError.UnsupportedChannelLayout; }
    let ms_used = ((b1 >> 3) & 1) != 0;
    let fp4: i64 = (b1 & 7);
    guard fp4 <= 6 else { return CodecError.UnsupportedBlockSize; }
    let fpp: i64 = 1 << ((fp4 * 2) as! u64);

    hdr.version = MpcVersion.Sv8;
    hdr.sample_rate = MPC_SAMPLE_RATES[sr_idx];
    hdr.channels = channels;
    hdr.max_band = max_band;
    hdr.ms_used = ms_used;
    hdr.true_gapless = true;
    hdr.frames_per_packet = fpp;
    hdr.raw_samples = raw_samples;
    hdr.beg_silence = beg_silence;
    hdr.total_frames = raw_samples;
    hdr.sh_offset = sh.chunk_off;

    // Scan leading informational metadata chunks (`RG`, `EI`, `SO`, `ST`) until first `AP`/`SE` or buffer end.
    pos = sh.chunk_end;
    dec.seek_table_len = 0;
    dec.seek_pwr = 0;
    while pos < end_off {
        let ck, c_err = mpc_read_sv8_chunk(src, pos, end_off);
        if !c_err.ok() {
            if c_err == CodecError.NeedMoreInput {
                break;
            }
            return c_err;
        }
        if ck.tag0 == 'A' && ck.tag1 == 'P' {
            break;
        }
        if ck.tag0 == 'S' && ck.tag1 == 'E' {
            break;
        }
        let cp = src[ck.payload_off..ck.chunk_end];
        if ck.tag0 == 'R' && ck.tag1 == 'G' && cp.len >= 9 {
            hdr.rg_title_gain = codec_read_be_u16(cp, 1) as! i16;
            hdr.rg_title_peak = codec_read_be_u16(cp, 3);
            hdr.rg_album_gain = codec_read_be_u16(cp, 5) as! i16;
            hdr.rg_album_peak = codec_read_be_u16(cp, 7);
            hdr.has_replay_gain = true;
        } else if ck.tag0 == 'E' && ck.tag1 == 'I' && cp.len >= 4 {
            hdr.profile = (cp[0] >> 1) & 0x7F;
            hdr.pns = (cp[0] & 1) != 0;
        } else if ck.tag0 == 'S' && ck.tag1 == 'O' && cp.len >= 1 {
            let st_rel, _, so_err = mpc_read_varint_u64(cp, 0);
            if so_err.ok() && st_rel <= 0x7FFF_FFFF_FFFF_FFFF {
                let rel = st_rel as! i64;
                let cand_so = ck.chunk_off + rel;
                let cand_sh = hdr.sh_offset + rel;
                if cand_so > hdr.sh_offset && cand_so + 2 <= end_off && src[cand_so] == 'S' && src[cand_so + 1] == 'T' {
                    hdr.st_offset = cand_so;
                } else if cand_sh > hdr.sh_offset && cand_sh < end_off {
                    hdr.st_offset = cand_sh;
                }
            }
        } else if ck.tag0 == 'S' && ck.tag1 == 'T' && cp.len >= 2 {
            mpc_parse_sv8_st_payload(cp, hdr.sh_offset, dec);
        }
        pos = ck.chunk_end;
    }

    if dec.seek_table_len == 0 && hdr.st_offset > pos && hdr.st_offset < end_off {
        let st_ck, st_err = mpc_read_sv8_chunk(src, hdr.st_offset, end_off);
        if st_err.ok() && st_ck.tag0 == 'S' && st_ck.tag1 == 'T' {
            mpc_parse_sv8_st_payload(src[st_ck.payload_off..st_ck.chunk_end], hdr.sh_offset, dec);
        }
    }

    hdr.data_offset = pos;
    dec.header = hdr;
    dec.data_end = end_off;
    return CodecError.None;
}

// Parses an SV8 `"ST"` seek-table chunk payload into `dec.seek_table_off`.
fn mpc_parse_sv8_st_payload(cp: const u8[:], sh_offset: i64, dec: MpcDecoder&) {
    if cp.len < 2 {
        return;
    }
    let cnt_u64, sp1, se1 = mpc_read_varint_u64(cp, 0);
    if !se1.ok() || sp1 >= cp.len {
        return;
    }
    dec.seek_pwr = cp[sp1] & 0x0F;
    var sp = sp1 + 1;
    var cur_off: i64 = max(0, sh_offset);
    let cnt_clamped = if cnt_u64 > (MPC_MAX_SEEKPOINTS as u64) { MPC_MAX_SEEKPOINTS } else { cnt_u64 as! i64 };
    var got: i64 = 0;
    for _ in cnt_clamped {
        let delta, next_sp, de = mpc_read_varint_u64(cp, sp);
        if !de.ok() || delta > ((0x7FFF_FFFF_FFFF_FFFF - cur_off) as u64) {
            break;
        }
        cur_off += delta as! i64;
        dec.seek_table_off[got] = cur_off as u64;
        got += 1;
        sp = next_sp;
    }
    dec.seek_table_len = got;
}

// ---- decoder lifecycle & metadata helpers ----------------------------------

// Converts a parsed `MpcHeader` into the unified `AudioStreamInfo` descriptor.
fn to_audio_info(hdr: const MpcHeader&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.Mpc,
        sample_rate:     hdr.sample_rate,
        channels:        hdr.channels,
        bits_per_sample: 32,
        total_frames:    hdr.total_frames,
    };
}

// Converts `MpcDecoder`'s parsed stream metadata into `AudioStreamInfo`.
fn to_audio_info(dec: const MpcDecoder&) -> AudioStreamInfo {
    return dec.header.to_audio_info();
}

// Flushes synthesis filterbank and frame-prediction state (for seek), preserving parsed container metadata.
fn flush(dec: MpcDecoder&) {
    dec.eos = false;
    dec.ap_chunk_off = 0;
    dec.ap_chunk_end = 0;
    dec.ap_bit_pos = 0;
    dec.ap_frame_rem = 0;
    dec.sv8_prev_mb = 0;
    dec.emitted_samples = 0;
    dec.skip_samples = dec.header.beg_silence;
    dec.rng_state = 0x55555555;
    dec.synth_v_pos[0] = 0;
    dec.synth_v_pos[1] = 0;
    for i in 64 {
        dec.res[i] = 0;
        dec.old_scf[i] = 0;
        dec.scf_valid[i] = 0;
    }
    for i in 32 {
        dec.ms_flags[i] = 0;
    }
    for i in 192 {
        dec.scf[i] = 0;
    }
    for i in 2048 {
        dec.synth_v[i] = 0.0;
    }
}

// Resets `MpcDecoder` completely to uninitialized defaults.
fn reset(dec: MpcDecoder&) {
    dec.header = MpcHeader { .. };
    dec.flush();
    dec.initialized = false;
    dec.byte_pos = 0;
    dec.data_end = -1;
    dec.sv7_bit_pos = 0;
    dec.sv7_frame_idx = 0;
    dec.seek_table_len = 0;
    dec.seek_pwr = 0;
    for i in MPC_MAX_SEEKPOINTS {
        dec.seek_table_off[i] = 0;
    }
}

// ---- sv8 bitreader, Huffman/enum decoders, and frame subband decoder --------

// Buffered MSB-first bitreader for Musepack SV8 audio packet payloads.
struct Sv8BitReader {
    byte_pos:  i64 = 0,
    bit_buf:   u64 = 0,
    bit_count: i32 = 0,
}

checkfree fn refill(r: Sv8BitReader&, src: const u8[:], end_off: i64) {
    guard end_off > 0 else { return; }
    let lim = if end_off <= src.len { end_off } else { src.len };
    let start = r.byte_pos;
    guard start >= 0 && start < lim else { return; }
    let rest = src[start..lim];
    let rlen = rest.len;
    var i: i64 = 0;
    var bb = r.bit_buf;
    var bc = r.bit_count;
    while bc <= 32 && i + 4 <= rlen {
        let w: u64 = ((rest[i] as u64) << 24)
            | ((rest[i + 1] as u64) << 16)
            | ((rest[i + 2] as u64) << 8)
            | rest[i + 3];
        bb |= w << ((32 - bc) as! u32);
        bc += 32;
        i += 4;
    }
    while bc <= 56 && i < rlen {
        bb |= (rest[i] as u64) << ((56 - bc) as! u32);
        i += 1;
        bc += 8;
    }
    r.bit_buf = bb;
    r.bit_count = bc;
    r.byte_pos = start + i;
}

fn read_u32(r: Sv8BitReader&, src: const u8[:], end_off: i64, n: i32) -> u32, bool {
    if n == 0 {
        return 0, true;
    }
    guard n > 0 && n <= 32 else { return 0, false; }
    if r.bit_count < n {
        r.refill(src, end_off);
    }
    guard r.bit_count >= n else { return 0, false; }
    let shift: u64 = (64 - n) as! u64;
    let out:   u32 = (r.bit_buf >> shift) as! u32;
    r.bit_buf <<= n as! u64;
    r.bit_count -= n;
    return out, true;
}

fn sv8_seek_abs_bit(pay_off: i64, abs_bit: i64, src: const u8[:], end_off: i64) -> Sv8BitReader, bool {
    var br = Sv8BitReader { .. };
    guard abs_bit >= 0 && pay_off >= 0 && end_off <= src.len && pay_off <= end_off else {
        return br, false;
    }
    let start_byte = pay_off + (abs_bit >> 3);
    let skip: i32 = (abs_bit & 7) as! i32;
    guard start_byte <= end_off else { return br, false; }
    br.byte_pos = start_byte;
    br.refill(src, end_off);
    if skip > 0 {
        let _, ok = br.read_u32(src, end_off, skip);
        guard ok else { return br, false; }
    }
    return br, true;
}

inline fn sv8_bit_pos(br: const Sv8BitReader&, pay_off: i64) -> i64 {
    return (br.byte_pos - pay_off) * 8 - br.bit_count;
}

// Reads a truncated-binary encoded integer in `[0, range_n)`.
fn read_tb(r: Sv8BitReader&, src: const u8[:], end_off: i64, range_n: i64) -> i64, bool {
    if range_n <= 1 {
        return 0, true;
    }
    var k: i32 = 0;
    var p: i64 = 1;
    while (p << 1) <= range_n {
        p <<= 1;
        k += 1;
    }
    let t = (p << 1) - range_n;
    let v_u, ok0 = r.read_u32(src, end_off, k);
    guard ok0 else { return 0, false; }
    var v: i64 = v_u;
    if v >= t {
        let b, ok1 = r.read_u32(src, end_off, 1);
        guard ok1 else { return 0, false; }
        v = ((v << 1) | b) - t;
    }
    guard v < range_n else { return 0, false; }
    return v, true;
}

// Cold level-2 subtable lookup for `sv8_huff_decode`.
fn sv8_huff_decode_sub(
    r:         Sv8BitReader&,
    src:       const u8[:],
    end_off:   i64,
    root_bits: i32,
    e1:        u32,
) -> i32, bool {
    guard r.bit_count > root_bits else { return 0, false; }
    r.bit_buf <<= root_bits as! u64;
    r.bit_count -= root_bits;
    let sub_w:   i32 = ((e1 >> 24) & 0x7F) as! i32;
    let sub_off: i64 = e1 & 0x00FF_FFFF;
    guard sub_w >= 1 && sub_w <= 16 else { return 0, false; }
    if r.bit_count < sub_w {
        r.refill(src, end_off);
    }
    guard r.bit_count > 0 else { return 0, false; }
    let idx2: i64 = (r.bit_buf >> ((64 - sub_w) as! u64)) as! i64;
    let tbl_idx2 = sub_off + idx2;
    guard tbl_idx2 >= 0 && tbl_idx2 < MPC_SV8_HUFF_LUT.len else { return 0, false; }
    let e2 = MPC_SV8_HUFF_LUT[tbl_idx2];
    guard (e2 & 0x8000_0000) == 0 else { return 0, false; }
    let ln2: i32 = ((e2 >> 24) & 0x7F) as! i32;
    guard ln2 > 0 && ln2 <= r.bit_count else { return 0, false; }
    r.bit_buf <<= ln2 as! u64;
    r.bit_count -= ln2;
    return (e2 & 0xFFFF) as! i32, true;
}

// Decodes one symbol from `MPC_SV8_HUFF_LUT` using MSB-first 2-level lookup.
inline fn sv8_huff_decode(
    r:         Sv8BitReader&,
    src:       const u8[:],
    end_off:   i64,
    root_off:  i64,
    root_bits: i32,
) -> i32, bool {
    if r.bit_count < 24 {
        r.refill(src, end_off);
    }
    guard r.bit_count > 0 && root_bits >= 1 && root_bits <= 16 else { return 0, false; }
    let idx1: i64 = (r.bit_buf >> ((64 - root_bits) as! u64)) as! i64;
    let tbl_idx1 = root_off + idx1;
    guard tbl_idx1 >= 0 && tbl_idx1 < MPC_SV8_HUFF_LUT.len else { return 0, false; }
    let e1 = MPC_SV8_HUFF_LUT[tbl_idx1];
    if (e1 & 0x8000_0000) == 0 {
        let ln: i32 = ((e1 >> 24) & 0x7F) as! i32;
        guard ln > 0 && ln <= r.bit_count else { return 0, false; }
        r.bit_buf <<= ln as! u64;
        r.bit_count -= ln;
        return (e1 & 0xFFFF) as! i32, true;
    }
    return r.sv8_huff_decode_sub(src, end_off, root_bits, e1);
}

// Decodes `HuffRes[0]` unary leading-zero count (`0^z 1` for `z < 16`, `0^16` without trailing `1`) mapped through `MPC_SV8_RES0_MAP`.
inline fn sv8_read_res0(r: Sv8BitReader&, src: const u8[:], end_off: i64) -> i32, bool {
    if r.bit_count < 16 {
        r.refill(src, end_off);
    }
    let avail = r.bit_count;
    guard avail > 0 else { return 0, false; }
    let top16: u32 = (r.bit_buf >> 48) as! u32;
    var z: i64 = 0;
    if top16 == 0 {
        guard avail >= 16 else { return 0, false; }
        z = 16;
        r.bit_buf <<= 16;
        r.bit_count -= 16;
    } else {
        var mask: u32 = 0x8000;
        while (top16 & mask) == 0 {
            z += 1;
            mask >>= 1;
        }
        let need: i32 = (z + 1) as! i32;
        guard need <= avail else { return 0, false; }
        r.bit_buf <<= need as! u64;
        r.bit_count -= need;
    }
    return MPC_SV8_RES0_MAP[z], true;
}

inline fn mpc_cnk(n: i64, k: i64) -> i64 {
    if k < 0 || k > n {
        return 0;
    }
    if n <= 18 {
        return MPC_CNK[n * 19 + k];
    }
    let kk = min(k, n - k);
    var res: i64 = 1;
    for i in kk {
        res = (res * (n - i)) / (i + 1);
    }
    return res;
}

// Combinatorial enum decoder shared by SV8 `Q1` (fixed `k_in >= 0`) and `MS` (`k_in < 0` reads `k`).
fn sv8_decode_enum(
    r:       Sv8BitReader&,
    src:     const u8[:],
    end_off: i64,
    dst:     u8[:],
    n:       i64,
    k_in:    i64,
) -> bool {
    var k = k_in;
    if k < 0 {
        let kd, okk = r.read_tb(src, end_off, n + 1);
        guard okk else { return false; }
        k = kd;
    }
    var defval: u8 = 0;
    if 2 * k > n {
        defval = 1;
        k = n - k;
    }
    for i in n {
        dst[i] = defval;
    }
    if k == 0 {
        return true;
    }
    let total = mpc_cnk(n, k);
    var idx, oki = r.read_tb(src, end_off, total);
    guard oki else { return false; }
    var rem = k;
    var i: i64 = 0;
    while i < n && rem > 0 {
        let c = mpc_cnk(n - 1 - i, rem);
        if idx >= c {
            idx -= c;
            dst[i] = 1 - defval;
            rem -= 1;
        }
        i += 1;
    }
    return rem == 0;
}

// Deterministic xorshift32 noise sample in `[-1.5, +1.5]` (RMS ~0.866) for SV8 PNS (`res == 17`).
inline fn mpc_pns_next(state: u32&) -> f32 {
    var x = state;
    if x == 0 {
        x = 0x55555555;
    }
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state = x;
    let s: f32 = x as! i32;
    return s * (1.5 / 2147483648.0);
}

// Decodes `36` quantized subband samples for one `(ch, band)` in SV8 into normalized floats.
fn sv8_decode_q_samples(
    br:      Sv8BitReader&,
    src:     const u8[:],
    end_off: i64,
    res_val: i32,
    rng:     u32&,
    q_vals:  f32[:],
) -> CodecError {
    if res_val == 1 {
        var flags: u8[18] = [0; 18];
        for half in 2 {
            let k, okk = br.sv8_huff_decode(src, end_off, MPC_SV8_Q1_OFF, MPC_SV8_Q1_BITS);
            guard okk else { return CodecError.InvalidHuffmanCode; }
            guard br.sv8_decode_enum(src, end_off, flags[..], 18, k) else {
                return CodecError.NeedMoreInput;
            }
            let base_s = half * 18;
            for s in 18 {
                if flags[s] != 0 {
                    let sb, oks = br.read_u32(src, end_off, 1);
                    guard oks else { return CodecError.NeedMoreInput; }
                    q_vals[base_s + s] = if sb != 0 { 1.0 } else { -1.0 };
                } else {
                    q_vals[base_s + s] = 0.0;
                }
            }
        }
        return CodecError.None;
    }
    if res_val == 2 {
        var ctx: i64 = 0;
        for j in 12 {
            var sym: i32 = 0;
            if ctx == 0 {
                let tc, okt = br.read_u32(src, end_off, 1);
                guard okt else { return CodecError.NeedMoreInput; }
                let off = if tc == 0 { MPC_SV8_Q2_0_OFF } else { MPC_SV8_Q2_1_OFF };
                let bits = if tc == 0 { MPC_SV8_Q2_0_BITS } else { MPC_SV8_Q2_1_BITS };
                let s, oks = br.sv8_huff_decode(src, end_off, off, bits);
                guard oks else { return CodecError.InvalidHuffmanCode; }
                sym = s;
            } else {
                let s, oks = br.sv8_huff_decode(src, end_off, MPC_SV8_Q2_B_OFF, MPC_SV8_Q2_B_BITS);
                guard oks else { return CodecError.InvalidHuffmanCode; }
                sym = s;
            }
            guard sym >= 0 && sym < 125 else { return CodecError.CorruptedBitstream; }
            let d0_u = (sym * 41) >> 10;
            let rem5 = sym - d0_u * 25;
            let d1_u = (rem5 * 52) >> 8;
            let d2_u = rem5 - d1_u * 5;
            let d0 = d0_u - 2;
            let d1 = d1_u - 2;
            let d2 = d2_u - 2;
            q_vals[j * 3] = d0;
            q_vals[j * 3 + 1] = d1;
            q_vals[j * 3 + 2] = d2;
            let s_abs = abs(d0) + abs(d1) + abs(d2);
            if ctx == 0 {
                if s_abs == 0 {
                    ctx = 1;
                }
            } else if s_abs >= 3 {
                ctx = 0;
            }
        }
        return CodecError.None;
    }
    if res_val == 3 {
        for j in 18 {
            let sym, oks = br.sv8_huff_decode(src, end_off, MPC_SV8_Q3_OFF, MPC_SV8_Q3_BITS);
            guard oks else { return CodecError.InvalidHuffmanCode; }
            guard sym >= 0 && sym < 49 else { return CodecError.CorruptedBitstream; }
            let q = (sym * 37) >> 8;
            let r = sym - q * 7;
            q_vals[j * 2] = q - 3;
            q_vals[j * 2 + 1] = r - 3;
        }
        return CodecError.None;
    }
    if res_val == 4 {
        for j in 18 {
            let sym, oks = br.sv8_huff_decode(src, end_off, MPC_SV8_Q4_OFF, MPC_SV8_Q4_BITS);
            guard oks else { return CodecError.InvalidHuffmanCode; }
            guard sym >= 0 && sym < 81 else { return CodecError.CorruptedBitstream; }
            let q = (sym * 57) >> 9;
            let r = sym - q * 9;
            q_vals[j * 2] = q - 4;
            q_vals[j * 2 + 1] = r - 4;
        }
        return CodecError.None;
    }
    if res_val >= 5 && res_val <= 8 {
        var off = MPC_SV8_Q5_OFF;
        var bits = MPC_SV8_Q5_BITS;
        var mid: i32 = 7;
        if res_val == 6 {
            off = MPC_SV8_Q6_OFF;
            bits = MPC_SV8_Q6_BITS;
            mid = 15;
        } else if res_val == 7 {
            off = MPC_SV8_Q7_OFF;
            bits = MPC_SV8_Q7_BITS;
            mid = 31;
        } else if res_val == 8 {
            off = MPC_SV8_Q8_OFF;
            bits = MPC_SV8_Q8_BITS;
            mid = 63;
        }
        for j in MPC_SLOTS {
            let sym, oks = br.sv8_huff_decode(src, end_off, off, bits);
            guard oks else { return CodecError.InvalidHuffmanCode; }
            q_vals[j] = sym - mid;
        }
        return CodecError.None;
    }
    if res_val >= 9 && res_val <= 15 {
        let extra: i32 = res_val - 9;
        let bias:  i32 = (1 << (extra as! u64)) - 1;
        let scale: i32 = 1 << (extra as! u64);
        for j in MPC_SLOTS {
            let msb, okm = br.sv8_huff_decode(src, end_off, MPC_SV8_Q9UP_OFF, MPC_SV8_Q9UP_BITS);
            guard okm else { return CodecError.InvalidHuffmanCode; }
            let lsb, okl = br.read_u32(src, end_off, extra);
            guard okl else { return CodecError.NeedMoreInput; }
            let q = ((msb - 128) * scale) + (lsb as! i32) - bias;
            q_vals[j] = q;
        }
        return CodecError.None;
    }
    if res_val == 17 {
        for j in MPC_SLOTS {
            q_vals[j] = mpc_pns_next(rng);
        }
        return CodecError.None;
    }
    return CodecError.CorruptedBitstream;
}

// Decodes one Musepack SV8 audio frame (`36` subband slots) starting at `dec.ap_bit_pos` inside
// `src[pay_off..end_off]` into `sb_buf[0..2304]`. Returns next bit offset inside `pay_off..end_off`.
fn mpc_sv8_decode_frame_sb(
    dec:         MpcDecoder&,
    src:         const u8[:],
    pay_off:     i64,
    end_off:     i64,
    first_in_ap: bool,
    sb_buf:      f32[:],
) -> i64, CodecError {
    guard sb_buf.len >= MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES else {
        return dec.ap_bit_pos, CodecError.OutputBufferTooSmall;
    }
    var br, ok_br = sv8_seek_abs_bit(pay_off, dec.ap_bit_pos, src, end_off);
    guard ok_br else { return dec.ap_bit_pos, CodecError.NeedMoreInput; }

    if first_in_ap {
        for i in 64 {
            dec.scf_valid[i] = 0;
        }
    }

    var mb: i64 = 0;
    if first_in_ap {
        let mb_u, okm = br.read_tb(src, end_off, (dec.header.max_band as i64) + 3);
        guard okm else { return dec.ap_bit_pos, CodecError.NeedMoreInput; }
        mb = mb_u;
    } else {
        let dm, okdm = br.sv8_huff_decode(src, end_off, MPC_SV8_BANDS_OFF, MPC_SV8_BANDS_BITS);
        guard okdm else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
        mb = dec.sv8_prev_mb + dm - 16;
    }
    guard mb >= 0 && mb <= MPC_SUBBANDS else {
        return dec.ap_bit_pos, CodecError.CorruptedBitstream;
    }
    dec.sv8_prev_mb = mb;
    if mb == 0 {
        for i in 64 {
            dec.res[i] = 0;
        }
        for i in MPC_SUBBANDS {
            dec.ms_flags[i] = 0;
        }
        return sv8_bit_pos(br, pay_off), CodecError.None;
    }

    // 1. Subband resolutions (`b = mb - 1` down to `0`, `ch = 0..1` even for mono).
    for ch in 2 {
        let r0, okr = br.sv8_read_res0(src, end_off);
        guard okr else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
        dec.res[(mb - 1) * 2 + ch] = r0;
    }
    for step in 1..mb {
        let b = (mb - 1) - step;
        for ch in 2 {
            let prev_r = dec.res[(b + 1) * 2 + ch];
            var r_val: i32 = 0;
            if prev_r < 3 || prev_r == 17 {
                let d0, okd = br.sv8_read_res0(src, end_off);
                guard okd else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
                guard prev_r >= 0 && prev_r < 18 && d0 >= 0 && d0 < 18 else {
                    return dec.ap_bit_pos, CodecError.CorruptedBitstream;
                }
                let pos = MPC_SV8_RES_RING_POS[prev_r];
                let dpos = MPC_SV8_RES_RING_POS[d0];
                guard pos >= 0 && dpos >= 0 else { return dec.ap_bit_pos, CodecError.CorruptedBitstream; }
                var np = pos + dpos;
                if np >= 17 {
                    np -= 17;
                }
                guard np >= 0 && np < 17 else { return dec.ap_bit_pos, CodecError.CorruptedBitstream; }
                r_val = MPC_SV8_RES_RING[np];
            } else {
                let sym, oks = br.sv8_huff_decode(src, end_off, MPC_SV8_RES1_OFF, MPC_SV8_RES1_BITS);
                guard oks else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
                guard prev_r >= 0 && prev_r < 18 else { return dec.ap_bit_pos, CodecError.CorruptedBitstream; }
                let pos = MPC_SV8_RES_RING_POS[prev_r];
                guard pos >= 0 else { return dec.ap_bit_pos, CodecError.CorruptedBitstream; }
                var np = pos + sym - 16;
                if np < 0 {
                    np += 17;
                } else if np >= 17 {
                    np -= 17;
                }
                guard np >= 0 && np < 17 else { return dec.ap_bit_pos, CodecError.CorruptedBitstream; }
                r_val = MPC_SV8_RES_RING[np];
            }
            guard r_val >= 0 && r_val <= 17 && r_val != 16 else {
                return dec.ap_bit_pos, CodecError.CorruptedBitstream;
            }
            dec.res[b * 2 + ch] = r_val;
        }
    }
    for b in mb..MPC_SUBBANDS {
        dec.res[b * 2] = 0;
        dec.res[b * 2 + 1] = 0;
    }

    // 2. Mid/side stereo bitmap (`MS`) immediately after `res` when enabled.
    if dec.header.ms_used {
        guard br.sv8_decode_enum(src, end_off, dec.ms_flags[..mb], mb, -1) else {
            return dec.ap_bit_pos, CodecError.NeedMoreInput;
        }
    } else {
        for b in mb {
            dec.ms_flags[b] = 0;
        }
    }
    for b in mb..MPC_SUBBANDS {
        dec.ms_flags[b] = 0;
    }

    // 3. Scale-factor coding pattern (`SCFI`) per band.
    var scfi_arr: u8[64] = [0; 64];
    for b in mb {
        let has_l = dec.res[b * 2] != 0;
        let has_r = dec.res[b * 2 + 1] != 0;
        if has_l && has_r {
            let sym, ok2 = br.sv8_huff_decode(src, end_off, MPC_SV8_SCFI2_OFF, MPC_SV8_SCFI2_BITS);
            guard ok2 else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
            scfi_arr[b * 2] = ((sym >> 2) & 3) as! u8;
            scfi_arr[b * 2 + 1] = (sym & 3) as! u8;
        } else if has_l {
            let sym, ok1 = br.sv8_huff_decode(src, end_off, MPC_SV8_SCFI1_OFF, MPC_SV8_SCFI1_BITS);
            guard ok1 else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
            scfi_arr[b * 2] = (sym & 3) as! u8;
        } else if has_r {
            let sym, ok1 = br.sv8_huff_decode(src, end_off, MPC_SV8_SCFI1_OFF, MPC_SV8_SCFI1_BITS);
            guard ok1 else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
            scfi_arr[b * 2 + 1] = (sym & 3) as! u8;
        }
    }

    // 4. Scalefactors (`SCF`: band outer, channel inner; 7-bit raw on frame 0 `k == 0`, DSCF otherwise).
    for b in mb {
        for ch in 2 {
            let idx = b * 2 + ch;
            if dec.res[idx] == 0 {
                continue;
            }
            let scfi:  i64 = scfi_arr[idx];
            let count: i64 = if scfi == 0 { 1 } else if scfi == 3 { 3 } else { 2 };
            var vals: i32[3] = [0; 3];
            var prev_scf = dec.old_scf[idx];
            for k in count {
                var cur: i32 = 0;
                if dec.scf_valid[idx] == 0 && k == 0 {
                    let raw7, ok7 = br.read_u32(src, end_off, 7);
                    guard ok7 else { return dec.ap_bit_pos, CodecError.NeedMoreInput; }
                    cur = raw7 as! i32;
                    dec.scf_valid[idx] = 1;
                } else {
                    let d_off = if k == 0 { MPC_SV8_DSCF_INTER_OFF } else { MPC_SV8_DSCF_INTRA_OFF };
                    let d_bits = if k == 0 { MPC_SV8_DSCF_INTER_BITS } else { MPC_SV8_DSCF_INTRA_BITS };
                    let sym, okd = br.sv8_huff_decode(src, end_off, d_off, d_bits);
                    guard okd else { return dec.ap_bit_pos, CodecError.InvalidHuffmanCode; }
                    var delta: i32 = 0;
                    if sym == 255 {
                        let raw6, ok6 = br.read_u32(src, end_off, 6);
                        guard ok6 else { return dec.ap_bit_pos, CodecError.NeedMoreInput; }
                        let rv: i32 = raw6 as! i32;
                        delta = if rv < 32 { rv + 33 } else { rv - 95 };
                    } else {
                        delta = sym - 64;
                    }
                    cur = (prev_scf + delta) & 127;
                }
                prev_scf = cur;
                vals[k] = cur;
            }
            dec.old_scf[idx] = prev_scf;
            let sbase = idx * 3;
            if scfi == 0 {
                dec.scf[sbase] = vals[0];
                dec.scf[sbase + 1] = vals[0];
                dec.scf[sbase + 2] = vals[0];
            } else if scfi == 1 {
                dec.scf[sbase] = vals[0];
                dec.scf[sbase + 1] = vals[0];
                dec.scf[sbase + 2] = vals[1];
            } else if scfi == 2 {
                dec.scf[sbase] = vals[0];
                dec.scf[sbase + 1] = vals[1];
                dec.scf[sbase + 2] = vals[1];
            } else {
                dec.scf[sbase] = vals[0];
                dec.scf[sbase + 1] = vals[1];
                dec.scf[sbase + 2] = vals[2];
            }
        }
    }

    // 5. Quantized subband samples (`band` outer, `ch` inner) + dequantize.
    var q_vals: f32[36] = [0.0; 36];
    for b in mb {
        for ch in 2 {
            let ch_off = ch * MPC_FRAME_SAMPLES;
            let idx = b * 2 + ch;
            let r = dec.res[idx];
            if r == 0 {
                continue;
            }
            let qerr = sv8_decode_q_samples(br, src, end_off, r, dec.rng_state, q_vals[..]);
            guard qerr.ok() else { return dec.ap_bit_pos, qerr; }

            let sbase = idx * 3;
            guard r >= 0 && r < MPC_CC.len else { return dec.ap_bit_pos, CodecError.CorruptedBitstream; }
            let cc = if r == 17 { 1.0 } else { MPC_CC[r] };
            let g0 = cc * MPC_SCF[clamp(dec.scf[sbase] + MPC_SCF_BIAS_SV8, 0, 143)];
            let g1 = cc * MPC_SCF[clamp(dec.scf[sbase + 1] + MPC_SCF_BIAS_SV8, 0, 143)];
            let g2 = cc * MPC_SCF[clamp(dec.scf[sbase + 2] + MPC_SCF_BIAS_SV8, 0, 143)];
            for s in 12 {
                sb_buf[ch_off + s * MPC_SUBBANDS + b] = q_vals[s] * g0;
            }
            for s in 12..24 {
                sb_buf[ch_off + s * MPC_SUBBANDS + b] = q_vals[s] * g1;
            }
            for s in 24..36 {
                sb_buf[ch_off + s * MPC_SUBBANDS + b] = q_vals[s] * g2;
            }
        }
    }

    // 6. Mid-side stereo reconstruction (`L = M + S`, `R = M - S`).
    if dec.header.channels == 2 && dec.header.ms_used {
        for b in mb {
            if dec.ms_flags[b] != 0 {
                for s in MPC_SLOTS {
                    let off = s * MPC_SUBBANDS + b;
                    let m = sb_buf[off];
                    let side = sb_buf[MPC_FRAME_SAMPLES + off];
                    sb_buf[off] = m + side;
                    sb_buf[MPC_FRAME_SAMPLES + off] = m - side;
                }
            }
        }
    }

    return sv8_bit_pos(br, pay_off), CodecError.None;
}

// ---- public Musepack decoder API (`MpcDecoder`, `mpc_init`, `seek`, `decode_chunk`) ----

// Initializes an existing `MpcDecoder` from a Musepack SV7 (`MP+`) or SV8 (`MPCK`) byte stream,
// skipping optional leading ID3v2 and trailing APEv2/ID3v1 tags.
//
// Example:
//   var dec = kometa_codec::MpcDecoder { .. };
//   let err = dec.init(mpc_bytes);
fn init(dec: MpcDecoder&, src: const u8[:]) -> CodecError {
    dec.reset();
    let id3_off, id3_err = mpc_skip_id3v2(src);
    if !id3_err.ok() {
        return id3_err;
    }
    guard id3_off + 4 <= src.len else { return CodecError.NeedMoreInput; }

    if src[id3_off] == 'M' && src[id3_off + 1] == 'P' && src[id3_off + 2] == 'C' && src[id3_off + 3] == 'K' {
        let sv8_err = mpc_parse_sv8_header(src, dec);
        if !sv8_err.ok() {
            dec.reset();
            return sv8_err;
        }
        dec.initialized = true;
        dec.skip_samples = dec.header.beg_silence;
        dec.byte_pos = dec.header.data_offset;
        return CodecError.None;
    }

    if src[id3_off] == 'M' && src[id3_off + 1] == 'P' && src[id3_off + 2] == '+' {
        let hdr, sv7_err = mpc_parse_sv7_header(src);
        if !sv7_err.ok() {
            dec.reset();
            return sv7_err;
        }
        dec.header = hdr;
        dec.data_end = mpc_strip_trailing_tags(src, hdr.data_offset);
        dec.initialized = true;
        dec.byte_pos = hdr.data_offset;
        dec.sv7_bit_pos = 8;
        dec.sv7_frame_idx = 0;
        return CodecError.None;
    }

    return CodecError.InvalidMagic;
}

// Allocates and initializes a new `MpcDecoder` from `src`.
//
// Example:
//   let dec, err = kometa_codec::mpc_init(mpc_bytes);
fn mpc_init(src: const u8[:]) -> MpcDecoder, CodecError {
    var dec = MpcDecoder { .. };
    let err = dec.init(src);
    return dec, err;
}

// Seeks `dec` inside `src` to a frame/packet boundary at or before output sample `target_frame`,
// returning `(byte_off, landed_sample, err)`. Resets synthesis filterbank and prediction state.
//
// Example:
//   let off, landed, err = dec.seek_to_frame(mpc_bytes, 48000);
fn seek_to_frame(dec: MpcDecoder&, src: const u8[:], target_frame: u64) -> i64, u64, CodecError {
    guard dec.initialized else { return 0, 0, CodecError.InvalidHeader; }
    var target = target_frame;
    if dec.header.total_frames > 0 && target > dec.header.total_frames {
        target = dec.header.total_frames;
    }

    if dec.header.version == MpcVersion.Sv8 {
        if target == 0 {
            dec.flush();
            dec.byte_pos = dec.header.data_offset;
            return dec.byte_pos, 0, CodecError.None;
        }
        let end_off = mpc_strip_trailing_tags(src, dec.header.data_offset);
        if dec.header.total_frames > 0 && target == dec.header.total_frames {
            dec.flush();
            dec.eos = true;
            dec.emitted_samples = dec.header.total_frames;
            return end_off, target, CodecError.None;
        }
        let fpp = dec.header.frames_per_packet;
        let pkt_samples: u64 = (fpp * MPC_FRAME_SAMPLES) as! u64;
        let raw_target = target + dec.header.beg_silence;
        let target_ap = raw_target / pkt_samples;
        guard target_ap <= 0x7FFF_FFFF_FFFF_FFFF else { return 0, 0, CodecError.NeedMoreInput; }
        let target_ap_i = target_ap as! i64;
        var scan_off = dec.header.data_offset;
        var cur_ap: i64 = 0;

        if dec.seek_table_len > 0 {
            let shift: u32 = dec.seek_pwr;
            let st_idx = min((target_ap >> shift) as! i64, dec.seek_table_len - 1);
            let cand: i64 = dec.seek_table_off[st_idx] as! i64;
            if cand >= dec.header.data_offset && cand + 2 <= end_off && src[cand] == 'A' && src[cand + 1] == 'P' {
                scan_off = cand;
                cur_ap = st_idx << shift;
            }
        }

        var pos = scan_off;
        while pos < end_off {
            let ck, cerr = mpc_read_sv8_chunk(src, pos, end_off);
            if !cerr.ok() {
                return 0, 0, cerr;
            }
            if ck.tag0 == 'S' && ck.tag1 == 'E' {
                break;
            }
            if ck.tag0 == 'A' && ck.tag1 == 'P' {
                if cur_ap == target_ap_i {
                    let landed_raw = target_ap * pkt_samples;
                    let landed = if landed_raw > dec.header.beg_silence { landed_raw - dec.header.beg_silence } else { 0 };
                    dec.flush();
                    dec.skip_samples = if dec.header.beg_silence > landed_raw { dec.header.beg_silence - landed_raw } else { 0 };
                    dec.emitted_samples = landed;
                    dec.byte_pos = ck.chunk_off;
                    dec.ap_chunk_off = ck.payload_off;
                    dec.ap_chunk_end = ck.chunk_end;
                    dec.ap_bit_pos = 0;
                    dec.ap_frame_rem = fpp;
                    return dec.byte_pos, landed, CodecError.None;
                }
                cur_ap += 1;
            }
            pos = ck.chunk_end;
        }
        return 0, 0, CodecError.NeedMoreInput;
    }

    if dec.header.version == MpcVersion.Sv7 {
        if target == 0 {
            dec.flush();
            dec.byte_pos = dec.header.data_offset;
            dec.sv7_bit_pos = 8;
            dec.sv7_frame_idx = 0;
            return dec.byte_pos, 0, CodecError.None;
        }
        let end_off = mpc_strip_trailing_tags(src, dec.header.data_offset);
        if dec.header.total_frames > 0 && target == dec.header.total_frames {
            dec.flush();
            dec.eos = true;
            dec.emitted_samples = dec.header.total_frames;
            return end_off, target, CodecError.None;
        }
        let target_fidx = target / (MPC_FRAME_SAMPLES as u64);
        guard dec.header.frame_count == 0 || target_fidx < dec.header.frame_count else {
            return 0, 0, CodecError.InvalidHeader;
        }
        let total_bits = (end_off - dec.header.data_offset) * 8;
        guard total_bits >= 8 && target_fidx <= ((total_bits / 20) as u64) else {
            return 0, 0, CodecError.NeedMoreInput;
        }
        let target_fidx_i = target_fidx as! i64;
        var cur_bit: i64 = 8;
        for _ in target_fidx_i {
            let br_tmp, ok_s = sv7_seek_abs_bit(dec.header.data_offset, cur_bit, src, end_off);
            var br = br_tmp;
            guard ok_s else { return 0, 0, CodecError.NeedMoreInput; }
            let fl_u, ok_f = br.read_u32(src, end_off, 20);
            guard ok_f else { return 0, 0, CodecError.NeedMoreInput; }
            let next_bit = cur_bit + 20 + fl_u;
            guard next_bit <= total_bits else { return 0, 0, CodecError.NeedMoreInput; }
            cur_bit = next_bit;
        }
        let landed = target_fidx * (MPC_FRAME_SAMPLES as u64);
        dec.flush();
        dec.byte_pos = dec.header.data_offset + (cur_bit >> 3);
        dec.sv7_bit_pos = cur_bit;
        dec.sv7_frame_idx = target_fidx;
        dec.emitted_samples = landed;
        return dec.byte_pos, landed, CodecError.None;
    }

    return 0, 0, CodecError.InvalidHeader;
}

// Advances `dec` in SV8 container stream to the next non-empty `"AP"` audio packet starting from `dec.byte_pos`.
// Returns `(found_ap, is_eos, err)`.
fn mpc_sv8_next_ap(dec: MpcDecoder&, src: const u8[:]) -> bool, bool, CodecError {
    var cur = dec.byte_pos;
    let end_off = mpc_strip_trailing_tags(src, dec.header.data_offset);
    while cur < end_off {
        let ck, cerr = mpc_read_sv8_chunk(src, cur, end_off);
        if !cerr.ok() {
            return false, false, cerr;
        }
        if ck.tag0 == 'S' && ck.tag1 == 'E' {
            dec.byte_pos = ck.chunk_end;
            dec.eos = true;
            return false, true, CodecError.None;
        }
        if ck.tag0 == 'A' && ck.tag1 == 'P' {
            guard ck.payload_off < ck.chunk_end else { return false, false, CodecError.CorruptedBitstream; }
            dec.byte_pos = ck.chunk_off;
            dec.ap_chunk_off = ck.payload_off;
            dec.ap_chunk_end = ck.chunk_end;
            dec.ap_bit_pos = 0;
            dec.ap_frame_rem = dec.header.frames_per_packet;
            return true, false, CodecError.None;
        }
        cur = ck.chunk_end;
    }
    dec.byte_pos = cur;
    if dec.header.total_frames == 0 || dec.emitted_samples >= dec.header.total_frames {
        dec.eos = true;
        return false, true, CodecError.None;
    }
    return false, false, CodecError.NeedMoreInput;
}

// Decodes one SV7 or SV8 frame into zero-initialized `sb_buf`. Returns `(raw_n, is_eos, err)`.
fn mpc_decode_one_frame_sb(
    dec:     MpcDecoder&,
    src:     const u8[:],
    sv7_end: i64,
    sb_buf:  f32[:],
) -> i64, bool, CodecError {
    if dec.header.version == MpcVersion.Sv7 {
        if dec.header.frame_count > 0 && dec.sv7_frame_idx >= dec.header.frame_count {
            dec.eos = true;
            return 0, true, CodecError.None;
        }
        let next_bit, ferr = dec.mpc_sv7_decode_frame_sb(src, sv7_end, sb_buf);
        if !ferr.ok() {
            return 0, false, ferr;
        }
        dec.sv7_bit_pos = next_bit;
        dec.sv7_frame_idx += 1;
        dec.byte_pos = dec.header.data_offset + (dec.sv7_bit_pos >> 3);
        let raw_n: i64 = if dec.header.true_gapless && dec.header.frame_count > 0 && dec.sv7_frame_idx == dec.header.frame_count {
            dec.header.last_frame_samples
        } else {
            MPC_FRAME_SAMPLES
        };
        return raw_n, false, CodecError.None;
    }
    if dec.header.version == MpcVersion.Sv8 {
        if dec.ap_frame_rem <= 0 {
            let _, is_eos, aerr = dec.mpc_sv8_next_ap(src);
            if !aerr.ok() {
                return 0, false, aerr;
            }
            if is_eos {
                return 0, true, CodecError.None;
            }
        }
        let is_first = dec.ap_frame_rem == dec.header.frames_per_packet;
        let next_bit, serr = dec.mpc_sv8_decode_frame_sb(
            src,
            dec.ap_chunk_off,
            dec.ap_chunk_end,
            is_first,
            sb_buf,
        );
        if !serr.ok() {
            return 0, false, serr;
        }
        dec.ap_bit_pos = next_bit;
        dec.ap_frame_rem -= 1;
        if dec.ap_frame_rem == 0 {
            dec.byte_pos = dec.ap_chunk_end;
            dec.ap_bit_pos = 0;
        }
        return MPC_FRAME_SAMPLES, false, CodecError.None;
    }
    return 0, false, CodecError.InvalidHeader;
}

// Slow path for `decode_chunk` when `dec.skip_samples > 0` (gapless trim / seek).
// Saves the full `synth_v` ring because skipped frames mutate filterbank state before loop exit.
fn decode_chunk_skip(dec: MpcDecoder&, src: const u8[:], out_interleaved_f32: f32[:], channels: i64) -> DecodeResult {
    let entry_ckpt = mpc_save_cursor(dec);
    var committed = false;
    defer if !committed {
        mpc_restore_cursor(dec, entry_ckpt);
    }
    let sv7_end = if dec.header.version == MpcVersion.Sv7 {
        mpc_strip_trailing_tags(src, dec.header.data_offset)
    } else {
        src.len
    };
    var sb_buf:    f32[MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES] = [0.0; MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES];
    var frame_pcm: f32[MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES] = [0.0; MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES];

    while true {
        if dec.header.total_frames > 0 && dec.emitted_samples >= dec.header.total_frames {
            dec.eos = true;
            dec.ap_frame_rem = 0;
            committed = true;
            return DecodeResult {
                bytes_consumed: max(0, dec.byte_pos - entry_ckpt.frame.byte_pos),
                frames_written: 0,
                err:            CodecError.None,
            };
        }
        let raw_n, is_eos, ferr = dec.mpc_decode_one_frame_sb(src, sv7_end, sb_buf[..]);
        if !ferr.ok() {
            return DecodeResult { err: ferr };
        }
        if is_eos {
            committed = true;
            return DecodeResult {
                bytes_consumed: max(0, dec.byte_pos - entry_ckpt.frame.byte_pos),
                frames_written: 0,
                err:            CodecError.None,
            };
        }
        let active_bands: i64 = if dec.header.version == MpcVersion.Sv8 {
            dec.sv8_prev_mb
        } else {
            (dec.header.max_band as i64) + 1
        };
        for ch in channels {
            var vp = dec.synth_v_pos[ch];
            mpc_synth_polyphase(
                sb_buf[ch * MPC_FRAME_SAMPLES..(ch + 1) * MPC_FRAME_SAMPLES],
                dec.synth_v[ch * MPC_SYNTH_RING_LEN..(ch + 1) * MPC_SYNTH_RING_LEN],
                vp,
                frame_pcm[..],
                ch,
                channels,
                active_bands,
            );
            dec.synth_v_pos[ch] = vp;
        }
        let drop_u = min(raw_n as u64, dec.skip_samples);
        let drop: i64 = drop_u as! i64;
        dec.skip_samples -= drop_u;
        let avail = raw_n - drop;
        if avail <= 0 {
            for i in (MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES) {
                sb_buf[i] = 0.0;
            }
            continue;
        }
        var take = avail;
        if dec.header.total_frames > 0 {
            let rem_out = dec.header.total_frames - dec.emitted_samples;
            if (take as u64) > rem_out {
                take = rem_out as! i64;
            }
        }
        if take <= 0 {
            dec.eos = true;
            dec.ap_frame_rem = 0;
            committed = true;
            return DecodeResult {
                bytes_consumed: max(0, dec.byte_pos - entry_ckpt.frame.byte_pos),
                frames_written: 0,
                err:            CodecError.None,
            };
        }
        let need_f32 = take * channels;
        guard out_interleaved_f32.len >= need_f32 else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let start_f32 = drop * channels;
        out_interleaved_f32[..need_f32].copy_from(frame_pcm[start_f32..start_f32 + need_f32]);
        dec.emitted_samples += take as u64;
        if dec.header.total_frames > 0 && dec.emitted_samples >= dec.header.total_frames {
            dec.eos = true;
            dec.ap_frame_rem = 0;
        }
        committed = true;
        return DecodeResult {
            bytes_consumed: max(0, dec.byte_pos - entry_ckpt.frame.byte_pos),
            frames_written: take,
            err:            CodecError.None,
        };
    }
    return DecodeResult { err: CodecError.None };
}

// Decodes the next Musepack audio frame from `src` into interleaved `f32` PCM (`out_interleaved_f32`).
// Enforces SV7 `last_frame_samples` / SV8 `beg_silence` + `raw_samples` gapless trimming and rolls
// back full decoder state transactionally on any error (including `OutputBufferTooSmall`).
//
// Example:
//   let res = dec.decode_chunk(mpc_bytes, out_pcm[..]);
fn decode_chunk(dec: MpcDecoder&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    guard dec.initialized else { return DecodeResult { err: CodecError.InvalidHeader }; }
    if dec.eos {
        return DecodeResult { err: CodecError.None };
    }
    let channels: i64 = dec.header.channels;
    guard channels == 1 || channels == 2 else {
        return DecodeResult { err: CodecError.UnsupportedChannelLayout };
    }
    guard out_interleaved_f32.len >= channels else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }
    if dec.header.total_frames > 0 && dec.emitted_samples >= dec.header.total_frames {
        dec.eos = true;
        dec.ap_frame_rem = 0;
        return DecodeResult { err: CodecError.None };
    }
    if dec.skip_samples > 0 {
        return dec.decode_chunk_skip(src, out_interleaved_f32, channels);
    }

    // Fast path (`skip_samples == 0`): exactly one frame decoded, and `synth_v` is not touched
    // until bitstream decoding and output-buffer validation succeed.
    let entry_ckpt = mpc_save_frame_cursor(dec);
    var committed = false;
    defer if !committed {
        mpc_restore_frame_cursor(dec, entry_ckpt);
    }
    let sv7_end = if dec.header.version == MpcVersion.Sv7 {
        mpc_strip_trailing_tags(src, dec.header.data_offset)
    } else {
        src.len
    };
    var sb_buf: f32[MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES] = [0.0; MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES];
    let raw_n, is_eos, ferr = dec.mpc_decode_one_frame_sb(src, sv7_end, sb_buf[..]);
    if !ferr.ok() {
        return DecodeResult { err: ferr };
    }
    if is_eos {
        committed = true;
        return DecodeResult {
            bytes_consumed: max(0, dec.byte_pos - entry_ckpt.byte_pos),
            frames_written: 0,
            err:            CodecError.None,
        };
    }

    var take = raw_n;
    if dec.header.total_frames > 0 {
        let rem_out = dec.header.total_frames - dec.emitted_samples;
        if (take as u64) > rem_out {
            take = rem_out as! i64;
        }
    }
    if take <= 0 {
        dec.eos = true;
        dec.ap_frame_rem = 0;
        committed = true;
        return DecodeResult {
            bytes_consumed: max(0, dec.byte_pos - entry_ckpt.byte_pos),
            frames_written: 0,
            err:            CodecError.None,
        };
    }

    let need_f32 = take * channels;
    guard out_interleaved_f32.len >= need_f32 else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }
    let active_bands: i64 = if dec.header.version == MpcVersion.Sv8 {
        dec.sv8_prev_mb
    } else {
        (dec.header.max_band as i64) + 1
    };
    if take == MPC_FRAME_SAMPLES {
        for ch in channels {
            var vp = dec.synth_v_pos[ch];
            mpc_synth_polyphase(
                sb_buf[ch * MPC_FRAME_SAMPLES..(ch + 1) * MPC_FRAME_SAMPLES],
                dec.synth_v[ch * MPC_SYNTH_RING_LEN..(ch + 1) * MPC_SYNTH_RING_LEN],
                vp,
                out_interleaved_f32,
                ch,
                channels,
                active_bands,
            );
            dec.synth_v_pos[ch] = vp;
        }
    } else {
        var frame_pcm: f32[MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES] = [0.0; MPC_MAX_CHANNELS * MPC_FRAME_SAMPLES];
        for ch in channels {
            var vp = dec.synth_v_pos[ch];
            mpc_synth_polyphase(
                sb_buf[ch * MPC_FRAME_SAMPLES..(ch + 1) * MPC_FRAME_SAMPLES],
                dec.synth_v[ch * MPC_SYNTH_RING_LEN..(ch + 1) * MPC_SYNTH_RING_LEN],
                vp,
                frame_pcm[..],
                ch,
                channels,
                active_bands,
            );
            dec.synth_v_pos[ch] = vp;
        }
        out_interleaved_f32[..need_f32].copy_from(frame_pcm[..need_f32]);
    }
    dec.emitted_samples += take as u64;
    if dec.header.total_frames > 0 && dec.emitted_samples >= dec.header.total_frames {
        dec.eos = true;
        dec.ap_frame_rem = 0;
    }
    committed = true;
    return DecodeResult {
        bytes_consumed: max(0, dec.byte_pos - entry_ckpt.byte_pos),
        frames_written: take,
        err:            CodecError.None,
    };
}

// Snapshot of `MpcDecoder` bitstream cursor and prediction state (excluding `synth_v`).
struct MpcFrameCheckpoint {
    eos:             bool     = false,
    byte_pos:        i64      = 0,
    sv7_bit_pos:     i64      = 0,
    sv7_frame_idx:   u64      = 0,
    ap_chunk_off:    i64      = 0,
    ap_chunk_end:    i64      = 0,
    ap_bit_pos:      i64      = 0,
    ap_frame_rem:    i64      = 0,
    sv8_prev_mb:     i64      = 0,
    emitted_samples: u64      = 0,
    skip_samples:    u64      = 0,
    rng_state:       u32      = 0x55555555,
    res:             i32[64]  = [0; 64],
    ms_flags:        u8[32]   = [0; 32],
    old_scf:         i32[64]  = [0; 64],
    scf_valid:       u8[64]   = [0; 64],
    scf:             i32[192] = [0; 192],
}

fn mpc_save_frame_cursor(dec: const MpcDecoder&) -> MpcFrameCheckpoint {
    return MpcFrameCheckpoint {
        eos:             dec.eos,
        byte_pos:        dec.byte_pos,
        sv7_bit_pos:     dec.sv7_bit_pos,
        sv7_frame_idx:   dec.sv7_frame_idx,
        ap_chunk_off:    dec.ap_chunk_off,
        ap_chunk_end:    dec.ap_chunk_end,
        ap_bit_pos:      dec.ap_bit_pos,
        ap_frame_rem:    dec.ap_frame_rem,
        sv8_prev_mb:     dec.sv8_prev_mb,
        emitted_samples: dec.emitted_samples,
        skip_samples:    dec.skip_samples,
        rng_state:       dec.rng_state,
        res:             dec.res,
        ms_flags:        dec.ms_flags,
        old_scf:         dec.old_scf,
        scf_valid:       dec.scf_valid,
        scf:             dec.scf,
    };
}

fn mpc_restore_frame_cursor(dec: MpcDecoder&, ckpt: const MpcFrameCheckpoint&) {
    dec.eos = ckpt.eos;
    dec.byte_pos = ckpt.byte_pos;
    dec.sv7_bit_pos = ckpt.sv7_bit_pos;
    dec.sv7_frame_idx = ckpt.sv7_frame_idx;
    dec.ap_chunk_off = ckpt.ap_chunk_off;
    dec.ap_chunk_end = ckpt.ap_chunk_end;
    dec.ap_bit_pos = ckpt.ap_bit_pos;
    dec.ap_frame_rem = ckpt.ap_frame_rem;
    dec.sv8_prev_mb = ckpt.sv8_prev_mb;
    dec.emitted_samples = ckpt.emitted_samples;
    dec.skip_samples = ckpt.skip_samples;
    dec.rng_state = ckpt.rng_state;
    dec.res.copy_from(ckpt.res[..]);
    dec.ms_flags.copy_from(ckpt.ms_flags[..]);
    dec.old_scf.copy_from(ckpt.old_scf[..]);
    dec.scf_valid.copy_from(ckpt.scf_valid[..]);
    dec.scf.copy_from(ckpt.scf[..]);
}

// Snapshot of `MpcDecoder` stream cursor and filterbank state for rollback across decode loops.
struct MpcCursorCheckpoint {
    frame:       MpcFrameCheckpoint = MpcFrameCheckpoint { .. },
    synth_v:     f32[2048]          = [0.0; 2048],
    synth_v_pos: i64[2]             = [0; 2],
}

fn mpc_save_cursor(dec: const MpcDecoder&) -> MpcCursorCheckpoint {
    return MpcCursorCheckpoint {
        frame:       mpc_save_frame_cursor(dec),
        synth_v:     dec.synth_v,
        synth_v_pos: dec.synth_v_pos,
    };
}

fn mpc_restore_cursor(dec: MpcDecoder&, ckpt: const MpcCursorCheckpoint&) {
    mpc_restore_frame_cursor(dec, ckpt.frame);
    dec.synth_v.copy_from(ckpt.synth_v[..]);
    dec.synth_v_pos.copy_from(ckpt.synth_v_pos[..]);
}

// Returns the byte prefix length in `src` safe to discard without disturbing the active MPC packet/frame.
inline fn safe_discard_pos(dec: const MpcDecoder&) -> i64 {
    if !dec.initialized {
        return 0;
    }
    if dec.header.version == MpcVersion.Sv7 {
        return dec.header.data_offset + ((dec.sv7_bit_pos >> 5) * 4);
    }
    if dec.ap_frame_rem > 0 {
        return dec.ap_chunk_off;
    }
    return dec.byte_pos;
}

// Shifts internal MPC stream offsets after the caller discards `shift` prefix bytes from `src`.
fn rebase(dec: MpcDecoder&, shift: i64) -> bool {
    guard shift >= 0 else { return false; }
    if shift == 0 {
        return true;
    }
    let limit = dec.safe_discard_pos();
    guard shift <= limit else { return false; }
    if dec.header.version == MpcVersion.Sv7 {
        let drop_hdr = min(shift, dec.header.data_offset);
        let rem_b = shift - drop_hdr;
        guard (rem_b & 3) == 0 else { return false; }
        dec.header.data_offset -= drop_hdr;
        dec.sv7_bit_pos -= rem_b * 8;
        dec.byte_pos -= shift;
        return true;
    }
    dec.byte_pos -= shift;
    dec.header.sh_offset = max(0, dec.header.sh_offset - shift);
    dec.header.data_offset = max(0, dec.header.data_offset - shift);
    if dec.ap_frame_rem > 0 {
        dec.ap_chunk_off -= shift;
        dec.ap_chunk_end -= shift;
    }
    return true;
}

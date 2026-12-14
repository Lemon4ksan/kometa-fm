// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Vorbis I LSB-first bitreader and zero-heap Huffman/VQ codebook decoder.
// Zero heap allocations, zero libm, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;

const VORBIS_MAX_CODEBOOKS:   i64 = 64;
const VORBIS_MAX_TREE_NODES:  i64 = 20480;
const VORBIS_MAX_MULTS:       i64 = 8192;
const VORBIS_FAST_LUT_BITS:   i32 = 10;
const VORBIS_FAST_LUT_SIZE:   i64 = 1024;
const VORBIS_FAST_LUT_MASK:   u64 = 0x3FF;
const VORBIS_FAST_LUT_POOL:   i64 = 65536; // 64 * 1024
const VORBIS_MAX_VQ_FLAT:     i64 = 65536;
const VORBIS_ZERO_VEC_BIT:    i32 = 0x00800000;
const VORBIS_SYM_MASK:        i32 = 0x007FFFFF;
const VORBIS_HUFF_NODE_EMPTY: i32 = -1;

// LSB-first 64-bit bitstream reader for Xiph Vorbis I packets.
struct VorbisBitReader {
    byte_pos:  i64 = 0,
    bit_buf:   u64 = 0,
    bit_count: i32 = 0,
}

// Refills `r.bit_buf` LSB-first using 32-bit bulk loads until `bit_count > 32`,
// with byte-by-byte tail refill near the end of `src`.
checkfree fn refill(r: VorbisBitReader&, src: const u8[:]) {
    let start = r.byte_pos;
    let n = src.len;
    guard start >= 0 && start < n else { return; }
    let tail = src[start..n];
    let tlen = tail.len;
    var i: i64 = 0;
    var buf = r.bit_buf;
    var cnt = r.bit_count;
    while i + 4 <= tlen {
        if cnt > 32 {
            break;
        }
        let b0: u64 = tail[i];
        let b1: u64 = tail[i + 1];
        let b2: u64 = tail[i + 2];
        let b3: u64 = tail[i + 3];
        let w:  u64 = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
        buf |= w << (cnt as! u64);
        cnt += 32;
        i += 4;
    }
    while i < tlen {
        if cnt > 56 {
            break;
        }
        let b: u64 = tail[i];
        buf |= b << (cnt as! u64);
        cnt += 8;
        i += 1;
    }
    r.bit_buf = buf;
    r.bit_count = cnt;
    r.byte_pos = start + i;
}

// Reads `n` bits (`0 <= n <= 32`) LSB-first from `src`.
fn read_bits(r: VorbisBitReader&, src: const u8[:], n: i32) -> u32, bool {
    guard n >= 0 && n <= 32 else { return 0, false; }
    if n == 0 {
        return 0, true;
    }
    if r.bit_count < n {
        r.refill(src);
    }
    guard r.bit_count >= n else { return 0, false; }
    let mask: u64 = if n == 32 { 0xFFFFFFFF } else { ((1 as u64) << (n as! u64)) - 1 };
    let val = (r.bit_buf & mask) as! u32;
    r.bit_buf >>= (n as! u64);
    r.bit_count -= n;
    return val, true;
}

// Returns `ilog(v)` per Xiph Vorbis I Section 9.2.1 (number of bits required to represent positive `v`).
inline fn vorbis_ilog(v: i32) -> i32 {
    if v <= 0 {
        return 0;
    }
    let v64: u64 = v as! u64;
    return 64 - (clz(v64) as! i32);
}

// Unpacks a 32-bit Vorbis custom float (Section 9.2.2) without `libm`.
fn vorbis_float32_unpack(x: u32) -> f32 {
    let mant_u: u32 = x & 0x1FFFFF;
    let sign = (x & 0x80000000) != 0;
    let exp_raw: i32 = ((x & 0x7FE00000) >> 21) as! i32;
    var val: f64 = mant_u;
    var e:   i32 = exp_raw - 788;
    while e >= 30 {
        val *= 1073741824.0;
        e -= 30;
    }
    while e <= -30 {
        val *= 9.313225746154785e-10;
        e += 30;
    }
    while e > 0 {
        val *= 2.0;
        e -= 1;
    }
    while e < 0 {
        val *= 0.5;
        e += 1;
    }
    if sign {
        val = -val;
    }
    return val as f32;
}

// Computes `floor(entries^(1/dim))` per Xiph Vorbis I Section 9.2.3 (`lookup1_values`).
fn vorbis_lookup1_values(entries: i64, dim: i64) -> i64 {
    guard entries > 0 && dim > 0 else { return 0; }
    if dim == 1 {
        return entries;
    }
    var lo: i64 = 1;
    var hi: i64 = entries;
    if hi > 65536 {
        hi = 65536;
    }
    while lo < hi {
        let mid = (lo + hi + 1) >> 1;
        var prod: i64 = 1;
        var over = false;
        for _ in dim {
            if prod > entries / mid {
                over = true;
                break;
            }
            prod *= mid;
        }
        if over {
            hi = mid - 1;
        } else {
            lo = mid;
        }
    }
    return lo;
}

// Metadata for one parsed Vorbis codebook; tree nodes, fast LUT, and VQ multiplicands live in `VorbisBookPool`.
struct VorbisCodebook {
    dim:         i64  = 0,
    entries:     i64  = 0,
    used_count:  i64  = 0,
    single_sym:  i32  = -1,
    single_len:  i32  = 0,
    lut_off:     i64  = 0,
    lookup_type: u8   = 0,
    min_val:     f32  = 0.0,
    delta_val:   f32  = 0.0,
    seq_p:       bool = false,
    lookup_vals: i64  = 0,
    lv_recip:    u64  = 0, // ceil(2^39 / lookup_vals) for division-free lookup_type == 1
    mult_off:    i64  = 0,
    vq_off:      i64  = -1,
}

// Fixed-capacity inline codebook storage pool (zero heap allocations).
struct VorbisBookPool {
    count:      i64                = 0,
    books:      VorbisCodebook[64] = [VorbisCodebook { .. }; 64],
    node_count: i64                = 0,
    // Each internal node `k` stores `(child0, child1)`.
    // Child values: `>= 0` = internal node index, `<= -2` = leaf symbol `-(v + 2)`, `-1` = unassigned.
    child0: i32[20480] = [-1; 20480],
    child1: i32[20480] = [-1; 20480],
    // 10-bit fast LUT per codebook (`cb * 1024 + peek10`):
    // `>= 0`: `(bit_len << 24) | [zero_bit << 23] | sym`; `<= -2`: `-(next_node + 2)` after consuming 10 bits; `-1`: invalid.
    fast_lut:   i32[65536] = [-1; 65536],
    mult_count: i64        = 0,
    // Pre-scaled VQ values: `mv * delta_val + min_val` computed once at header-parse time.
    mults_f32: f32[8192]               = [0.0; 8192],
    vq_count:  i64                     = 0,
    vq_flat:   f32[VORBIS_MAX_VQ_FLAT] = [0.0; VORBIS_MAX_VQ_FLAT],
}

fn reset(pool: VorbisBookPool&) {
    pool.count = 0;
    pool.node_count = 0;
    pool.mult_count = 0;
    pool.vq_count = 0;
}

inline fn vorbis_pool_alloc_node(pool: VorbisBookPool&) -> i32 {
    let idx = pool.node_count;
    guard idx >= 0 && idx < pool.child0.len && idx < pool.child1.len else { return -1; }
    pool.child0[idx] = VORBIS_HUFF_NODE_EMPTY;
    pool.child1[idx] = VORBIS_HUFF_NODE_EMPTY;
    pool.node_count = idx + 1;
    return idx as! i32;
}

// Reverses the bottom `n` bits (`1 <= n <= 32`) of `v` in O(1) for LSB-first Vorbis matching.
inline fn vorbis_bitrev_u32(v_in: u32, n: i32) -> u32 {
    var v = ((v_in >> 1) & 0x55555555) | ((v_in & 0x55555555) << 1);
    v = ((v >> 2) & 0x33333333) | ((v & 0x33333333) << 2);
    v = ((v >> 4) & 0x0F0F0F0F) | ((v & 0x0F0F0F0F) << 4);
    v = ((v >> 8) & 0x00FF00FF) | ((v & 0x00FF00FF) << 8);
    v = (v >> 16) | (v << 16);
    return v >> ((32 - n) as! u32);
}

// Fills one codebook's 10-bit fast LUT slice with `-1` (`checkfree`).
checkfree fn vorbis_clear_lut(lut: i32[:], lut_base: i64) {
    let lut_end = lut_base + VORBIS_FAST_LUT_SIZE;
    guard lut_base >= 0 && lut_base <= lut_end && lut_end <= lut.len else { return; }
    let sl = lut[lut_base..lut_end];
    guard sl.len >= VORBIS_FAST_LUT_SIZE else { return; }
    for p in VORBIS_FAST_LUT_SIZE {
        sl[p] = -1;
    }
}

// Assigns the next canonical leftmost Vorbis codeword of length `clen` in O(1) amortized time
// (Xiph libvorbis `_make_words` marker algorithm) and inserts directly into `fast_lut` (or tail tree if `clen > 10`).
fn vorbis_codebook_add_sym(
    pool:     VorbisBookPool&,
    lut_base: i64,
    marker:   u64[:],
    sym:      i32,
    clen:     i32,
) -> bool {
    guard clen >= 1 && clen <= 32 else { return false; }
    var entry = marker[clen];
    if (entry >> (clen as! u64)) != 0 {
        return false;
    }
    let lsb_code = vorbis_bitrev_u32(entry as! u32, clen);

    // Update canonical markers for lengths `clen` down to 1.
    var i = clen;
    while i > 0 {
        if (marker[i] & 1) != 0 {
            if i == 1 {
                marker[1] += 1;
            } else {
                marker[i] = marker[i - 1] << 1;
            }
            break;
        }
        marker[i] += 1;
        i -= 1;
    }
    // Propagate updated prefix forward to longer code lengths.
    for j in (clen + 1)..33 {
        if (marker[j] >> 1) == entry {
            entry = marker[j];
            marker[j] = marker[j - 1] << 1;
        } else {
            break;
        }
    }

    // Fast path: code fits in the 10-bit LUT -> stride-fill directly with zero tree nodes.
    if clen <= VORBIS_FAST_LUT_BITS {
        let lut_val: i32 = (clen << 24) | sym;
        let step:    i64 = 1 << (clen as! u32);
        var p: i64 = lsb_code;
        while p < VORBIS_FAST_LUT_SIZE {
            pool.fast_lut[lut_base + p] = lut_val;
            p += step;
        }
        return true;
    }

    // Long codeword (`clen > 10`): attach suffix tree directly beneath the 10-bit prefix slot.
    let prefix: i64 = (lsb_code & (VORBIS_FAST_LUT_MASK as! u32));
    var cur_entry = pool.fast_lut[lut_base + prefix];
    var node: i32 = -1;
    if cur_entry == -1 {
        node = vorbis_pool_alloc_node(pool);
        guard node >= 0 else { return false; }
        pool.fast_lut[lut_base + prefix] = -(node + 2);
    } else if cur_entry <= -2 {
        node = -(cur_entry + 2);
    } else {
        return false;
    }

    let rem_bits = clen - VORBIS_FAST_LUT_BITS;
    let rem_code = lsb_code >> (VORBIS_FAST_LUT_BITS as! u32);
    for b in (rem_bits - 1) {
        let bit = (rem_code >> (b as! u32)) & 1;
        let child = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
        if child == VORBIS_HUFF_NODE_EMPTY {
            let nn = vorbis_pool_alloc_node(pool);
            guard nn >= 0 else { return false; }
            if bit == 0 {
                pool.child0[node] = nn;
            } else {
                pool.child1[node] = nn;
            }
            node = nn;
        } else if child >= 0 {
            node = child;
        } else {
            return false;
        }
    }
    let last_bit = (rem_code >> ((rem_bits - 1) as! u32)) & 1;
    let leaf: i32 = -(sym + 2);
    if last_bit == 0 {
        guard pool.child0[node] == VORBIS_HUFF_NODE_EMPTY else { return false; }
        pool.child0[node] = leaf;
    } else {
        guard pool.child1[node] == VORBIS_HUFF_NODE_EMPTY else { return false; }
        pool.child1[node] = leaf;
    }
    return true;
}

// Parses one Vorbis codebook from the setup header bitstream into `pool.books[cb_idx]`.
fn vorbis_parse_codebook(
    r:      VorbisBitReader&,
    src:    const u8[:],
    pool:   VorbisBookPool&,
    cb_idx: i64,
) -> CodecError {
    guard cb_idx >= 0 && cb_idx < VORBIS_MAX_CODEBOOKS else { return CodecError.InvalidHeader; }
    let sync, ok_s = r.read_bits(src, 24);
    guard ok_s && sync == 0x564342 else { return CodecError.InvalidHeader; }

    let dim_u, ok_d = r.read_bits(src, 16);
    let ent_u, ok_e = r.read_bits(src, 24);
    let ord_u, ok_o = r.read_bits(src, 1);
    guard ok_d && ok_e && ok_o else { return CodecError.CorruptedBitstream; }
    guard dim_u >= 1 && ent_u <= 131072 else { return CodecError.InvalidHeader; }

    let lut_base = cb_idx * VORBIS_FAST_LUT_SIZE;
    vorbis_clear_lut(pool.fast_lut[..], lut_base);

    var cb = VorbisCodebook {
        dim:     dim_u,
        entries: ent_u,
        lut_off: lut_base,
        ..
    };

    var marker:   u64[33] = [0; 33];
    var used:     i64     = 0;
    var last_sym: i32     = -1;
    var last_len: i32     = 0;

    if ord_u == 0 {
        let sparse_u, ok_sp = r.read_bits(src, 1);
        guard ok_sp else { return CodecError.CorruptedBitstream; }
        for sym in cb.entries {
            if sparse_u != 0 {
                let flag, ok_f = r.read_bits(src, 1);
                guard ok_f else { return CodecError.CorruptedBitstream; }
                if flag == 0 {
                    continue;
                }
            }
            let len_m1, ok_l = r.read_bits(src, 5);
            guard ok_l else { return CodecError.CorruptedBitstream; }
            let clen: i32 = (len_m1 as! i32) + 1;
            guard vorbis_codebook_add_sym(pool, lut_base, marker[..], sym as! i32, clen) else {
                return CodecError.InvalidHuffmanCode;
            }
            used += 1;
            last_sym = sym as! i32;
            last_len = clen;
        }
    } else {
        let start_len_m1, ok_sl = r.read_bits(src, 5);
        guard ok_sl else { return CodecError.CorruptedBitstream; }
        var cur_len: i32 = (start_len_m1 as! i32) + 1;
        var cur_ent: i64 = 0;
        while cur_ent < cb.entries {
            guard cur_len <= 32 else { return CodecError.InvalidHuffmanCode; }
            let rem = (cb.entries - cur_ent) as! i32;
            let nbits = vorbis_ilog(rem);
            let cnt_u, ok_c = r.read_bits(src, nbits);
            guard ok_c else { return CodecError.CorruptedBitstream; }
            let cnt: i64 = cnt_u;
            guard cur_ent + cnt <= cb.entries else { return CodecError.InvalidHuffmanCode; }
            for k in cnt {
                let sym = (cur_ent + k) as! i32;
                guard vorbis_codebook_add_sym(pool, lut_base, marker[..], sym, cur_len) else {
                    return CodecError.InvalidHuffmanCode;
                }
                used += 1;
                last_sym = sym;
                last_len = cur_len;
            }
            cur_ent += cnt;
            cur_len += 1;
        }
    }

    cb.used_count = used;
    if used == 1 {
        cb.single_sym = last_sym;
        cb.single_len = last_len;
    }

    let ltype_u, ok_lt = r.read_bits(src, 4);
    guard ok_lt else { return CodecError.CorruptedBitstream; }
    guard ltype_u <= 2 else { return CodecError.InvalidHeader; }
    cb.lookup_type = ltype_u as! u8;

    if cb.lookup_type == 1 || cb.lookup_type == 2 {
        let min_u, ok_mn = r.read_bits(src, 32);
        let dlt_u, ok_dl = r.read_bits(src, 32);
        let vb_m1, ok_vb = r.read_bits(src, 4);
        let seq_u, ok_sq = r.read_bits(src, 1);
        guard ok_mn && ok_dl && ok_vb && ok_sq else { return CodecError.CorruptedBitstream; }

        cb.min_val = vorbis_float32_unpack(min_u);
        cb.delta_val = vorbis_float32_unpack(dlt_u);
        cb.seq_p = seq_u != 0;
        let vbits: i32 = (vb_m1 as! i32) + 1;

        var nvals: i64 = 0;
        if cb.lookup_type == 1 {
            nvals = vorbis_lookup1_values(cb.entries, cb.dim);
        } else {
            nvals = cb.entries * cb.dim;
        }
        guard nvals >= 0 && pool.mult_count + nvals <= VORBIS_MAX_MULTS else {
            return CodecError.OutputBufferTooSmall;
        }
        cb.lookup_vals = nvals;
        if cb.lookup_type == 1 && nvals >= 2 && cb.dim >= 2 {
            let nv_u: u64 = nvals as! u64;
            cb.lv_recip = (((1 as u64) << 39) + nv_u - 1) / nv_u;
        } else {
            cb.lv_recip = 0;
        }
        cb.mult_off = pool.mult_count;
        for i in nvals {
            let mv, ok_m = r.read_bits(src, vbits);
            guard ok_m else { return CodecError.CorruptedBitstream; }
            pool.mults_f32[pool.mult_count + i] = mv * cb.delta_val + cb.min_val;
        }
        pool.mult_count += nvals;

        // Pre-expand non-sequential `lookup_type == 1` vectors into flat cache and flag all-zero LUT slots.
        if cb.lookup_type == 1 && !cb.seq_p && cb.entries > 0 && cb.dim >= 1 && cb.lookup_vals >= 1 {
            let flat_need = cb.entries * cb.dim;
            if flat_need <= VORBIS_MAX_VQ_FLAT - pool.vq_count {
                let vq_base = pool.vq_count;
                let m_base = cb.mult_off;
                let recip = cb.lv_recip;
                let lv = cb.lookup_vals;
                for sym in cb.entries {
                    var rem: i64 = sym;
                    let dst_base = vq_base + sym * cb.dim;
                    for d in cb.dim {
                        var m_idx: i64 = 0;
                        if cb.dim == 1 {
                            m_idx = rem;
                        } else if lv >= 2 {
                            let q = (((rem as! u64) * recip) >> 39) as! i64;
                            m_idx = rem - q * lv;
                            rem = q;
                        }
                        if m_idx >= 0 && m_idx < lv && m_base + m_idx < pool.mults_f32.len && dst_base + d < pool.vq_flat.len {
                            pool.vq_flat[dst_base + d] = pool.mults_f32[m_base + m_idx];
                        }
                    }
                }
                cb.vq_off = vq_base;
                pool.vq_count = vq_base + flat_need;
            }
        }
        if (cb.vq_off >= 0 || (cb.lookup_type == 2 && !cb.seq_p)) && cb.dim >= 1 {
            let dim = cb.dim;
            for p in VORBIS_FAST_LUT_SIZE {
                let entry = pool.fast_lut[lut_base + p];
                if entry >= 0 {
                    let sym: i64 = entry & VORBIS_SYM_MASK;
                    var all_zero = true;
                    if cb.vq_off >= 0 {
                        let base = cb.vq_off + sym * dim;
                        if base >= 0 && base + dim <= pool.vq_count {
                            for d in dim {
                                if pool.vq_flat[base + d] != 0.0 {
                                    all_zero = false;
                                    break;
                                }
                            }
                        } else {
                            all_zero = false;
                        }
                    } else {
                        let base = cb.mult_off + sym * dim;
                        if base >= 0 && base + dim <= pool.mult_count {
                            for d in dim {
                                if pool.mults_f32[base + d] != 0.0 {
                                    all_zero = false;
                                    break;
                                }
                            }
                        } else {
                            all_zero = false;
                        }
                    }
                    if all_zero {
                        pool.fast_lut[lut_base + p] = entry | VORBIS_ZERO_VEC_BIT;
                    }
                }
            }
        }
    }

    pool.books[cb_idx] = cb;
    return CodecError.None;
}

// Decodes one Huffman scalar symbol (`>= 0`) from codebook `cb` using the 10-bit fast LUT + tree fallback, or `-1` on EOF/invalid code.
inline fn vorbis_decode_scalar_cb(
    r:    VorbisBitReader&,
    src:  const u8[:],
    pool: const VorbisBookPool&,
    cb:   const VorbisCodebook&,
) -> i32 {
    if cb.used_count == 1 && cb.single_sym >= 0 && cb.single_len == 1 {
        let _, ok1 = r.read_bits(src, 1);
        guard ok1 else { return -1; }
        return cb.single_sym;
    }

    if r.bit_count < VORBIS_FAST_LUT_BITS {
        r.refill(src);
    }
    let peek:     i64 = (r.bit_buf & VORBIS_FAST_LUT_MASK) as! i64;
    let lut_base: i64 = cb.lut_off & 0xFC00;
    guard lut_base >= 0 && lut_base <= VORBIS_FAST_LUT_POOL - VORBIS_FAST_LUT_SIZE && peek >= 0 && peek < VORBIS_FAST_LUT_SIZE else {
        return -1;
    }
    let entry = pool.fast_lut[lut_base + peek];
    if entry >= 0 {
        let clen: i32 = entry >> 24;
        guard r.bit_count >= clen else { return -1; }
        r.bit_buf >>= (clen as! u64);
        r.bit_count -= clen;
        return entry & VORBIS_SYM_MASK;
    }

    let c0 = pool.child0[..];
    let c1 = pool.child1[..];
    guard entry <= -2 && r.bit_count >= VORBIS_FAST_LUT_BITS else { return -1; }
    var node: i64 = -(entry + 2);
    r.bit_buf >>= (VORBIS_FAST_LUT_BITS as! u64);
    r.bit_count -= VORBIS_FAST_LUT_BITS;

    for _ in 25 {
        guard node >= 0 && node < c0.len && node < c1.len else { return -1; }
        if r.bit_count == 0 {
            r.refill(src);
            guard r.bit_count > 0 else { return -1; }
        }
        let bit = r.bit_buf & 1;
        r.bit_buf >>= 1;
        r.bit_count -= 1;
        let raw_next = if bit == 0 { c0[node] } else { c1[node] };
        if raw_next <= -2 {
            return -(raw_next + 2);
        }
        node = raw_next;
    }
    return -1;
}

// Decodes one Huffman scalar symbol from codebook `cb_idx` using the 10-bit fast LUT + tree fallback.
fn vorbis_decode_scalar(
    r:      VorbisBitReader&,
    src:    const u8[:],
    pool:   const VorbisBookPool&,
    cb_idx: i64,
) -> i32, bool {
    guard cb_idx >= 0 && cb_idx < pool.count else { return 0, false; }
    let sym = vorbis_decode_scalar_cb(r, src, pool, pool.books[cb_idx]);
    guard sym >= 0 else { return 0, false; }
    return sym, true;
}

// Decodes one VQ vector (`cb.dim` floats) into `out[0..cb.dim]` without integer division.
fn vorbis_decode_vq(
    r:      VorbisBitReader&,
    src:    const u8[:],
    pool:   const VorbisBookPool&,
    cb_idx: i64,
    out:    f32[:],
) -> bool {
    guard cb_idx >= 0 && cb_idx < pool.count else { return false; }
    let sym = vorbis_decode_scalar_cb(r, src, pool, pool.books[cb_idx]);
    guard sym >= 0 else { return false; }
    let dim = pool.books[cb_idx].dim;
    let ltype = pool.books[cb_idx].lookup_type;
    let mult_off = pool.books[cb_idx].mult_off;
    let seq_p = pool.books[cb_idx].seq_p;
    guard dim <= out.len && ltype >= 1 else { return false; }

    var last: f32 = 0.0;
    if ltype == 1 {
        let lv = pool.books[cb_idx].lookup_vals;
        guard lv > 0 else { return false; }
        if dim == 1 {
            guard sym >= 0 && sym < lv else { return false; }
            out[0] = pool.mults_f32[mult_off + sym];
            return true;
        }
        let recip = pool.books[cb_idx].lv_recip;
        var rem: i64 = sym;
        for i in dim {
            var m_idx: i64 = 0;
            if lv >= 2 {
                let q = (((rem as! u64) * recip) >> 39) as! i64;
                m_idx = rem - q * lv;
                rem = q;
                guard m_idx >= 0 && m_idx < lv else { return false; }
            }
            let v = pool.mults_f32[mult_off + m_idx] + last;
            out[i] = v;
            if seq_p {
                last = v;
            }
        }
        return true;
    }

    // Lookup type 2: explicit direct table.
    let base = mult_off + sym * dim;
    guard base >= 0 && base + dim <= mult_off + pool.books[cb_idx].lookup_vals && base + dim <= VORBIS_MAX_MULTS else {
        return false;
    }
    for i in dim {
        let v = pool.mults_f32[base + i] + last;
        out[i] = v;
        if seq_p {
            last = v;
        }
    }
    return true;
}

// Decodes one VQ vector from `cb_idx`, adds `last` to each element, writes up to `out.len`
// elements into `out`, and updates `last` to the final element of the decoded vector (Floor 0).
fn vorbis_decode_vq_add_last(
    r:      VorbisBitReader&,
    src:    const u8[:],
    pool:   const VorbisBookPool&,
    cb_idx: i64,
    out:    f32[:],
    last:   f32&,
) -> i64, bool {
    guard cb_idx >= 0 && cb_idx < pool.count else { return 0, false; }
    let cb .= pool.books[cb_idx];
    let sym = vorbis_decode_scalar_cb(r, src, pool, cb);
    guard sym >= 0 else { return 0, false; }
    let dim = cb.dim;
    let ltype = cb.lookup_type;
    let mult_off = cb.mult_off;
    let seq_p = cb.seq_p;
    guard dim >= 1 && ltype >= 1 else { return 0, false; }

    let base_last = last;
    var seq_last: f32 = 0.0;
    if ltype == 1 {
        let lv = cb.lookup_vals;
        guard lv > 0 else { return 0, false; }
        if dim == 1 {
            guard sym >= 0 && sym < lv else { return 0, false; }
            let val = pool.mults_f32[mult_off + sym] + base_last;
            if out.len >= 1 {
                out[0] = val;
            }
            last = val;
            return 1, true;
        }
        let recip = cb.lv_recip;
        var rem: i64 = sym;
        for i in dim {
            var m_idx: i64 = 0;
            if lv >= 2 {
                let q = (((rem as! u64) * recip) >> 39) as! i64;
                m_idx = rem - q * lv;
                rem = q;
                guard m_idx >= 0 && m_idx < lv else { return 0, false; }
            }
            let v = pool.mults_f32[mult_off + m_idx] + seq_last;
            if seq_p {
                seq_last = v;
            }
            let val = v + base_last;
            if i < out.len {
                out[i] = val;
            }
            last = val;
        }
        return dim, true;
    }

    let base = mult_off + sym * dim;
    guard base >= 0 && base + dim <= mult_off + cb.lookup_vals && base + dim <= VORBIS_MAX_MULTS else {
        return 0, false;
    }
    for i in dim {
        let v = pool.mults_f32[base + i] + seq_last;
        if seq_p {
            seq_last = v;
        }
        let val = v + base_last;
        if i < out.len {
            out[i] = val;
        }
        last = val;
    }
    return dim, true;
}

// Compact `checkfree` Residue 2 stereo fast path (`lookup_type == 1`, `!seq_p`, even `off` and `dim`).
checkfree fn vorbis_decode_r2_stereo_fast(
    r:     VorbisBitReader&,
    src:   const u8[:],
    pool:  const VorbisBookPool&,
    cb:    const VorbisCodebook&,
    off:   i64,
    psize: i64,
    n:     i64,
    spec0: f32[:],
    spec1: f32[:],
) -> bool {
    let lut_off = cb.lut_off;
    let mult_off = cb.mult_off;
    let dim = cb.dim;
    let lv = cb.lookup_vals;
    let recip = cb.lv_recip;
    let lut_end = lut_off + VORBIS_FAST_LUT_SIZE;
    let mult_end = mult_off + lv;
    let pairs = dim >> 1;
    guard lut_off >= 0 && lut_off <= lut_end && lut_end <= pool.fast_lut.len else { return false; }
    guard mult_off >= 0 && lv >= 1 && mult_off <= mult_end && mult_end <= pool.mults_f32.len else { return false; }
    guard dim >= 2 && pairs >= 1 && pairs * 2 == dim else { return false; }
    guard off >= 0 && psize >= 0 && n >= 0 && (off + psize) <= n * 2 else { return false; }
    guard spec0.len >= n && spec1.len >= n else { return false; }

    let lut = pool.fast_lut[lut_off..lut_end];
    let mults = pool.mults_f32[mult_off..mult_end];
    guard lut.len >= VORBIS_FAST_LUT_SIZE && mults.len >= lv else { return false; }

    var bpos = r.byte_pos;
    var buf = r.bit_buf;
    var cnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = buf;
        r.bit_count = cnt;
    }

    var s_idx = off >> 1;
    var v: i64 = 0;
    while v < psize {
        if cnt < VORBIS_FAST_LUT_BITS {
            let bp = bpos;
            if bp >= 0 && bp < src.len - 3 && cnt <= 32 {
                let w: u64 = src[bp] | ((src[bp + 1] as u64) << 8) |
                    ((src[bp + 2] as u64) << 16) | ((src[bp + 3] as u64) << 24);
                buf |= w << (cnt as! u64);
                cnt += 32;
                bpos = bp + 4;
            } else {
                r.byte_pos = bpos;
                r.bit_buf = buf;
                r.bit_count = cnt;
                r.refill(src);
                bpos = r.byte_pos;
                buf = r.bit_buf;
                cnt = r.bit_count;
            }
        }
        let peek: i64 = (buf & VORBIS_FAST_LUT_MASK) as! i64;
        let entry = lut[peek];
        var sym: i64 = 0;
        if entry >= 0 {
            let clen: i32 = entry >> 24;
            if cnt < clen {
                return false;
            }
            buf >>= (clen as! u64);
            cnt -= clen;
            sym = entry & VORBIS_SYM_MASK;
        } else {
            if entry > -2 || cnt < VORBIS_FAST_LUT_BITS {
                return false;
            }
            var node: i32 = -(entry + 2);
            if node < 0 || node >= VORBIS_MAX_TREE_NODES {
                return false;
            }
            buf >>= (VORBIS_FAST_LUT_BITS as! u64);
            cnt -= VORBIS_FAST_LUT_BITS;
            var found = false;
            for _ in 23 {
                if cnt == 0 {
                    r.byte_pos = bpos;
                    r.bit_buf = buf;
                    r.bit_count = cnt;
                    r.refill(src);
                    bpos = r.byte_pos;
                    buf = r.bit_buf;
                    cnt = r.bit_count;
                    if cnt == 0 {
                        return false;
                    }
                }
                let bit = buf & 1;
                buf >>= 1;
                cnt -= 1;
                guard node >= 0 && node < VORBIS_MAX_TREE_NODES else { return false; }
                let next = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
                if next <= -2 {
                    sym = -(next + 2);
                    found = true;
                    break;
                }
                if next < 0 || next >= VORBIS_MAX_TREE_NODES {
                    return false;
                }
                node = next;
            }
            if !found {
                return false;
            }
        }

        var rem: i64 = sym;
        for _ in pairs {
            guard s_idx >= 0 && s_idx < n else { break; }
            var m0: i64 = 0;
            var m1: i64 = 0;
            if lv >= 2 {
                let q0 = (((rem as! u64) * recip) >> 39) as! i64;
                m0 = rem - q0 * lv;
                rem = q0;
                let q1 = (((rem as! u64) * recip) >> 39) as! i64;
                m1 = rem - q1 * lv;
                rem = q1;
            }
            guard m0 >= 0 && m0 < mults.len && m1 >= 0 && m1 < mults.len else { break; }
            spec0[s_idx] += mults[m0];
            spec1[s_idx] += mults[m1];
            s_idx += 1;
        }
        v += dim;
    }

    return true;
}

// Fast register-cached Residue 2 multi-channel (`sub_ch >= 3`) partition decoder without per-sample `/` or `%`.
fn vorbis_decode_r2_multi_fast(
    r:       VorbisBitReader&,
    src:     const u8[:],
    pool:    const VorbisBookPool&,
    cb:      const VorbisCodebook&,
    off:     i64,
    psize:   i64,
    n:       i64,
    sub_ch:  i64,
    sub_chs: const i64[:],
    spec:    f32[:],
) -> bool {
    let lut_off = cb.lut_off;
    let mult_off = cb.mult_off;
    let dim = cb.dim;
    let ltype = cb.lookup_type;
    let lv = cb.lookup_vals;
    let recip = cb.lv_recip;
    let lut_end = lut_off + VORBIS_FAST_LUT_SIZE;
    let mult_end = mult_off + lv;
    guard lut_off >= 0 && lut_off <= lut_end && lut_end <= pool.fast_lut.len else { return false; }
    guard mult_off >= 0 && lv >= 1 && mult_off <= mult_end && mult_end <= VORBIS_MAX_MULTS && mult_end <= pool.mults_f32.len else {
        return false;
    }
    guard dim >= 1 && (ltype == 1 || ltype == 2) else { return false; }
    guard sub_ch >= 1 && sub_ch <= 8 && sub_ch <= sub_chs.len else { return false; }
    guard off >= 0 && psize >= 0 && n >= 0 && off + psize <= n * sub_ch else { return false; }

    var ch_bases: i64[8] = [0; 8];
    for c in sub_ch {
        let b = sub_chs[c] * VORBIS_MAX_HALF_BLOCK;
        guard b >= 0 && b + n <= spec.len else { return false; }
        ch_bases[c] = b;
    }

    let lut = pool.fast_lut[lut_off..lut_end];
    let mults = pool.mults_f32[mult_off..mult_end];
    guard lut.len >= VORBIS_FAST_LUT_SIZE && mults.len >= lv else { return false; }

    var bpos = r.byte_pos;
    var buf = r.bit_buf;
    var cnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = buf;
        r.bit_count = cnt;
    }

    var s_idx:  i64 = off / sub_ch;
    var ch_loc: i64 = off - s_idx * sub_ch;
    var v:      i64 = 0;

    while v < psize {
        if cnt < VORBIS_FAST_LUT_BITS {
            let bp = bpos;
            if bp >= 0 && bp < src.len - 3 && cnt <= 32 {
                let w: u64 = src[bp] | ((src[bp + 1] as u64) << 8) |
                    ((src[bp + 2] as u64) << 16) | ((src[bp + 3] as u64) << 24);
                buf |= w << (cnt as! u64);
                cnt += 32;
                bpos = bp + 4;
            } else {
                r.byte_pos = bpos;
                r.bit_buf = buf;
                r.bit_count = cnt;
                r.refill(src);
                bpos = r.byte_pos;
                buf = r.bit_buf;
                cnt = r.bit_count;
            }
        }
        let peek: i64 = (buf & VORBIS_FAST_LUT_MASK) as! i64;
        let entry = lut[peek];
        var sym: i64 = 0;
        if entry >= 0 {
            let clen: i32 = entry >> 24;
            if cnt < clen {
                return false;
            }
            buf >>= (clen as! u64);
            cnt -= clen;
            sym = entry & VORBIS_SYM_MASK;
        } else {
            if entry > -2 || cnt < VORBIS_FAST_LUT_BITS {
                return false;
            }
            var node: i32 = -(entry + 2);
            if node < 0 || node >= VORBIS_MAX_TREE_NODES {
                return false;
            }
            buf >>= (VORBIS_FAST_LUT_BITS as! u64);
            cnt -= VORBIS_FAST_LUT_BITS;
            var found = false;
            for _ in 23 {
                if cnt == 0 {
                    r.byte_pos = bpos;
                    r.bit_buf = buf;
                    r.bit_count = cnt;
                    r.refill(src);
                    bpos = r.byte_pos;
                    buf = r.bit_buf;
                    cnt = r.bit_count;
                    if cnt == 0 {
                        return false;
                    }
                }
                let bit = buf & 1;
                buf >>= 1;
                cnt -= 1;
                guard node >= 0 && node < VORBIS_MAX_TREE_NODES else { return false; }
                let next = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
                if next <= -2 {
                    sym = -(next + 2);
                    found = true;
                    break;
                }
                if next < 0 || next >= VORBIS_MAX_TREE_NODES {
                    return false;
                }
                node = next;
            }
            if !found {
                return false;
            }
        }

        if ltype == 1 {
            var rem: i64 = sym;
            for _ in dim {
                if v >= psize {
                    break;
                }
                var m_idx: i64 = 0;
                if lv >= 2 {
                    let q = (((rem as! u64) * recip) >> 39) as! i64;
                    m_idx = rem - q * lv;
                    rem = q;
                }
                guard m_idx >= 0 && m_idx < lv else { return false; }
                if s_idx >= 0 && s_idx < n && ch_loc >= 0 && ch_loc < sub_ch {
                    spec[ch_bases[ch_loc] + s_idx] += mults[m_idx];
                }
                v += 1;
                ch_loc += 1;
                if ch_loc == sub_ch {
                    ch_loc = 0;
                    s_idx += 1;
                }
            }
        } else {
            let boff: i64 = sym * dim;
            guard boff >= 0 && boff + dim <= lv else { return false; }
            for d in dim {
                if v >= psize {
                    break;
                }
                if s_idx >= 0 && s_idx < n && ch_loc >= 0 && ch_loc < sub_ch {
                    spec[ch_bases[ch_loc] + s_idx] += mults[boff + d];
                }
                v += 1;
                ch_loc += 1;
                if ch_loc == sub_ch {
                    ch_loc = 0;
                    s_idx += 1;
                }
            }
        }
    }
    return true;
}

// Fast `checkfree` register-cached Residue 2 5-channel partition decoder writing directly into `s0..s4`.
checkfree fn vorbis_decode_r2_5ch_fast(
    r:     VorbisBitReader&,
    src:   const u8[:],
    pool:  const VorbisBookPool&,
    cb:    const VorbisCodebook&,
    off:   i64,
    psize: i64,
    n:     i64,
    s0:    f32[:],
    s1:    f32[:],
    s2:    f32[:],
    s3:    f32[:],
    s4:    f32[:],
) -> bool {
    let lut_off = cb.lut_off;
    let mult_off = cb.mult_off;
    let dim = cb.dim;
    let ltype = cb.lookup_type;
    let lv = cb.lookup_vals;
    let recip = cb.lv_recip;
    let lut_end = lut_off + VORBIS_FAST_LUT_SIZE;
    let mult_end = mult_off + lv;
    guard lut_off >= 0 && lut_off <= lut_end && lut_end <= pool.fast_lut.len else { return false; }
    guard mult_off >= 0 && lv >= 1 && mult_off <= mult_end && mult_end <= VORBIS_MAX_MULTS && mult_end <= pool.mults_f32.len else {
        return false;
    }
    guard dim >= 1 && (ltype == 1 || ltype == 2) else { return false; }
    guard off >= 0 && psize >= 0 && n >= 0 && off + psize <= n * 5 else { return false; }
    guard s0.len >= n && s1.len >= n && s2.len >= n && s3.len >= n && s4.len >= n else {
        return false;
    }

    let lut = pool.fast_lut[lut_off..lut_end];
    let mults = pool.mults_f32[mult_off..mult_end];
    guard lut.len >= VORBIS_FAST_LUT_SIZE && mults.len >= lv else { return false; }

    var bpos = r.byte_pos;
    var buf = r.bit_buf;
    var cnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = buf;
        r.bit_count = cnt;
    }

    var s_idx:  i64 = off / 5;
    var ch_loc: i64 = off - s_idx * 5;
    var v:      i64 = 0;

    while v < psize {
        if cnt < VORBIS_FAST_LUT_BITS {
            let bp = bpos;
            if bp >= 0 && bp < src.len - 3 && cnt <= 32 {
                let w: u64 = src[bp] | ((src[bp + 1] as u64) << 8) |
                    ((src[bp + 2] as u64) << 16) | ((src[bp + 3] as u64) << 24);
                buf |= w << (cnt as! u64);
                cnt += 32;
                bpos = bp + 4;
            } else {
                r.byte_pos = bpos;
                r.bit_buf = buf;
                r.bit_count = cnt;
                r.refill(src);
                bpos = r.byte_pos;
                buf = r.bit_buf;
                cnt = r.bit_count;
            }
        }
        let peek: i64 = (buf & VORBIS_FAST_LUT_MASK) as! i64;
        let entry = lut[peek];
        var sym: i64 = 0;
        if entry >= 0 {
            let clen: i32 = entry >> 24;
            if cnt < clen {
                return false;
            }
            buf >>= (clen as! u64);
            cnt -= clen;
            sym = entry & VORBIS_SYM_MASK;
        } else {
            if entry > -2 || cnt < VORBIS_FAST_LUT_BITS {
                return false;
            }
            var node: i32 = -(entry + 2);
            if node < 0 || node >= VORBIS_MAX_TREE_NODES {
                return false;
            }
            buf >>= (VORBIS_FAST_LUT_BITS as! u64);
            cnt -= VORBIS_FAST_LUT_BITS;
            var found = false;
            for _ in 23 {
                if cnt == 0 {
                    r.byte_pos = bpos;
                    r.bit_buf = buf;
                    r.bit_count = cnt;
                    r.refill(src);
                    bpos = r.byte_pos;
                    buf = r.bit_buf;
                    cnt = r.bit_count;
                    if cnt == 0 {
                        return false;
                    }
                }
                let bit = buf & 1;
                buf >>= 1;
                cnt -= 1;
                guard node >= 0 && node < VORBIS_MAX_TREE_NODES else { return false; }
                let next = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
                if next <= -2 {
                    sym = -(next + 2);
                    found = true;
                    break;
                }
                if next < 0 || next >= VORBIS_MAX_TREE_NODES {
                    return false;
                }
                node = next;
            }
            if !found {
                return false;
            }
        }

        let rem_end = psize - v;
        let step = if dim < rem_end { dim } else { rem_end };
        if ltype == 1 {
            var rem: i64 = sym;
            for _ in step {
                guard s_idx >= 0 && s_idx < n else { break; }
                var m_idx: i64 = 0;
                if lv >= 2 {
                    let q = (((rem as! u64) * recip) >> 39) as! i64;
                    m_idx = rem - q * lv;
                    rem = q;
                }
                guard m_idx >= 0 && m_idx < lv else { return false; }
                let val = mults[m_idx];
                match ch_loc {
                    0 => { s0[s_idx] += val; },
                    1 => { s1[s_idx] += val; },
                    2 => { s2[s_idx] += val; },
                    3 => { s3[s_idx] += val; },
                    _ => { s4[s_idx] += val; },
                }
                ch_loc += 1;
                if ch_loc == 5 {
                    ch_loc = 0;
                    s_idx += 1;
                }
            }
        } else {
            let boff: i64 = sym * dim;
            let b_end = boff + dim;
            guard boff >= 0 && b_end >= boff && b_end <= mults.len else { return false; }
            let mv = mults[boff..b_end];
            guard mv.len >= dim else { return false; }
            for d in step {
                guard s_idx >= 0 && s_idx < n else { break; }
                let val = mv[d];
                match ch_loc {
                    0 => { s0[s_idx] += val; },
                    1 => { s1[s_idx] += val; },
                    2 => { s2[s_idx] += val; },
                    3 => { s3[s_idx] += val; },
                    _ => { s4[s_idx] += val; },
                }
                ch_loc += 1;
                if ch_loc == 5 {
                    ch_loc = 0;
                    s_idx += 1;
                }
            }
        }
        v += step;
    }
    return true;
}

// Fast `checkfree` register-cached Residue 2 6-channel partition decoder writing directly into `s0..s5`.
checkfree fn vorbis_decode_r2_6ch_fast(
    r:     VorbisBitReader&,
    src:   const u8[:],
    pool:  const VorbisBookPool&,
    cb:    const VorbisCodebook&,
    off:   i64,
    psize: i64,
    n:     i64,
    s0:    f32[:],
    s1:    f32[:],
    s2:    f32[:],
    s3:    f32[:],
    s4:    f32[:],
    s5:    f32[:],
) -> bool {
    let lut_off = cb.lut_off;
    let mult_off = cb.mult_off;
    let dim = cb.dim;
    let ltype = cb.lookup_type;
    let lv = cb.lookup_vals;
    let recip = cb.lv_recip;
    let lut_end = lut_off + VORBIS_FAST_LUT_SIZE;
    let mult_end = mult_off + lv;
    guard lut_off >= 0 && lut_off <= lut_end && lut_end <= pool.fast_lut.len else { return false; }
    guard mult_off >= 0 && lv >= 1 && mult_off <= mult_end && mult_end <= VORBIS_MAX_MULTS && mult_end <= pool.mults_f32.len else {
        return false;
    }
    guard dim >= 1 && (ltype == 1 || ltype == 2) else { return false; }
    guard off >= 0 && psize >= 0 && n >= 0 && off + psize <= n * 6 else { return false; }
    guard s0.len >= n && s1.len >= n && s2.len >= n && s3.len >= n && s4.len >= n && s5.len >= n else {
        return false;
    }

    let lut = pool.fast_lut[lut_off..lut_end];
    let mults = pool.mults_f32[mult_off..mult_end];
    guard lut.len >= VORBIS_FAST_LUT_SIZE && mults.len >= lv else { return false; }

    var bpos = r.byte_pos;
    var buf = r.bit_buf;
    var cnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = buf;
        r.bit_count = cnt;
    }

    var s_idx:  i64 = off / 6;
    var ch_loc: i64 = off - s_idx * 6;
    var v:      i64 = 0;

    while v < psize {
        if cnt < VORBIS_FAST_LUT_BITS {
            let bp = bpos;
            if bp >= 0 && bp < src.len - 3 && cnt <= 32 {
                let w: u64 = src[bp] | ((src[bp + 1] as u64) << 8) |
                    ((src[bp + 2] as u64) << 16) | ((src[bp + 3] as u64) << 24);
                buf |= w << (cnt as! u64);
                cnt += 32;
                bpos = bp + 4;
            } else {
                r.byte_pos = bpos;
                r.bit_buf = buf;
                r.bit_count = cnt;
                r.refill(src);
                bpos = r.byte_pos;
                buf = r.bit_buf;
                cnt = r.bit_count;
            }
        }
        let peek: i64 = (buf & VORBIS_FAST_LUT_MASK) as! i64;
        let entry = lut[peek];
        var sym: i64 = 0;
        if entry >= 0 {
            let clen: i32 = entry >> 24;
            if cnt < clen {
                return false;
            }
            buf >>= (clen as! u64);
            cnt -= clen;
            sym = entry & VORBIS_SYM_MASK;
        } else {
            if entry > -2 || cnt < VORBIS_FAST_LUT_BITS {
                return false;
            }
            var node: i32 = -(entry + 2);
            if node < 0 || node >= VORBIS_MAX_TREE_NODES {
                return false;
            }
            buf >>= (VORBIS_FAST_LUT_BITS as! u64);
            cnt -= VORBIS_FAST_LUT_BITS;
            var found = false;
            for _ in 23 {
                if cnt == 0 {
                    r.byte_pos = bpos;
                    r.bit_buf = buf;
                    r.bit_count = cnt;
                    r.refill(src);
                    bpos = r.byte_pos;
                    buf = r.bit_buf;
                    cnt = r.bit_count;
                    if cnt == 0 {
                        return false;
                    }
                }
                let bit = buf & 1;
                buf >>= 1;
                cnt -= 1;
                guard node >= 0 && node < VORBIS_MAX_TREE_NODES else { return false; }
                let next = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
                if next <= -2 {
                    sym = -(next + 2);
                    found = true;
                    break;
                }
                if next < 0 || next >= VORBIS_MAX_TREE_NODES {
                    return false;
                }
                node = next;
            }
            if !found {
                return false;
            }
        }

        let rem_end = psize - v;
        let step = if dim < rem_end { dim } else { rem_end };
        if ltype == 1 {
            var rem: i64 = sym;
            for _ in step {
                guard s_idx >= 0 && s_idx < n else { break; }
                var m_idx: i64 = 0;
                if lv >= 2 {
                    let q = (((rem as! u64) * recip) >> 39) as! i64;
                    m_idx = rem - q * lv;
                    rem = q;
                }
                guard m_idx >= 0 && m_idx < lv else { return false; }
                let val = mults[m_idx];
                match ch_loc {
                    0 => { s0[s_idx] += val; },
                    1 => { s1[s_idx] += val; },
                    2 => { s2[s_idx] += val; },
                    3 => { s3[s_idx] += val; },
                    4 => { s4[s_idx] += val; },
                    _ => { s5[s_idx] += val; },
                }
                ch_loc += 1;
                if ch_loc == 6 {
                    ch_loc = 0;
                    s_idx += 1;
                }
            }
        } else {
            let boff: i64 = sym * dim;
            let b_end = boff + dim;
            guard boff >= 0 && b_end >= boff && b_end <= mults.len else { return false; }
            let mv = mults[boff..b_end];
            guard mv.len >= dim else { return false; }
            for d in step {
                guard s_idx >= 0 && s_idx < n else { break; }
                let val = mv[d];
                match ch_loc {
                    0 => { s0[s_idx] += val; },
                    1 => { s1[s_idx] += val; },
                    2 => { s2[s_idx] += val; },
                    3 => { s3[s_idx] += val; },
                    4 => { s4[s_idx] += val; },
                    _ => { s5[s_idx] += val; },
                }
                ch_loc += 1;
                if ch_loc == 6 {
                    ch_loc = 0;
                    s_idx += 1;
                }
            }
        }
        v += step;
    }
    return true;
}

// Fast fused Residue 2 stereo partition decoder: decodes `psize` interleaved samples
// directly into `spec0` and `spec1` without intermediate `vq_tmp` copies or integer divisions.
inline fn vorbis_decode_r2_stereo_part(
    r:     VorbisBitReader&,
    src:   const u8[:],
    pool:  const VorbisBookPool&,
    bk:    i64,
    off:   i64,
    psize: i64,
    n:     i64,
    spec0: f32[:],
    spec1: f32[:],
) -> bool {
    guard bk >= 0 && bk < pool.count else { return false; }
    let book .= pool.books[bk];
    let dim = book.dim;
    let ltype = book.lookup_type;
    let mult_off = book.mult_off;
    let seq_p = book.seq_p;
    let lv = book.lookup_vals;
    let recip = book.lv_recip;
    let used = book.used_count;
    guard dim >= 1 && ltype >= 1 else { return false; }

    var v: i64 = 0;
    if ltype == 1 {
        guard lv > 0 && mult_off >= 0 && mult_off + lv <= VORBIS_MAX_MULTS && mult_off + lv <= pool.mults_f32.len else { return false; }
        if !seq_p && used != 1 && (off & 1) == 0 && (dim & 1) == 0 && (off + psize) <= n * 2 && spec0.len >= n && spec1.len >= n {
            return vorbis_decode_r2_stereo_fast(r, src, pool, book, off, psize, n, spec0, spec1);
        }
        let mults = pool.mults_f32[mult_off..mult_off + lv];
        while v < psize {
            let sym = vorbis_decode_scalar_cb(r, src, pool, book);
            if sym < 0 {
                return false;
            }
            var rem:  i64 = sym;
            var last: f32 = 0.0;
            for _ in dim {
                var m_idx: i64 = 0;
                if dim == 1 {
                    guard rem >= 0 && rem < mults.len else { return false; }
                    m_idx = rem;
                } else if lv >= 2 {
                    let q = (((rem as! u64) * recip) >> 39) as! i64;
                    m_idx = rem - q * lv;
                    rem = q;
                }
                guard m_idx >= 0 && m_idx < mults.len else { return false; }
                let val = mults[m_idx] + last;
                if seq_p {
                    last = val;
                }
                let flat = off + v;
                let s_idx = flat >> 1;
                if flat >= 0 && s_idx >= 0 && s_idx < n && s_idx < spec0.len && s_idx < spec1.len {
                    if (flat & 1) == 0 {
                        spec0[s_idx] += val;
                    } else {
                        spec1[s_idx] += val;
                    }
                }
                v += 1;
            }
        }
        return true;
    }

    // Lookup type 2.
    let mult_end = mult_off + pool.books[bk].lookup_vals;
    guard mult_off >= 0 && mult_end <= VORBIS_MAX_MULTS && mult_end <= pool.mults_f32.len else { return false; }
    let mults2 = pool.mults_f32[mult_off..mult_end];
    while v < psize {
        let sym = vorbis_decode_scalar_cb(r, src, pool, book);
        if sym < 0 {
            return false;
        }
        let boff: i64 = sym * dim;
        guard boff >= 0 && boff + dim <= mults2.len else {
            return false;
        }
        var last: f32 = 0.0;
        for d in dim {
            let val = mults2[boff + d] + last;
            if seq_p {
                last = val;
            }
            let flat = off + v;
            let s_idx = flat >> 1;
            if flat >= 0 && s_idx >= 0 && s_idx < n && s_idx < spec0.len && s_idx < spec1.len {
                if (flat & 1) == 0 {
                    spec0[s_idx] += val;
                } else {
                    spec1[s_idx] += val;
                }
            }
            v += 1;
        }
    }
    return true;
}

// Compact `checkfree` register-cached Residue 1 / mono Residue 2 partition decoder.
// Fast leaf `checkfree` Residue 1 / flat Residue 2 partition decoder with pre-expanded VQ and all-zero skip.
checkfree fn vorbis_decode_r1_fast(
    r:     VorbisBitReader&,
    src:   const u8[:],
    pool:  const VorbisBookPool&,
    cb:    const VorbisCodebook&,
    off:   i64,
    psize: i64,
    n:     i64,
    spec:  f32[:],
) -> bool {
    let lut_off = cb.lut_off;
    let mult_off = cb.mult_off;
    let vq_off = cb.vq_off;
    let dim = cb.dim;
    let ltype = cb.lookup_type;
    let lv = cb.lookup_vals;
    let recip = cb.lv_recip;
    let lut_end = lut_off + VORBIS_FAST_LUT_SIZE;
    let mult_end = mult_off + lv;
    guard lut_off >= 0 && lut_off <= lut_end && lut_end <= pool.fast_lut.len else { return false; }
    guard mult_off >= 0 && lv >= 1 && mult_off <= mult_end && mult_end <= VORBIS_MAX_MULTS && mult_end <= pool.mults_f32.len else {
        return false;
    }
    guard dim >= 1 && (ltype == 1 || ltype == 2) else { return false; }
    let dst_end = off + psize;
    guard off >= 0 && psize >= 0 && n >= 0 && dst_end >= off && dst_end <= n && dst_end <= spec.len else {
        return false;
    }

    let use_vq = vq_off >= 0;
    let vq_len = cb.entries * dim;
    let vq_lo = if use_vq { vq_off } else { 0 };
    let vq_hi = if use_vq { vq_off + vq_len } else { 0 };
    guard vq_lo >= 0 && vq_lo <= vq_hi && vq_hi <= pool.vq_flat.len else { return false; }
    let lut = pool.fast_lut[lut_off..lut_end];
    let mults = pool.mults_f32[mult_off..mult_end];
    let vq_tab = if use_vq { pool.vq_flat[vq_lo..vq_hi] } else { mults };
    let dst = spec[off..dst_end];
    guard lut.len >= VORBIS_FAST_LUT_SIZE && mults.len >= lv && dst.len >= psize else { return false; }
    let has_flat = use_vq || ltype == 2;
    let tab_cap = vq_tab.len;

    var bpos = r.byte_pos;
    var buf = r.bit_buf;
    var cnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = buf;
        r.bit_count = cnt;
    }

    var v: i64 = 0;
    while v < psize {
        if cnt < VORBIS_FAST_LUT_BITS {
            let bp = bpos;
            if bp >= 0 && bp < src.len - 3 && cnt <= 32 {
                let w: u64 = src[bp] | ((src[bp + 1] as u64) << 8) |
                    ((src[bp + 2] as u64) << 16) | ((src[bp + 3] as u64) << 24);
                buf |= w << (cnt as! u64);
                cnt += 32;
                bpos = bp + 4;
            } else {
                var bp2 = bp;
                while cnt <= 56 {
                    if bp2 < 0 || bp2 >= src.len {
                        break;
                    }
                    let b: u64 = src[bp2];
                    buf |= b << (cnt as! u64);
                    cnt += 8;
                    bp2 += 1;
                }
                bpos = bp2;
            }
        }
        let peek: i64 = (buf & VORBIS_FAST_LUT_MASK) as! i64;
        let entry = lut[peek];
        var sym: i64 = 0;
        if entry >= 0 {
            let clen: i32 = entry >> 24;
            if cnt < clen {
                return false;
            }
            buf >>= (clen as! u64);
            cnt -= clen;
            if (entry & VORBIS_ZERO_VEC_BIT) != 0 {
                v += dim;
                continue;
            }
            sym = entry & VORBIS_SYM_MASK;
        } else {
            if entry > -2 || cnt < VORBIS_FAST_LUT_BITS {
                return false;
            }
            var node: i32 = -(entry + 2);
            if node < 0 || node >= VORBIS_MAX_TREE_NODES {
                return false;
            }
            buf >>= (VORBIS_FAST_LUT_BITS as! u64);
            cnt -= VORBIS_FAST_LUT_BITS;
            var found = false;
            for _ in 23 {
                if cnt == 0 {
                    var bp2 = bpos;
                    while cnt <= 56 {
                        if bp2 < 0 || bp2 >= src.len {
                            break;
                        }
                        let b: u64 = src[bp2];
                        buf |= b << (cnt as! u64);
                        cnt += 8;
                        bp2 += 1;
                    }
                    bpos = bp2;
                    if cnt == 0 {
                        return false;
                    }
                }
                let bit = buf & 1;
                buf >>= 1;
                cnt -= 1;
                guard node >= 0 && node < VORBIS_MAX_TREE_NODES else { return false; }
                let next = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
                if next <= -2 {
                    sym = -(next + 2);
                    found = true;
                    break;
                }
                if next < 0 || next >= VORBIS_MAX_TREE_NODES {
                    return false;
                }
                node = next;
            }
            if !found {
                return false;
            }
        }

        if has_flat {
            let base = sym * dim;
            let b_end = base + dim;
            let vi = v;
            guard base >= 0 && b_end >= base && b_end <= tab_cap else { return false; }
            if dim == 2 && vi >= 0 && vi < psize - 1 && vi < dst.len - 1 && base < tab_cap - 1 {
                dst[vi] += vq_tab[base];
                dst[vi + 1] += vq_tab[base + 1];
                v = vi + 2;
            } else if dim == 4 && vi >= 0 && vi < psize - 3 && vi < dst.len - 3 && base < tab_cap - 3 {
                dst[vi] += vq_tab[base];
                dst[vi + 1] += vq_tab[base + 1];
                dst[vi + 2] += vq_tab[base + 2];
                dst[vi + 3] += vq_tab[base + 3];
                v = vi + 4;
            } else if dim == 8 && vi >= 0 && vi < psize - 7 && vi < dst.len - 7 && base < tab_cap - 7 {
                dst[vi] += vq_tab[base];
                dst[vi + 1] += vq_tab[base + 1];
                dst[vi + 2] += vq_tab[base + 2];
                dst[vi + 3] += vq_tab[base + 3];
                dst[vi + 4] += vq_tab[base + 4];
                dst[vi + 5] += vq_tab[base + 5];
                dst[vi + 6] += vq_tab[base + 6];
                dst[vi + 7] += vq_tab[base + 7];
                v = vi + 8;
            } else {
                let mv = vq_tab[base..b_end];
                guard mv.len >= dim else { return false; }
                for d in dim {
                    guard v >= 0 && v < psize else { break; }
                    dst[v] += mv[d];
                    v += 1;
                }
            }
        } else {
            var rem: i64 = sym;
            for _ in dim {
                guard v >= 0 && v < psize else { break; }
                var m_idx: i64 = 0;
                if dim == 1 {
                    m_idx = rem;
                } else if lv >= 2 {
                    let q = (((rem as! u64) * recip) >> 39) as! i64;
                    m_idx = rem - q * lv;
                    rem = q;
                }
                guard m_idx >= 0 && m_idx < lv else { return false; }
                dst[v] += mults[m_idx];
                v += 1;
            }
        }
    }
    return true;
}

// Fast fused Residue 1 / mono Residue 2 partition decoder: adds `psize` samples directly into `spec`.
fn vorbis_decode_r1_part(
    r:     VorbisBitReader&,
    src:   const u8[:],
    pool:  const VorbisBookPool&,
    bk:    i64,
    off:   i64,
    psize: i64,
    n:     i64,
    spec:  f32[:],
) -> bool {
    guard bk >= 0 && bk < pool.count else { return false; }
    let book .= pool.books[bk];
    let dim = book.dim;
    let ltype = book.lookup_type;
    let mult_off = book.mult_off;
    let seq_p = book.seq_p;
    let lv = book.lookup_vals;
    let recip = book.lv_recip;
    guard dim >= 1 && ltype >= 1 else { return false; }
    if !seq_p && book.used_count != 1 && (ltype == 1 || ltype == 2) && off >= 0 && psize >= 0 && off + psize <= n && spec.len >= n {
        return vorbis_decode_r1_fast(r, src, pool, book, off, psize, n, spec);
    }

    var v: i64 = 0;
    if ltype == 1 {
        guard lv > 0 && mult_off >= 0 && mult_off + lv <= VORBIS_MAX_MULTS else { return false; }
        while v < psize {
            let sym = vorbis_decode_scalar_cb(r, src, pool, book);
            if sym < 0 {
                return false;
            }
            var rem:  i64 = sym;
            var last: f32 = 0.0;
            for _ in dim {
                var m_idx: i64 = 0;
                if dim == 1 {
                    guard rem >= 0 && rem < lv else { return false; }
                    m_idx = rem;
                } else if lv >= 2 {
                    let q = (((rem as! u64) * recip) >> 39) as! i64;
                    m_idx = rem - q * lv;
                    guard m_idx >= 0 && m_idx < lv else { return false; }
                    rem = q;
                    guard m_idx >= 0 && m_idx < lv else { return false; }
                }
                let val = pool.mults_f32[mult_off + m_idx] + last;
                if seq_p {
                    last = val;
                }
                let idx = off + v;
                if idx >= 0 && idx < n && idx < spec.len {
                    spec[idx] += val;
                }
                v += 1;
            }
        }
        return true;
    }

    while v < psize {
        let sym = vorbis_decode_scalar_cb(r, src, pool, book);
        if sym < 0 {
            return false;
        }
        let base = mult_off + sym * dim;
        guard base >= 0 && base + dim <= mult_off + pool.books[bk].lookup_vals && base + dim <= VORBIS_MAX_MULTS else {
            return false;
        }
        var last: f32 = 0.0;
        for d in dim {
            let val = pool.mults_f32[base + d] + last;
            if seq_p {
                last = val;
            }
            let idx = off + v;
            if idx < n {
                spec[idx] += val;
            }
            v += 1;
        }
    }
    return true;
}

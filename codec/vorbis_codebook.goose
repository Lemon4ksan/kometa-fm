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
const VORBIS_FAST_LUT_BITS:   i32 = 8;
const VORBIS_FAST_LUT_SIZE:   i64 = 256;
const VORBIS_FAST_LUT_POOL:   i64 = 16384; // 64 * 256
const VORBIS_HUFF_NODE_EMPTY: i32 = -1;

// LSB-first 64-bit bitstream reader for Xiph Vorbis I packets.
struct VorbisBitReader {
    byte_pos:  i64 = 0,
    bit_buf:   u64 = 0,
    bit_count: i32 = 0,
}

// Refills `r.bit_buf` LSB-first until `bit_count > 56` or `src` is exhausted.
checkfree fn refill(r: VorbisBitReader&, src: const u8[:]) {
    var pos = r.byte_pos;
    guard pos >= 0 && pos < src.len else { return; }
    while r.bit_count <= 56 && pos < src.len {
        let b:  u64 = src[pos];
        let sh: u64 = r.bit_count as! u64;
        r.bit_buf |= b << sh;
        r.bit_count += 8;
        pos += 1;
    }
    r.byte_pos = pos;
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
    var x = v;
    var n: i32 = 0;
    while x > 0 {
        n += 1;
        x >>= 1;
    }
    return n;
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
    tree_root:   i32  = -1,
    lut_off:     i64  = 0,
    lookup_type: u8   = 0,
    min_val:     f32  = 0.0,
    delta_val:   f32  = 0.0,
    seq_p:       bool = false,
    lookup_vals: i64  = 0,
    mult_off:    i64  = 0,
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
    // 8-bit fast LUT per codebook (`cb * 256 + peek8`):
    // `>= 0`: `(bit_len << 24) | sym`; `< 0`: `-(next_node + 1)` after consuming 8 bits (or `-1` invalid).
    fast_lut:   i32[16384] = [-1; 16384],
    mult_count: i64        = 0,
    mults:      u16[8192]  = [0; 8192],
}

fn reset(pool: VorbisBookPool&) {
    pool.count = 0;
    pool.node_count = 0;
    pool.mult_count = 0;
}

fn vorbis_pool_alloc_node(pool: VorbisBookPool&) -> i32 {
    guard pool.node_count < VORBIS_MAX_TREE_NODES else { return -1; }
    let idx = pool.node_count as! i32;
    pool.child0[idx] = VORBIS_HUFF_NODE_EMPTY;
    pool.child1[idx] = VORBIS_HUFF_NODE_EMPTY;
    pool.node_count += 1;
    return idx;
}

// Inserts symbol `sym` at exact `code_len` into the leftmost available leaf slot of the canonical Vorbis tree.
fn vorbis_tree_insert(pool: VorbisBookPool&, root: i32, sym: i32, code_len: i32) -> bool {
    guard root >= 0 && code_len >= 1 && code_len <= 32 else { return false; }
    // Track path for iterative leftmost-slot search (depth <= 32).
    var path_node: i32[33] = [0; 33];
    var path_side: u8[33]  = [0; 33];
    var depth:     i32     = 0;
    path_node[0] = root;
    path_side[0] = 0;

    loop {
        let cur = path_node[depth];
        let side = path_side[depth];
        if side >= 2 {
            if depth == 0 {
                return false;
            }
            depth -= 1;
            path_side[depth] += 1;
            continue;
        }
        let child = if side == 0 { pool.child0[cur] } else { pool.child1[cur] };
        if depth + 1 == code_len {
            if child == VORBIS_HUFF_NODE_EMPTY {
                let leaf: i32 = -(sym + 2);
                if side == 0 {
                    pool.child0[cur] = leaf;
                } else {
                    pool.child1[cur] = leaf;
                }
                return true;
            }
            path_side[depth] += 1;
        } else {
            if child == VORBIS_HUFF_NODE_EMPTY {
                let nn = vorbis_pool_alloc_node(pool);
                guard nn >= 0 else { return false; }
                if side == 0 {
                    pool.child0[cur] = nn;
                } else {
                    pool.child1[cur] = nn;
                }
                depth += 1;
                path_node[depth] = nn;
                path_side[depth] = 0;
            } else if child >= 0 {
                depth += 1;
                path_node[depth] = child;
                path_side[depth] = 0;
            } else {
                // Already a leaf above our target depth -> try right sibling.
                path_side[depth] += 1;
            }
        }
    }
}

// Builds the 256-entry 8-bit fast LUT for codebook `cb_idx` by walking the binary tree.
fn vorbis_build_fast_lut(pool: VorbisBookPool&, cb_idx: i64) {
    let cb = pool.books[cb_idx];
    let base = cb_idx * VORBIS_FAST_LUT_SIZE;
    pool.books[cb_idx].lut_off = base;

    if cb.used_count == 1 && cb.single_sym >= 0 {
        for p in VORBIS_FAST_LUT_SIZE {
            pool.fast_lut[base + p] = cb.single_sym;
        }
        return;
    }
    if cb.tree_root < 0 {
        for p in VORBIS_FAST_LUT_SIZE {
            pool.fast_lut[base + p] = -1;
        }
        return;
    }

    for p in VORBIS_FAST_LUT_SIZE {
        var node = cb.tree_root;
        var entry: i32 = -1;
        for b in VORBIS_FAST_LUT_BITS {
            let bit = (p >> b) & 1;
            let next = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
            if next <= -2 {
                let sym = -(next + 2);
                entry = ((b + 1) << 24) | sym;
                break;
            } else if next >= 0 {
                node = next;
                if b + 1 == VORBIS_FAST_LUT_BITS {
                    entry = -(node + 1);
                }
            } else {
                entry = -1;
                break;
            }
        }
        pool.fast_lut[base + p] = entry;
    }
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

    var cb = VorbisCodebook {
        dim:     dim_u,
        entries: ent_u,
        ..
    };

    let root = vorbis_pool_alloc_node(pool);
    guard root >= 0 else { return CodecError.OutputBufferTooSmall; }
    cb.tree_root = root;

    var used:     i64 = 0;
    var last_sym: i32 = -1;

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
            guard vorbis_tree_insert(pool, root, sym as! i32, clen) else {
                return CodecError.InvalidHuffmanCode;
            }
            used += 1;
            last_sym = sym as! i32;
        }
    } else {
        let start_len_m1, ok_sl = r.read_bits(src, 5);
        guard ok_sl else { return CodecError.CorruptedBitstream; }
        var cur_len: i32 = (start_len_m1 as! i32) + 1;
        var cur_ent: i64 = 0;
        while cur_ent < cb.entries {
            let rem = (cb.entries - cur_ent) as! i32;
            let nbits = vorbis_ilog(rem);
            let cnt_u, ok_c = r.read_bits(src, nbits);
            guard ok_c else { return CodecError.CorruptedBitstream; }
            let cnt: i64 = cnt_u;
            guard cur_ent + cnt <= cb.entries else { return CodecError.InvalidHuffmanCode; }
            for k in cnt {
                let sym = (cur_ent + k) as! i32;
                guard vorbis_tree_insert(pool, root, sym, cur_len) else {
                    return CodecError.InvalidHuffmanCode;
                }
                used += 1;
                last_sym = sym;
            }
            cur_ent += cnt;
            cur_len += 1;
        }
    }

    cb.used_count = used;
    if used == 1 {
        cb.single_sym = last_sym;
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
        cb.mult_off = pool.mult_count;
        for i in nvals {
            let mv, ok_m = r.read_bits(src, vbits);
            guard ok_m else { return CodecError.CorruptedBitstream; }
            pool.mults[pool.mult_count + i] = mv as! u16;
        }
        pool.mult_count += nvals;
    }

    pool.books[cb_idx] = cb;
    vorbis_build_fast_lut(pool, cb_idx);
    return CodecError.None;
}

// Decodes one Huffman scalar symbol from codebook `cb_idx` using the 8-bit fast LUT + tree fallback.
fn vorbis_decode_scalar(
    r:      VorbisBitReader&,
    src:    const u8[:],
    pool:   const VorbisBookPool&,
    cb_idx: i64,
) -> i32, bool {
    guard cb_idx >= 0 && cb_idx < pool.count else { return 0, false; }
    let cb = pool.books[cb_idx];
    if cb.used_count == 1 && cb.single_sym >= 0 {
        // Consume 1 bit if a single-entry codebook has a 1-bit codeword.
        if cb.tree_root >= 0 && (pool.child0[cb.tree_root] <= -2 || pool.child1[cb.tree_root] <= -2) {
            let _, _ = r.read_bits(src, 1);
        }
        return cb.single_sym, true;
    }

    if r.bit_count < VORBIS_FAST_LUT_BITS {
        r.refill(src);
    }
    let peek: i64 = (r.bit_buf & 0xFF) as! i64;
    let entry = pool.fast_lut[cb.lut_off + peek];
    if entry >= 0 {
        let clen: i32 = entry >> 24;
        guard r.bit_count >= clen else { return 0, false; }
        r.bit_buf >>= (clen as! u64);
        r.bit_count -= clen;
        return entry & 0x00FFFFFF, true;
    }

    guard r.bit_count >= VORBIS_FAST_LUT_BITS else { return 0, false; }
    var node: i32 = -(entry + 1);
    guard node >= 0 else { return 0, false; }
    r.bit_buf >>= (VORBIS_FAST_LUT_BITS as! u64);
    r.bit_count -= VORBIS_FAST_LUT_BITS;

    for _ in 25 {
        if r.bit_count == 0 {
            r.refill(src);
            guard r.bit_count > 0 else { return 0, false; }
        }
        let bit = r.bit_buf & 1;
        r.bit_buf >>= 1;
        r.bit_count -= 1;
        let next = if bit == 0 { pool.child0[node] } else { pool.child1[node] };
        if next <= -2 {
            return -(next + 2), true;
        }
        guard next >= 0 else { return 0, false; }
        node = next;
    }
    return 0, false;
}

// Decodes one VQ vector (`cb.dim` floats) into `out[0..cb.dim]`.
fn vorbis_decode_vq(
    r:      VorbisBitReader&,
    src:    const u8[:],
    pool:   const VorbisBookPool&,
    cb_idx: i64,
    out:    f32[:],
) -> bool {
    let sym, ok = vorbis_decode_scalar(r, src, pool, cb_idx);
    guard ok else { return false; }
    let cb = pool.books[cb_idx];
    guard cb.dim <= out.len && cb.lookup_type >= 1 else { return false; }

    var last: f32 = 0.0;
    if cb.lookup_type == 1 {
        var idx_div: i64 = 1;
        let lv = cb.lookup_vals;
        guard lv > 0 else { return false; }
        for i in cb.dim {
            let m_idx = (sym / idx_div) % lv;
            let mv: f32 = pool.mults[cb.mult_off + m_idx];
            let v = mv * cb.delta_val + cb.min_val + last;
            out[i] = v;
            if cb.seq_p {
                last = v;
            }
            idx_div *= lv;
        }
        return true;
    }

    // Lookup type 2: explicit direct table.
    let base = cb.mult_off + sym * cb.dim;
    guard base + cb.dim <= VORBIS_MAX_MULTS else { return false; }
    for i in cb.dim {
        let mv: f32 = pool.mults[base + i];
        let v = mv * cb.delta_val + cb.min_val + last;
        out[i] = v;
        if cb.seq_p {
            last = v;
        }
    }
    return true;
}

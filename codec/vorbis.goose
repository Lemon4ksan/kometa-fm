// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Xiph Vorbis I decoder (1..6 ch, blocksizes 64..8192, Floor 0/1, Residue 0/1/2).
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, UFCS method API.
namespace kometa_codec;

import std;
import .types;
import .ogg_packet;
import .vorbis_tables;
import .vorbis_codebook;

const VORBIS_MAX_CHANNELS:      i64 = 6;
const VORBIS_MAX_BLOCKSIZE:     i64 = 8192;
const VORBIS_MAX_HALF_BLOCK:    i64 = 4096;
const VORBIS_MAX_QUARTER_BLOCK: i64 = 2048;
const VORBIS_MAX_FLOORS:        i64 = 64;
const VORBIS_MAX_RESIDUES:      i64 = 64;
const VORBIS_MAX_MAPPINGS:      i64 = 64;
const VORBIS_MAX_MODES:         i64 = 64;
const VORBIS_MAX_FLOOR_PTS:     i64 = 65;
const VORBIS_FLOOR0_MAX_ORDER:  i64 = 255;
const VORBIS_FLOOR0_MAX_BOOKS:  i64 = 16;
const VORBIS_FLOOR0_DB_SCALE:   f64 = 0.11512925;

const VORBIS_FLOOR1_RANGES: i32[4] = [256, 128, 86, 64];

// Parsed Vorbis I identification header parameters.
struct VorbisInfo {
    channels:    u8  = 0,
    sample_rate: u32 = 0,
    blocksize_0: i64 = 0,
    blocksize_1: i64 = 0,
}

// Floor 0 configuration (Xiph Vorbis I Section 7.1).
struct VorbisFloor0 {
    order:         i64    = 0,
    rate:          i64    = 0,
    bark_map_size: i64    = 0,
    amp_bits:      i32    = 0,
    amp_offset:    i32    = 0,
    num_books:     i64    = 0,
    book_list:     u8[16] = [0; 16],
}

// Floor 1 configuration (Xiph Vorbis I Section 7.2).
struct VorbisFloor1 {
    partitions:     i64      = 0,
    part_class:     u8[32]   = [0; 32],
    class_dim:      u8[16]   = [0; 16],
    class_subs:     u8[16]   = [0; 16],
    class_master:   u8[16]   = [0; 16],
    subclass_books: i16[128] = [0; 128], // 16 classes x 8 subclasses
    multiplier:     i32      = 1,
    rangebits:      i32      = 0,
    values:         i64      = 0,
    x_list:         i32[65]  = [0; 65],
    sort_order:     u8[65]   = [0; 65],
    low_nb:         u8[65]   = [0; 65],
    high_nb:        u8[65]   = [0; 65],
    pred_adx_recip: u64[65]  = [0; 65],
}

// Residue 0/1/2 configuration (Xiph Vorbis I Section 8.6).
struct VorbisResidue {
    res_type:        u8       = 0,
    begin:           i64      = 0,
    end:             i64      = 0,
    partition_size:  i64      = 0,
    classifications: i64      = 0,
    cls_recip:       u64      = 0, // ceil(2^39 / classifications) for division-free class unpack
    max_pass:        i64      = 0,
    classbook:       i64      = 0,
    cascade:         u8[64]   = [0; 64],
    books:           i16[512] = [-1; 512], // 64 classes x 8 passes
}

// Channel mapping configuration (Xiph Vorbis I Section 4.2.4).
struct VorbisMapping {
    submaps:        i64    = 1,
    coupling_steps: i64    = 0,
    magnitude:      u8[16] = [0; 16],
    angle:          u8[16] = [0; 16],
    mux:            u8[6]  = [0; 6],
    submap_floor:   u8[16] = [0; 16],
    submap_residue: u8[16] = [0; 16],
}

// Frame mode configuration (Xiph Vorbis I Section 4.2.4).
struct VorbisMode {
    blockflag: u8 = 0,
    mapping:   u8 = 0,
}

// Stateful zero-allocation Ogg Vorbis I decoder (pass by `OggVorbisDecoder&`).
struct OggVorbisDecoder {
    ogg:            OggPacketReader   = OggPacketReader { .. },
    info:           VorbisInfo        = VorbisInfo { .. },
    books:          VorbisBookPool    = VorbisBookPool { .. },
    floor_count:    i64               = 0,
    floor_types:    u8[64]            = [0; 64],
    floors0:        VorbisFloor0[64]  = [VorbisFloor0 { .. }; 64],
    floors:         VorbisFloor1[64]  = [VorbisFloor1 { .. }; 64],
    res_count:      i64               = 0,
    residues:       VorbisResidue[64] = [VorbisResidue { .. }; 64],
    map_count:      i64               = 0,
    mappings:       VorbisMapping[64] = [VorbisMapping { .. }; 64],
    mode_count:     i64               = 0,
    modes:          VorbisMode[64]    = [VorbisMode { .. }; 64],
    win0:           f32[4096]         = [0.0; 4096],
    win0_rev:       f32[4096]         = [0.0; 4096],
    win1:           f32[4096]         = [0.0; 4096],
    win1_rev:       f32[4096]         = [0.0; 4096],
    tw_re0:         f32[2048]         = [0.0; 2048],
    tw_im0:         f32[2048]         = [0.0; 2048],
    tw_re_br0:      f32[2048]         = [0.0; 2048],
    tw_im_br0:      f32[2048]         = [0.0; 2048],
    fft_re0:        f32[2048]         = [0.0; 2048],
    fft_im0:        f32[2048]         = [0.0; 2048],
    r4_tw0:         f32[2432]         = [0.0; 2432],
    bitrev0:        u16[2048]         = [0; 2048],
    tw_re1:         f32[2048]         = [0.0; 2048],
    tw_im1:         f32[2048]         = [0.0; 2048],
    tw_re_br1:      f32[2048]         = [0.0; 2048],
    tw_im_br1:      f32[2048]         = [0.0; 2048],
    fft_re1:        f32[2048]         = [0.0; 2048],
    fft_im1:        f32[2048]         = [0.0; 2048],
    r4_tw1:         f32[2432]         = [0.0; 2432],
    bitrev1:        u16[2048]         = [0; 2048],
    prev_right:     f32[24576]        = [0.0; 24576], // 6 ch x 4096
    spec:           f32[24576]        = [0.0; 24576], // 6 ch x 4096
    work_re:        f32[2048]         = [0.0; 2048],
    work_im:        f32[2048]         = [0.0; 2048],
    cur_pcm:        f32[8192]         = [0.0; 8192],
    res_classes:    u8[24576]         = [0; 24576],
    r2_buf:         f32[6160]         = [0.0; 6160],
    f0_lsp:         f32[1536]         = [0.0; 1536], // 6 ch x 256
    f0_map0:        u16[4096]         = [0; 4096],
    f0_map1:        u16[4096]         = [0; 4096],
    f0_map0_fl:     i64               = -1,
    f0_map1_fl:     i64               = -1,
    prev_n:         i64               = 0,
    has_prev:       bool              = false,
    headers_parsed: bool              = false,
}

// Resets codebook/header tables and overlap-add history without altering `dec.ogg`.
fn vorbis_reset_codec_state(dec: OggVorbisDecoder&) {
    dec.books.reset();
    dec.floor_count = 0;
    dec.res_count = 0;
    dec.map_count = 0;
    dec.mode_count = 0;
    dec.f0_map0_fl = -1;
    dec.f0_map1_fl = -1;
    dec.prev_n = 0;
    dec.has_prev = false;
    dec.headers_parsed = false;
    for i in (VORBIS_MAX_CHANNELS * VORBIS_MAX_HALF_BLOCK) {
        dec.prev_right[i] = 0.0;
    }
}

// Resets packet reader, overlap-add history, and header state.
fn reset(dec: OggVorbisDecoder&) {
    dec.ogg.reset();
    vorbis_reset_codec_state(dec);
}

// Converts parsed Vorbis identification parameters to `AudioStreamInfo`.
fn to_audio_info(dec: const OggVorbisDecoder&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.OggVorbis,
        sample_rate:     dec.info.sample_rate,
        channels:        dec.info.channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Parses one Floor 0 definition (Xiph Vorbis I Section 7.1.2).
fn vorbis_parse_floor0(
    r:    VorbisBitReader&,
    src:  const u8[:],
    pool: const VorbisBookPool&,
    f:    VorbisFloor0&,
) -> CodecError {
    let ord_u, ok_o = r.read_bits(src, 8);
    let rate_u, ok_r = r.read_bits(src, 16);
    let bms_u, ok_b = r.read_bits(src, 16);
    let ab_u, ok_ab = r.read_bits(src, 6);
    let ao_u, ok_ao = r.read_bits(src, 8);
    let nb_m1, ok_nb = r.read_bits(src, 4);
    guard ok_o && ok_r && ok_b && ok_ab && ok_ao && ok_nb else {
        return CodecError.CorruptedBitstream;
    }
    guard ord_u >= 1 && ord_u <= VORBIS_FLOOR0_MAX_ORDER else {
        return CodecError.InvalidHeader;
    }
    guard rate_u >= 1 && bms_u >= 1 && ab_u <= 32 else {
        return CodecError.InvalidHeader;
    }
    let nb: i64 = (nb_m1 as i64) + 1;
    guard nb >= 1 && nb <= VORBIS_FLOOR0_MAX_BOOKS else {
        return CodecError.InvalidHeader;
    }
    f.order = ord_u;
    f.rate = rate_u;
    f.bark_map_size = bms_u;
    f.amp_bits = ab_u as! i32;
    f.amp_offset = ao_u as! i32;
    f.num_books = nb;
    for j in nb {
        let bk, ok_bk = r.read_bits(src, 8);
        guard ok_bk else { return CodecError.CorruptedBitstream; }
        guard bk < pool.count && bk < pool.books.len else { return CodecError.InvalidHeader; }
        let ltype = pool.books[bk].lookup_type;
        guard ltype >= 1 && ltype <= 2 else { return CodecError.InvalidHeader; }
        f.book_list[j] = bk as! u8;
    }
    return CodecError.None;
}

// Parses one Floor 1 definition and precomputes `sort_order`, `low_nb`, and `high_nb`.
fn vorbis_parse_floor1(
    r:      VorbisBitReader&,
    src:    const u8[:],
    cb_cnt: i64,
    f:      VorbisFloor1&,
) -> CodecError {
    let parts_u, ok_p = r.read_bits(src, 5);
    guard ok_p else { return CodecError.CorruptedBitstream; }
    let parts: i64 = parts_u;
    guard parts <= 31 else { return CodecError.InvalidHeader; }
    f.partitions = parts;

    var max_class: i64 = -1;
    for i in parts {
        let c, ok_c = r.read_bits(src, 4);
        guard ok_c else { return CodecError.CorruptedBitstream; }
        f.part_class[i] = c as! u8;
        if c > max_class {
            max_class = c;
        }
    }

    guard max_class >= -1 && max_class < f.class_dim.len else { return CodecError.InvalidHeader; }
    for i in (max_class + 1) {
        let d_m1, ok_d = r.read_bits(src, 3);
        let subs, ok_s = r.read_bits(src, 2);
        guard ok_d && ok_s else { return CodecError.CorruptedBitstream; }
        f.class_dim[i] = (d_m1 as! u8) + 1;
        f.class_subs[i] = subs as! u8;
        if subs != 0 {
            let m, ok_m = r.read_bits(src, 8);
            guard ok_m else { return CodecError.CorruptedBitstream; }
            guard m < cb_cnt else { return CodecError.InvalidHeader; }
            f.class_master[i] = m as! u8;
        } else {
            f.class_master[i] = 0;
        }
        let nsub: i64 = 1 << subs;
        for j in nsub {
            let sb, ok_sb = r.read_bits(src, 8);
            guard ok_sb else { return CodecError.CorruptedBitstream; }
            let book = (sb as! i16) - 1;
            guard book < cb_cnt else { return CodecError.InvalidHeader; }
            f.subclass_books[i * 8 + j] = book;
        }
    }

    let mult_m1, ok_ml = r.read_bits(src, 2);
    let rbits, ok_rb = r.read_bits(src, 4);
    guard ok_ml && ok_rb else { return CodecError.CorruptedBitstream; }
    f.multiplier = (mult_m1 as! i32) + 1;
    f.rangebits = rbits as! i32;

    f.x_list[0] = 0;
    f.x_list[1] = 1 << rbits;
    var vals: i64 = 2;
    for i in parts {
        let c: i64 = f.part_class[i];
        guard c < f.class_dim.len else { return CodecError.InvalidHeader; }
        let dim: i64 = f.class_dim[c];
        guard vals + dim <= VORBIS_MAX_FLOOR_PTS else { return CodecError.InvalidHeader; }
        for _ in dim {
            let x, ok_x = r.read_bits(src, f.rangebits);
            guard ok_x else { return CodecError.CorruptedBitstream; }
            f.x_list[vals] = x as! i32;
            vals += 1;
        }
    }
    f.values = vals;

    // Precompute low_neighbor and high_neighbor per Xiph Section 9.2.4/9.2.5 and check uniqueness.
    guard vals >= 2 && vals <= f.x_list.len else { return CodecError.InvalidHeader; }
    for i in 2..vals {
        let xi = f.x_list[i];
        var lo_idx: i64 = 0;
        var lo_x:   i32 = -1;
        var hi_idx: i64 = 1;
        var hi_x:   i32 = 1000000;
        for j in i {
            let xj = f.x_list[j];
            guard xj != xi else { return CodecError.InvalidHeader; }
            if xj < xi && xj > lo_x {
                lo_x = xj;
                lo_idx = j;
            }
            if xj > xi && xj < hi_x {
                hi_x = xj;
                hi_idx = j;
            }
        }
        f.low_nb[i] = lo_idx as! u8;
        f.high_nb[i] = hi_idx as! u8;
        guard hi_idx < f.x_list.len && lo_idx < f.x_list.len else { return CodecError.InvalidHeader; }
        let adx: i64 = f.x_list[hi_idx] - f.x_list[lo_idx];
        f.pred_adx_recip[i] = if adx > 0 {
            (((1 as u64) << 40) + (adx as! u64) - 1) / (adx as! u64)
        } else {
            0
        };
    }

    // Insertion-sort point indices by `x_list` ascending for `render_line`.
    for i in vals {
        f.sort_order[i] = i as! u8;
    }
    for i in 1..vals {
        let key = f.sort_order[i];
        let key_i: i64 = key;
        guard key_i < f.x_list.len else { return CodecError.InvalidHeader; }
        let key_x = f.x_list[key_i];
        var j = i - 1;
        while j >= 0 {
            let sj: i64 = f.sort_order[j];
            guard sj < f.x_list.len else { break; }
            if f.x_list[sj] <= key_x {
                break;
            }
            f.sort_order[j + 1] = f.sort_order[j];
            j -= 1;
        }
        f.sort_order[j + 1] = key;
    }
    return CodecError.None;
}

// Parses one Residue 0/1/2 configuration.
fn vorbis_parse_residue(
    r:      VorbisBitReader&,
    src:    const u8[:],
    rtype:  u8,
    cb_cnt: i64,
    res:    VorbisResidue&,
) -> CodecError {
    let beg, ok0 = r.read_bits(src, 24);
    let end, ok1 = r.read_bits(src, 24);
    let psz, ok2 = r.read_bits(src, 24);
    let cls, ok3 = r.read_bits(src, 6);
    let cbk, ok4 = r.read_bits(src, 8);
    guard ok0 && ok1 && ok2 && ok3 && ok4 else { return CodecError.CorruptedBitstream; }
    guard cbk < cb_cnt else { return CodecError.InvalidHeader; }

    res.res_type = rtype;
    res.begin = beg;
    res.end = end;
    res.partition_size = (psz as i64) + 1;
    res.classifications = (cls as i64) + 1;
    if res.classifications >= 2 {
        let cu: u64 = res.classifications as! u64;
        res.cls_recip = (((1 as u64) << 39) + cu - 1) / cu;
    } else {
        res.cls_recip = 0;
    }
    res.max_pass = 0;
    res.classbook = cbk;

    let n_cls = res.classifications;
    guard n_cls >= 1 && n_cls <= res.cascade.len else { return CodecError.InvalidHeader; }
    for i in n_cls {
        let low, ok_l = r.read_bits(src, 3);
        let has_hi, ok_h = r.read_bits(src, 1);
        guard ok_l && ok_h else { return CodecError.CorruptedBitstream; }
        var high: u32 = 0;
        if has_hi != 0 {
            let hv, ok_hv = r.read_bits(src, 5);
            guard ok_hv else { return CodecError.CorruptedBitstream; }
            high = hv;
        }
        res.cascade[i] = ((high << 3) | low) as! u8;
    }

    for i in n_cls {
        let c = res.cascade[i];
        for b in 8 {
            if ((c >> b) & 1) != 0 {
                let bk, ok_b = r.read_bits(src, 8);
                guard ok_b else { return CodecError.CorruptedBitstream; }
                guard bk < cb_cnt else { return CodecError.InvalidHeader; }
                res.books[i * 8 + b] = bk as! i16;
                if b + 1 > res.max_pass {
                    res.max_pass = b + 1;
                }
            } else {
                res.books[i * 8 + b] = -1;
            }
        }
    }
    return CodecError.None;
}

// Parses Vorbis I identification (`p0`), optional comment (`p1`), and setup (`p2`) packets.
fn vorbis_parse_setup_packets(
    dec: OggVorbisDecoder&,
    p0:  const u8[:],
    p1:  const u8[:],
    p2:  const u8[:],
) -> CodecError {
    guard p0.len >= 30 else { return CodecError.InvalidHeader; }
    guard p0[0] == 1 && p0[1] == 'v' && p0[2] == 'o' && p0[3] == 'r' &&
          p0[4] == 'b' && p0[5] == 'i' && p0[6] == 's' else {
        return CodecError.InvalidMagic;
    }
    let version = codec_read_le_u32(p0, 7);
    guard version == 0 else { return CodecError.UnsupportedFormat; }
    let ch = p0[11];
    let sr = codec_read_le_u32(p0, 12);
    guard ch >= 1 && ch <= VORBIS_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
    guard sr > 0 else { return CodecError.UnsupportedSampleRate; }

    let bs0_exp = p0[28] & 0x0F;
    let bs1_exp = (p0[28] >> 4) & 0x0F;
    guard bs0_exp >= 6 && bs0_exp <= 13 && bs1_exp >= bs0_exp && bs1_exp <= 13 else {
        return CodecError.UnsupportedBlockSize;
    }
    guard (p0[29] & 1) == 1 else { return CodecError.InvalidHeader; }

    dec.info = VorbisInfo {
        channels:    ch,
        sample_rate: sr,
        blocksize_0: (1 as i64) << bs0_exp,
        blocksize_1: (1 as i64) << bs1_exp,
    };

    if p1.len > 0 {
        guard p1.len >= 7 && p1[0] == 3 && p1[1] == 'v' && p1[2] == 'o' && p1[3] == 'r' &&
              p1[4] == 'b' && p1[5] == 'i' && p1[6] == 's' else {
            return CodecError.InvalidHeader;
        }
    }

    guard p2.len >= 8 && p2[0] == 5 && p2[1] == 'v' && p2[2] == 'o' && p2[3] == 'r' &&
          p2[4] == 'b' && p2[5] == 'i' && p2[6] == 's' else {
        return CodecError.InvalidHeader;
    }

    var r = VorbisBitReader { byte_pos: 7, .. };

    // Codebooks.
    let cb_m1, ok_cb = r.read_bits(p2, 8);
    guard ok_cb else { return CodecError.CorruptedBitstream; }
    let cb_cnt: i64 = (cb_m1 as i64) + 1;
    guard cb_cnt <= VORBIS_MAX_CODEBOOKS else { return CodecError.UnsupportedFormat; }
    dec.books.count = cb_cnt;
    for i in cb_cnt {
        let cerr = vorbis_parse_codebook(r, p2, dec.books, i);
        if !cerr.ok() {
            return cerr;
        }
    }

    // Time-domain transforms (reserved placeholders, must be 0).
    let td_m1, ok_td = r.read_bits(p2, 6);
    guard ok_td else { return CodecError.CorruptedBitstream; }
    for _ in ((td_m1 as i64) + 1) {
        let v, ok_v = r.read_bits(p2, 16);
        guard ok_v && v == 0 else { return CodecError.InvalidHeader; }
    }

    // Floors (Floor 0 and Floor 1).
    let fl_m1, ok_fl = r.read_bits(p2, 6);
    guard ok_fl else { return CodecError.CorruptedBitstream; }
    let fl_cnt: i64 = (fl_m1 as i64) + 1;
    guard fl_cnt <= VORBIS_MAX_FLOORS else { return CodecError.UnsupportedFormat; }
    dec.floor_count = fl_cnt;
    dec.f0_map0_fl = -1;
    dec.f0_map1_fl = -1;
    for i in fl_cnt {
        let ftype, ok_ft = r.read_bits(p2, 16);
        guard ok_ft else { return CodecError.CorruptedBitstream; }
        guard ftype <= 1 else { return CodecError.UnsupportedFormat; }
        dec.floor_types[i] = ftype as! u8;
        if ftype == 0 {
            let ferr = vorbis_parse_floor0(r, p2, dec.books, dec.floors0[i]);
            if !ferr.ok() {
                return ferr;
            }
        } else {
            let ferr = vorbis_parse_floor1(r, p2, cb_cnt, dec.floors[i]);
            if !ferr.ok() {
                return ferr;
            }
        }
    }

    // Residues (0, 1, 2).
    let rs_m1, ok_rs = r.read_bits(p2, 6);
    guard ok_rs else { return CodecError.CorruptedBitstream; }
    let rs_cnt: i64 = (rs_m1 as i64) + 1;
    guard rs_cnt <= VORBIS_MAX_RESIDUES else { return CodecError.UnsupportedFormat; }
    dec.res_count = rs_cnt;
    for i in rs_cnt {
        let rtype, ok_rt = r.read_bits(p2, 16);
        guard ok_rt && rtype <= 2 else { return CodecError.UnsupportedFormat; }
        let rerr = vorbis_parse_residue(r, p2, rtype as! u8, cb_cnt, dec.residues[i]);
        if !rerr.ok() {
            return rerr;
        }
    }

    // Mappings.
    let mp_m1, ok_mp = r.read_bits(p2, 6);
    guard ok_mp else { return CodecError.CorruptedBitstream; }
    let mp_cnt: i64 = (mp_m1 as i64) + 1;
    guard mp_cnt <= VORBIS_MAX_MAPPINGS else { return CodecError.UnsupportedFormat; }
    dec.map_count = mp_cnt;
    let ch_bits = vorbis_ilog((dec.info.channels as i32) - 1);
    for i in mp_cnt {
        let mtype, ok_mt = r.read_bits(p2, 16);
        guard ok_mt && mtype == 0 else { return CodecError.UnsupportedFormat; }
        var mp = VorbisMapping { .. };
        let has_sm, ok_sm = r.read_bits(p2, 1);
        guard ok_sm else { return CodecError.CorruptedBitstream; }
        if has_sm != 0 {
            let sm, ok_s = r.read_bits(p2, 4);
            guard ok_s else { return CodecError.CorruptedBitstream; }
            mp.submaps = (sm as i64) + 1;
        } else {
            mp.submaps = 1;
        }
        let has_cp, ok_cp = r.read_bits(p2, 1);
        guard ok_cp else { return CodecError.CorruptedBitstream; }
        if has_cp != 0 {
            let cs, ok_cs = r.read_bits(p2, 8);
            guard ok_cs else { return CodecError.CorruptedBitstream; }
            mp.coupling_steps = (cs as i64) + 1;
            guard mp.coupling_steps <= 16 else { return CodecError.UnsupportedFormat; }
            let csteps = mp.coupling_steps;
            guard csteps <= mp.magnitude.len && csteps <= mp.angle.len else {
                return CodecError.UnsupportedFormat;
            }
            for k in csteps {
                let mg, ok_mg = r.read_bits(p2, ch_bits);
                let ag, ok_ag = r.read_bits(p2, ch_bits);
                guard ok_mg && ok_ag && mg < dec.info.channels && ag < dec.info.channels && mg != ag else {
                    return CodecError.InvalidHeader;
                }
                mp.magnitude[k] = mg as! u8;
                mp.angle[k] = ag as! u8;
            }
        }
        let resv, ok_rv = r.read_bits(p2, 2);
        guard ok_rv && resv == 0 else { return CodecError.InvalidHeader; }
        if mp.submaps > 1 {
            let nch_i: i64 = dec.info.channels;
            guard nch_i <= mp.mux.len else { return CodecError.InvalidHeader; }
            for c in nch_i {
                let mx, ok_mx = r.read_bits(p2, 4);
                guard ok_mx && mx < mp.submaps else { return CodecError.InvalidHeader; }
                mp.mux[c] = mx as! u8;
            }
        }
        let smaps = mp.submaps;
        guard smaps >= 1 && smaps <= mp.submap_floor.len && smaps <= mp.submap_residue.len else {
            return CodecError.InvalidHeader;
        }
        for s in smaps {
            let _, ok_t = r.read_bits(p2, 8);
            let sf, ok_f = r.read_bits(p2, 8);
            let sr, ok_r = r.read_bits(p2, 8);
            guard ok_t && ok_f && ok_r else { return CodecError.CorruptedBitstream; }
            guard sf < dec.floor_count && sr < dec.res_count else {
                return CodecError.InvalidHeader;
            }
            mp.submap_floor[s] = sf as! u8;
            mp.submap_residue[s] = sr as! u8;
        }
        dec.mappings[i] = mp;
    }

    // Modes.
    let md_m1, ok_md = r.read_bits(p2, 6);
    guard ok_md else { return CodecError.CorruptedBitstream; }
    let md_cnt: i64 = (md_m1 as i64) + 1;
    guard md_cnt <= VORBIS_MAX_MODES else { return CodecError.UnsupportedFormat; }
    dec.mode_count = md_cnt;
    for i in md_cnt {
        let bf, ok_bf = r.read_bits(p2, 1);
        let wt, ok_wt = r.read_bits(p2, 16);
        let tt, ok_tt = r.read_bits(p2, 16);
        let mm, ok_mm = r.read_bits(p2, 8);
        guard ok_bf && ok_wt && ok_tt && ok_mm else { return CodecError.CorruptedBitstream; }
        guard wt == 0 && tt == 0 && mm < dec.map_count else { return CodecError.InvalidHeader; }
        dec.modes[i] = VorbisMode {
            blockflag: bf as! u8,
            mapping:   mm as! u8,
        };
    }

    let framing, ok_fr = r.read_bits(p2, 1);
    guard ok_fr && framing == 1 else { return CodecError.InvalidHeader; }

    // Precompute windows (forward + reversed for unit-stride SSE2 windowing) and O(N log N) IMDCT tables.
    let h0_w = dec.info.blocksize_0 >> 1;
    let h1_w = dec.info.blocksize_1 >> 1;
    guard h0_w >= 0 && h0_w <= dec.win0.len && h0_w <= dec.win0_rev.len &&
          h1_w >= 0 && h1_w <= dec.win1.len && h1_w <= dec.win1_rev.len else {
        return CodecError.InvalidHeader;
    }
    vorbis_fill_window(dec.win0[..], h0_w);
    vorbis_fill_window(dec.win1[..], h1_w);
    for i in h0_w {
        let rev = h0_w - 1 - i;
        if rev >= 0 && rev < dec.win0.len {
            dec.win0_rev[i] = dec.win0[rev];
        }
    }
    for i in h1_w {
        let rev = h1_w - 1 - i;
        if rev >= 0 && rev < dec.win1.len {
            dec.win1_rev[i] = dec.win1[rev];
        }
    }
    vorbis_init_imdct_tables(dec.info.blocksize_0, dec.tw_re0[..], dec.tw_im0[..], dec.tw_re_br0[..], dec.tw_im_br0[..], dec.fft_re0[..], dec.fft_im0[..], dec.r4_tw0[..], dec.bitrev0[..]);
    vorbis_init_imdct_tables(dec.info.blocksize_1, dec.tw_re1[..], dec.tw_im1[..], dec.tw_re_br1[..], dec.tw_im_br1[..], dec.fft_re1[..], dec.fft_im1[..], dec.r4_tw1[..], dec.bitrev1[..]);

    dec.headers_parsed = true;
    return CodecError.None;
}

// Initializes `OggVorbisDecoder` directly from raw `ident`, `comment`, and `setup` header packets
// (e.g., extracted from Matroska/WebM `CodecPrivate` or MP4).
//
// Example:
//   let err = dec.parse_header_packets(p0, p1, p2);
fn parse_header_packets(
    dec: OggVorbisDecoder&,
    p0:  const u8[:],
    p1:  const u8[:],
    p2:  const u8[:],
) -> CodecError {
    dec.reset();
    let err = vorbis_parse_setup_packets(dec, p0, p1, p2);
    if !err.ok() {
        dec.reset();
    }
    return err;
}

// Parses the 3 Vorbis Ogg headers (`ident`, `comment`, `setup`) and initializes IMDCT tables.
//
// Example:
//   var dec = OggVorbisDecoder { .. };
//   let err = dec.parse_headers(ogg_bytes);
fn parse_headers(dec: OggVorbisDecoder&, src: const u8[:]) -> CodecError {
    dec.reset();

    // Packet 1: Identification header (`0x01 "vorbis"`, 30 bytes).
    let pkt1, e1 = dec.ogg.next_packet(src);
    if !e1.ok() {
        return e1;
    }
    guard pkt1.len >= 30 && pkt1.len <= 64 && pkt1.len <= dec.ogg.pkt_buf.len else { return CodecError.InvalidHeader; }
    var p0_buf: u8[64] = [0; 64];
    for i in pkt1.len {
        p0_buf[i] = dec.ogg.pkt_buf[i];
    }

    // Packet 2: Comment header (`0x03 "vorbis"`).
    let pkt2, e2 = dec.ogg.next_packet(src);
    if !e2.ok() {
        return e2;
    }
    guard pkt2.len >= 7 else { return CodecError.InvalidHeader; }
    let p2_hdr = dec.ogg.pkt_buf[..7];
    guard p2_hdr[0] == 3 && p2_hdr[1] == 'v' && p2_hdr[2] == 'o' && p2_hdr[3] == 'r' &&
          p2_hdr[4] == 'b' && p2_hdr[5] == 'i' && p2_hdr[6] == 's' else {
        return CodecError.InvalidHeader;
    }

    // Packet 3: Setup header (`0x05 "vorbis"`).
    let pkt3, e3 = dec.ogg.next_packet(src);
    if !e3.ok() {
        return e3;
    }
    guard pkt3.len >= 8 && pkt3.len <= dec.ogg.pkt_buf.len else { return CodecError.InvalidHeader; }

    let empty_p1: u8[0] = [];
    let serr = vorbis_parse_setup_packets(dec, p0_buf[..pkt1.len], empty_p1[..], dec.ogg.pkt_buf[..pkt3.len]);
    if !serr.ok() {
        dec.reset();
        return serr;
    }
    dec.ogg.data_start_pos = dec.ogg.safe_discard_pos();
    return CodecError.None;
}

// Xiph Vorbis I Section 9.2.6 `render_point`.
inline fn vorbis_render_point(x0: i32, y0: i32, x1: i32, y1: i32, x: i32) -> i32 {
    let dy = y1 - y0;
    let adx = x1 - x0;
    let ady = if dy < 0 { -dy } else { dy };
    let err = ady * (x - x0);
    let off = if adx > 0 { err / adx } else { 0 };
    return if dy < 0 { y0 - off } else { y0 + off };
}

// Xiph Vorbis I Section 9.2.7 `render_line`, multiplying the floor curve directly into `out[0..n]`.
checkfree fn vorbis_render_line_mul(x0: i32, y0: i32, x1: i32, y1: i32, out: f32[:], n: i64) {
    let dy = y1 - y0;
    let adx = x1 - x0;
    let ady = if dy < 0 { -dy } else { dy };
    guard adx > 0 && n <= out.len else { return; }

    var x: i64 = x0;
    let x1_i: i64 = x1;
    let x_lim = if x1_i < n { x1_i } else { n };
    guard x >= 0 && x_lim <= out.len else { return; }

    // Fast path for flat horizontal segments (SIMD-vectorizable).
    if dy == 0 && x < x_lim {
        let yi: i64 = if y0 < 0 { 0 } else if y0 > 255 { 255 } else { y0 };
        guard yi >= 0 && yi < 256 else { return; }
        let fill = VORBIS_FLOOR1_INVERSE_DB[yi];
        let seg = out[x..x_lim];
        let slen = x_lim - x;
        guard seg.len >= slen else { return; }
        for i in slen {
            seg[i] *= fill;
        }
        return;
    }

    let base = dy / adx;
    let sy = if dy < 0 { base - 1 } else { base + 1 };
    let ady2 = ady - (if base < 0 { -base } else { base }) * adx;
    var err: i32 = 0;
    var y:   i32 = y0;

    if x < n {
        let yi: i64 = if y < 0 { 0 } else if y > 255 { 255 } else { y };
        guard yi >= 0 && yi < 256 else { return; }
        out[x] *= VORBIS_FLOOR1_INVERSE_DB[yi];
    }
    x += 1;
    if x >= x_lim {
        return;
    }
    // Fast path for valid Vorbis Y range `[0, 255]`: 4x unrolled 32.32 fixed-point Bresenham (`adx <= 1024`),
    // falling back to branchless cmov Bresenham for wide lines.
    if y0 >= 0 && y0 <= 255 && y1 >= 0 && y1 <= 255 {
        let seg = out[x..x_lim];
        let slen = x_lim - x;
        guard slen >= 1 && seg.len >= slen else { return; }
        if adx <= 1024 && slen <= 1024 {
            let step:  i64 = (((ady as i64) << 32) + adx - 1) / adx;
            let sstep: i64 = if dy > 0 { step } else { -step };
            var acc: i64 = if dy > 0 { (y0 as i64) << 32 } else { ((y0 as i64) << 32) | 0xFFFF_FFFF };
            let s2 = sstep + sstep;
            let s3 = s2 + sstep;
            let s4 = s2 + s2;
            let groups = slen >> 2;
            for g in groups {
                let i = g * 4;
                guard i >= 0 && i + 3 < slen else { break; }
                let a0 = acc + sstep;
                let a1 = acc + s2;
                let a2 = acc + s3;
                let a3 = acc + s4;
                acc = a3;
                seg[i] *= VORBIS_FLOOR1_INVERSE_DB[(a0 >> 32) & 255];
                seg[i + 1] *= VORBIS_FLOOR1_INVERSE_DB[(a1 >> 32) & 255];
                seg[i + 2] *= VORBIS_FLOOR1_INVERSE_DB[(a2 >> 32) & 255];
                seg[i + 3] *= VORBIS_FLOOR1_INVERSE_DB[(a3 >> 32) & 255];
            }
            let tail_start = groups * 4;
            guard tail_start >= 0 && tail_start <= slen else { return; }
            for i in tail_start..slen {
                acc += sstep;
                seg[i] *= VORBIS_FLOOR1_INVERSE_DB[(acc >> 32) & 255];
            }
            return;
        }
        for i in slen {
            err += ady2;
            let e_sub = err - adx;
            let wrap = e_sub >= 0;
            err = if wrap { e_sub } else { err };
            y += if wrap { sy } else { base };
            seg[i] *= VORBIS_FLOOR1_INVERSE_DB[y & 255];
        }
        return;
    }
    while x < x_lim {
        err += ady2;
        if err >= adx {
            err -= adx;
            y += sy;
        } else {
            y += base;
        }
        let yi: i64 = if y < 0 { 0 } else if y > 255 { 255 } else { y };
        guard yi >= 0 && yi < 256 else { return; }
        out[x] *= VORBIS_FLOOR1_INVERSE_DB[yi];
        x += 1;
    }
}

// Floor 1 packet decode (Phase 1): returns `nonzero` flag and decoded Y values into `y_out[0..f.values]`.
fn vorbis_floor1_decode(
    r:     VorbisBitReader&,
    src:   const u8[:],
    pool:  const VorbisBookPool&,
    f:     const VorbisFloor1&,
    y_out: i32[:],
) -> bool {
    guard y_out.len >= 65 && f.partitions >= 0 && f.partitions <= f.part_class.len else { return false; }
    let nz, ok_nz = r.read_bits(src, 1);
    if !ok_nz || nz == 0 {
        return false;
    }
    let range = VORBIS_FLOOR1_RANGES[clamp(f.multiplier - 1, 0, 3) & 3];
    let bits = vorbis_ilog(range - 1);
    let y0, ok0 = r.read_bits(src, bits);
    let y1, ok1 = r.read_bits(src, bits);
    if !ok0 || !ok1 {
        return false;
    }
    y_out[0] = y0 as! i32;
    y_out[1] = y1 as! i32;

    var off: i64 = 2;
    let n_parts = f.partitions;
    guard n_parts >= 0 && n_parts <= f.part_class.len else { return false; }
    for i in n_parts {
        let cls: i64 = f.part_class[i];
        guard cls >= 0 && cls < f.class_dim.len && cls < f.class_subs.len && cls < f.class_master.len else { return false; }
        let cdim:  i64 = f.class_dim[cls];
        let cbits: i32 = f.class_subs[cls];
        let csub:  i32 = (1 << (cbits as! u32)) - 1;
        var cval: i32 = 0;
        if cbits > 0 {
            let v, ok_m = vorbis_decode_scalar(r, src, pool, f.class_master[cls]);
            if !ok_m {
                return false;
            }
            cval = v;
        }
        guard off >= 0 && cdim >= 0 && off + cdim <= y_out.len else { return false; }
        for _ in cdim {
            let sc_idx = cls * 8 + (cval & csub);
            guard sc_idx >= 0 && sc_idx < f.subclass_books.len else { return false; }
            let book: i64 = f.subclass_books[sc_idx];
            cval >>= (cbits as! u32);
            guard off >= 0 && off < y_out.len else { return false; }
            if book >= 0 {
                let v, ok_b = vorbis_decode_scalar(r, src, pool, book);
                if !ok_b {
                    return false;
                }
                y_out[off] = v;
            } else {
                y_out[off] = 0;
            }
            off += 1;
        }
    }
    return true;
}

// Builds the monotonic Floor 0 bark-scale bin map `bmap[0..n]` (Xiph Vorbis I Section 7.1.3).
fn vorbis_floor0_build_map(f: const VorbisFloor0&, n: i64, bmap: u16[:]) {
    guard n >= 1 && n <= bmap.len && f.rate >= 1 && f.bark_map_size >= 1 else { return; }
    let rate_f: f64 = f.rate;
    let bms_f:  f64 = f.bark_map_size;
    let max_bms = f.bark_map_size - 1;
    let nyq_bark = vorbis_bark_f64(0.5 * rate_f);
    guard nyq_bark > 0.0 else { return; }
    let scale = bms_f / nyq_bark;
    let denom: f64 = 2.0 * n;
    for i in n {
        let freq = rate_f * i / denom;
        let raw = (vorbis_bark_f64(freq) * scale) as! i64;
        let clamped = if raw < 0 { 0 } else if raw > max_bms { max_bms } else { raw };
        bmap[i] = clamped as! u16;
    }
}

// Floor 0 packet decode (Phase 1, Xiph Vorbis I Section 7.1.3): decodes `amp_out` and `f.order`
// LSP coefficients into `lsp_out[0..f.order]`. Returns `true` when the floor is active (`amp > 0`).
fn vorbis_floor0_decode(
    r:       VorbisBitReader&,
    src:     const u8[:],
    pool:    const VorbisBookPool&,
    f:       const VorbisFloor0&,
    amp_out: u32&,
    lsp_out: f32[:],
) -> bool {
    amp_out = 0;
    let amp, ok_amp = r.read_bits(src, f.amp_bits);
    if !ok_amp || amp == 0 {
        return false;
    }
    let bk_bits = vorbis_ilog(f.num_books as! i32);
    let bk_idx, ok_bk = r.read_bits(src, bk_bits);
    if !ok_bk || bk_idx >= f.num_books || bk_idx >= f.book_list.len {
        return false;
    }
    let cb_idx: i64 = f.book_list[bk_idx];
    let order = f.order;
    guard cb_idx >= 0 && cb_idx < pool.count && order >= 1 && order <= lsp_out.len else {
        return false;
    }

    var last: f32 = 0.0;
    var i:    i64 = 0;
    while i < order {
        guard i >= 0 else { return false; }
        let step, ok_vq = vorbis_decode_vq_add_last(r, src, pool, cb_idx, lsp_out[i..order], last);
        if !ok_vq || step <= 0 {
            return false;
        }
        i += step;
    }
    amp_out = amp;
    return true;
}

// Floor 0 curve synthesis (Phase 2, Xiph Vorbis I Section 7.1.3): evaluates the bark-scale LSP
// polynomial floor curve and multiplies it into `out[0..n]` (`checkfree`, zero libm).
checkfree fn vorbis_floor0_apply(
    f:    const VorbisFloor0&,
    bmap: const u16[:],
    amp:  u32,
    lsp:  const f32[:],
    out:  f32[:],
    n:    i64,
) {
    let order = f.order;
    guard order >= 1 && order <= VORBIS_FLOOR0_MAX_ORDER && order <= lsp.len else { return; }
    guard f.bark_map_size >= 1 && f.amp_bits >= 1 && f.amp_bits <= 32 else { return; }
    guard n >= 1 && n <= bmap.len && n <= out.len else { return; }

    var cos_lsp: f64[256] = [0.0; 256];
    let cos_s = cos_lsp[..];
    guard cos_s.len >= 256 else { return; }
    for j in order {
        cos_s[j] = vorbis_cos_f64(lsp[j]);
    }

    let max_amp:   f64 = ((1 as u64) << (f.amp_bits as! u64)) - 1;
    let amp_off:   f64 = f.amp_offset;
    let amp_scale: f64 = amp * amp_off / max_amp;
    let inv_bms:   f64 = VORBIS_PI / f.bark_map_size;
    let is_odd = (order & 1) != 0;
    let pairs = order >> 1;
    let last_j = order - 1;
    guard pairs * 2 <= order && last_j >= 0 && last_j < 256 else { return; }

    var prev_map: i64 = -1;
    var cur_gain: f32 = 0.0;
    for i in n {
        let m: i64 = bmap[i];
        if m != prev_map {
            prev_map = m;
            let cw = vorbis_cos_f64(m * inv_bms);
            var p: f64 = 0.5;
            var q: f64 = 0.5;
            for k in pairs {
                let j = k * 2;
                p *= 2.0 * (cos_s[j] - cw);
                q *= 2.0 * (cos_s[j + 1] - cw);
            }
            if is_odd {
                p *= 2.0 * (cos_s[last_j] - cw);
                p = p * p;
                q = q * q * 4.0 * (1.0 - cw * cw);
            } else {
                p = p * p * 2.0 * (1.0 + cw);
                q = q * q * 2.0 * (1.0 - cw);
            }
            let pq = p + q;
            if pq > 1.0e-300 {
                let db = amp_scale / vorbis_sqrt_f64(pq) - amp_off;
                cur_gain = vorbis_exp_f64(VORBIS_FLOOR0_DB_SCALE * db) as f32;
            } else {
                cur_gain = 0.0;
            }
        }
        out[i] *= cur_gain;
    }
}

// Zeroes `dst[0..n]` without per-element bounds checks.
checkfree fn vorbis_zero_f32(dst: f32[:], n: i64) {
    guard n >= 0 && n <= dst.len else { return; }
    for i in n {
        dst[i] = 0.0;
    }
}

// Floor 1 curve synthesis (Phase 2): reconstructs final Y points and multiplies the floor curve into `out[0..n]`.
checkfree fn vorbis_floor1_apply(f: const VorbisFloor1&, y_raw: const i32[:], out: f32[:], n: i64) {
    let nvals = f.values;
    guard nvals >= 2 && nvals <= 65 && y_raw.len >= nvals && n >= 0 && n <= out.len else { return; }
    let m1 = f.multiplier - 1;
    let mult_idx: i64 = if m1 < 0 { 0 } else if m1 > 3 { 3 } else { m1 };
    guard mult_idx >= 0 && mult_idx < 4 else { return; }
    let range = VORBIS_FLOOR1_RANGES[mult_idx];
    var final_y: i32[65]  = [0; 65];
    var step2:   bool[65] = [false; 65];
    final_y[0] = y_raw[0];
    final_y[1] = y_raw[1];
    step2[0] = true;
    step2[1] = true;

    for i in 2..nvals {
        let lo: i64 = f.low_nb[i];
        let hi: i64 = f.high_nb[i];
        guard lo >= 0 && lo < 65 && hi >= 0 && hi < 65 else { return; }
        let recip = f.pred_adx_recip[i];
        let x0 = f.x_list[lo];
        let x1 = f.x_list[hi];
        let y0 = final_y[lo];
        let y1 = final_y[hi];
        let dx: i64 = f.x_list[i] - x0;
        let dy = y1 - y0;
        let ady: i64 = if dy < 0 { -dy } else { dy };
        let pred = if recip != 0 && ady < 512 && dx >= 0 && dx < 32768 {
            let off: i32 = ((((ady * dx) as! u64) * recip) >> 40) as! i32;
            if dy < 0 { y0 - off } else { y0 + off }
        } else {
            vorbis_render_point(x0, y0, x1, y1, f.x_list[i])
        };
        let val = y_raw[i];
        let highroom = range - pred;
        let lowroom = pred;
        let room = if highroom < lowroom { highroom * 2 } else { lowroom * 2 };
        if val != 0 {
            step2[lo] = true;
            step2[hi] = true;
            step2[i] = true;
            if val >= room {
                if highroom > lowroom {
                    final_y[i] = val - lowroom + pred;
                } else {
                    final_y[i] = pred - val + highroom - 1;
                }
            } else if (val & 1) == 1 {
                final_y[i] = pred - ((val + 1) >> 1);
            } else {
                final_y[i] = pred + (val >> 1);
            }
        } else {
            step2[i] = false;
            final_y[i] = pred;
        }
    }

    var hx: i32 = 0;
    var lx: i32 = 0;
    var ly: i32 = final_y[0] * f.multiplier;
    var hy: i32 = ly;

    for i in 1..nvals {
        let idx: i64 = f.sort_order[i];
        guard idx >= 0 && idx < 65 else { return; }
        if step2[idx] {
            hy = final_y[idx] * f.multiplier;
            hx = f.x_list[idx];
            vorbis_render_line_mul(lx, ly, hx, hy, out, n);
            if hx >= n {
                break;
            }
            lx = hx;
            ly = hy;
        }
    }
    let hx_i: i64 = hx;
    if hx_i >= 0 && hx_i < n {
        let yi: i64 = if hy < 0 { 0 } else if hy > 255 { 255 } else { hy };
        guard yi >= 0 && yi < 256 else { return; }
        let fill = VORBIS_FLOOR1_INVERSE_DB[yi];
        let tail = out[hx_i..n];
        let tlen = n - hx_i;
        guard tail.len >= tlen else { return; }
        for i in tlen {
            tail[i] *= fill;
        }
    }
}

// Decodes one Residue 2 partition spanning `sub_ch >= 3` submap channels into `spec`.
fn vorbis_decode_r2_multi_part(
    r:       VorbisBitReader&,
    src:     const u8[:],
    pool:    const VorbisBookPool&,
    bk:      i64,
    off:     i64,
    psize:   i64,
    n:       i64,
    sub_ch:  i64,
    sub_chs: const i64[:],
    spec:    f32[:],
) -> bool {
    guard bk >= 0 && bk < pool.count && sub_ch >= 1 && sub_ch <= sub_chs.len else { return false; }
    let book .= pool.books[bk];
    let dim = book.dim;
    guard dim >= 1 && dim <= 64 else { return false; }
    if !book.seq_p && book.used_count != 1 && (book.lookup_type == 1 || book.lookup_type == 2)
        && off >= 0 && psize >= 0 && n >= 0 && off + psize <= n * sub_ch {
        if sub_ch == 5
            && sub_chs[0] < sub_chs[1] && sub_chs[1] < sub_chs[2]
            && sub_chs[2] < sub_chs[3] && sub_chs[3] < sub_chs[4] {
            let b0 = sub_chs[0] * VORBIS_MAX_HALF_BLOCK;
            let b1 = sub_chs[1] * VORBIS_MAX_HALF_BLOCK;
            let b2 = sub_chs[2] * VORBIS_MAX_HALF_BLOCK;
            let b3 = sub_chs[3] * VORBIS_MAX_HALF_BLOCK;
            let b4 = sub_chs[4] * VORBIS_MAX_HALF_BLOCK;
            let e0 = b0 + VORBIS_MAX_HALF_BLOCK;
            let e1 = b1 + VORBIS_MAX_HALF_BLOCK;
            let e2 = b2 + VORBIS_MAX_HALF_BLOCK;
            let e3 = b3 + VORBIS_MAX_HALF_BLOCK;
            let e4 = b4 + VORBIS_MAX_HALF_BLOCK;
            if b0 >= 0 && e0 >= b0 && e0 <= spec.len
                && b1 >= 0 && e1 >= b1 && e1 <= spec.len
                && b2 >= 0 && e2 >= b2 && e2 <= spec.len
                && b3 >= 0 && e3 >= b3 && e3 <= spec.len
                && b4 >= 0 && e4 >= b4 && e4 <= spec.len {
                return vorbis_decode_r2_5ch_fast(
                    r, src, pool, book, off, psize, n,
                    spec[b0..e0],
                    spec[b1..e1],
                    spec[b2..e2],
                    spec[b3..e3],
                    spec[b4..e4],
                );
            }
        }
        if sub_ch == 6
            && sub_chs[0] < sub_chs[1] && sub_chs[1] < sub_chs[2]
            && sub_chs[2] < sub_chs[3] && sub_chs[3] < sub_chs[4] && sub_chs[4] < sub_chs[5] {
            let b0 = sub_chs[0] * VORBIS_MAX_HALF_BLOCK;
            let b1 = sub_chs[1] * VORBIS_MAX_HALF_BLOCK;
            let b2 = sub_chs[2] * VORBIS_MAX_HALF_BLOCK;
            let b3 = sub_chs[3] * VORBIS_MAX_HALF_BLOCK;
            let b4 = sub_chs[4] * VORBIS_MAX_HALF_BLOCK;
            let b5 = sub_chs[5] * VORBIS_MAX_HALF_BLOCK;
            let e0 = b0 + VORBIS_MAX_HALF_BLOCK;
            let e1 = b1 + VORBIS_MAX_HALF_BLOCK;
            let e2 = b2 + VORBIS_MAX_HALF_BLOCK;
            let e3 = b3 + VORBIS_MAX_HALF_BLOCK;
            let e4 = b4 + VORBIS_MAX_HALF_BLOCK;
            let e5 = b5 + VORBIS_MAX_HALF_BLOCK;
            if b0 >= 0 && e0 >= b0 && e0 <= spec.len
                && b1 >= 0 && e1 >= b1 && e1 <= spec.len
                && b2 >= 0 && e2 >= b2 && e2 <= spec.len
                && b3 >= 0 && e3 >= b3 && e3 <= spec.len
                && b4 >= 0 && e4 >= b4 && e4 <= spec.len
                && b5 >= 0 && e5 >= b5 && e5 <= spec.len {
                return vorbis_decode_r2_6ch_fast(
                    r, src, pool, book, off, psize, n,
                    spec[b0..e0],
                    spec[b1..e1],
                    spec[b2..e2],
                    spec[b3..e3],
                    spec[b4..e4],
                    spec[b5..e5],
                );
            }
        }
        return vorbis_decode_r2_multi_fast(r, src, pool, book, off, psize, n, sub_ch, sub_chs, spec);
    }
    var ch_bases: i64[8] = [0; 8];
    if sub_ch <= 8 {
        for c in sub_ch {
            ch_bases[c] = sub_chs[c] * VORBIS_MAX_HALF_BLOCK;
        }
    }
    var s_idx:  i64     = off / sub_ch;
    var ch_loc: i64     = off - s_idx * sub_ch;
    var vq_tmp: f32[64] = [0.0; 64];
    var v:      i64     = 0;
    while v < psize {
        if !vorbis_decode_vq(r, src, pool, bk, vq_tmp[..]) {
            return false;
        }
        for d in dim {
            if v >= psize {
                break;
            }
            if s_idx >= 0 && s_idx < n && ch_loc >= 0 && ch_loc < sub_ch {
                let real_base = if sub_ch <= 8 { ch_bases[ch_loc] } else { sub_chs[ch_loc] * VORBIS_MAX_HALF_BLOCK };
                let dst_idx = real_base + s_idx;
                if dst_idx >= 0 && dst_idx < spec.len {
                    spec[dst_idx] += vq_tmp[d];
                }
            }
            v += 1;
            ch_loc += 1;
            if ch_loc == sub_ch {
                ch_loc = 0;
                s_idx += 1;
            }
        }
    }
    return true;
}

// Scatters flat interleaved Residue 2 `r2_buf[r_begin..r_end]` into planar `spec` channels.
checkfree fn vorbis_deinterleave_r2(
    r2_buf:  const f32[:],
    r_begin: i64,
    r_end:   i64,
    n:       i64,
    sub_ch:  i64,
    sub_chs: const i64[:],
    spec:    f32[:],
) {
    guard sub_ch >= 2 && sub_ch <= 6 && sub_ch <= sub_chs.len else { return; }
    guard n >= 0 && n <= VORBIS_MAX_HALF_BLOCK && r_begin >= 0 && r_end >= r_begin && r_end <= n * sub_ch else { return; }
    let start_i = r_begin / sub_ch;
    let end_i = min((r_end + sub_ch - 1) / sub_ch, n);
    guard start_i >= 0 && start_i <= end_i && end_i <= n && end_i * sub_ch <= r2_buf.len else { return; }

    if sub_ch == 5 {
        let b0 = sub_chs[0] * VORBIS_MAX_HALF_BLOCK;
        let b1 = sub_chs[1] * VORBIS_MAX_HALF_BLOCK;
        let b2 = sub_chs[2] * VORBIS_MAX_HALF_BLOCK;
        let b3 = sub_chs[3] * VORBIS_MAX_HALF_BLOCK;
        let b4 = sub_chs[4] * VORBIS_MAX_HALF_BLOCK;
        let e0 = b0 + n; let e1 = b1 + n; let e2 = b2 + n; let e3 = b3 + n; let e4 = b4 + n;
        guard b0 >= 0 && e0 >= b0 && e0 <= spec.len
            && b1 >= 0 && e1 >= b1 && e1 <= spec.len
            && b2 >= 0 && e2 >= b2 && e2 <= spec.len
            && b3 >= 0 && e3 >= b3 && e3 <= spec.len
            && b4 >= 0 && e4 >= b4 && e4 <= spec.len else { return; }
        let s0 = spec[b0..e0];
        let s1 = spec[b1..e1];
        let s2 = spec[b2..e2];
        let s3 = spec[b3..e3];
        let s4 = spec[b4..e4];
        guard s0.len >= n && s1.len >= n && s2.len >= n && s3.len >= n && s4.len >= n else { return; }
        let cnt = end_i - start_i;
        let n4 = cnt >> 2;
        let mid_i = start_i + n4 * 4;
        var base = start_i * 5;
        for g in n4 {
            let i = start_i + g * 4;
            let r_end = base + 20;
            guard i >= 0 && i + 3 < end_i && base >= 0 && base <= r_end && r_end <= r2_buf.len else { break; }
            let r = r2_buf[base..r_end];
            s0[i] = r[0];  s1[i] = r[1];  s2[i] = r[2];  s3[i] = r[3];  s4[i] = r[4];
            s0[i + 1] = r[5];  s1[i + 1] = r[6];  s2[i + 1] = r[7];  s3[i + 1] = r[8];  s4[i + 1] = r[9];
            s0[i + 2] = r[10]; s1[i + 2] = r[11]; s2[i + 2] = r[12]; s3[i + 2] = r[13]; s4[i + 2] = r[14];
            s0[i + 3] = r[15]; s1[i + 3] = r[16]; s2[i + 3] = r[17]; s3[i + 3] = r[18]; s4[i + 3] = r[19];
            base = r_end;
        }
        guard mid_i >= 0 && mid_i <= end_i else { return; }
        for i in mid_i..end_i {
            guard base >= 0 && base + 5 <= r2_buf.len else { break; }
            s0[i] = r2_buf[base];
            s1[i] = r2_buf[base + 1];
            s2[i] = r2_buf[base + 2];
            s3[i] = r2_buf[base + 3];
            s4[i] = r2_buf[base + 4];
            base += 5;
        }
        return;
    }

    if sub_ch == 2 {
        let b0 = sub_chs[0] * VORBIS_MAX_HALF_BLOCK;
        let b1 = sub_chs[1] * VORBIS_MAX_HALF_BLOCK;
        let e0 = b0 + n; let e1 = b1 + n;
        guard b0 >= 0 && e0 >= b0 && e0 <= spec.len
            && b1 >= 0 && e1 >= b1 && e1 <= spec.len else { return; }
        let s0 = spec[b0..e0];
        let s1 = spec[b1..e1];
        guard s0.len >= n && s1.len >= n else { return; }
        let cnt = end_i - start_i;
        let n4 = cnt >> 2;
        let mid_i = start_i + n4 * 4;
        var base = start_i * 2;
        for g in n4 {
            let i = start_i + g * 4;
            let r_end = base + 8;
            guard i >= 0 && i + 3 < end_i && base >= 0 && base <= r_end && r_end <= r2_buf.len else { break; }
            let r = r2_buf[base..r_end];
            s0[i] = r[0];     s1[i] = r[1];
            s0[i + 1] = r[2]; s1[i + 1] = r[3];
            s0[i + 2] = r[4]; s1[i + 2] = r[5];
            s0[i + 3] = r[6]; s1[i + 3] = r[7];
            base = r_end;
        }
        guard mid_i >= 0 && mid_i <= end_i else { return; }
        for i in mid_i..end_i {
            guard base >= 0 && base + 2 <= r2_buf.len else { break; }
            s0[i] = r2_buf[base];
            s1[i] = r2_buf[base + 1];
            base += 2;
        }
        return;
    }

    if sub_ch == 6 {
        let b0 = sub_chs[0] * VORBIS_MAX_HALF_BLOCK;
        let b1 = sub_chs[1] * VORBIS_MAX_HALF_BLOCK;
        let b2 = sub_chs[2] * VORBIS_MAX_HALF_BLOCK;
        let b3 = sub_chs[3] * VORBIS_MAX_HALF_BLOCK;
        let b4 = sub_chs[4] * VORBIS_MAX_HALF_BLOCK;
        let b5 = sub_chs[5] * VORBIS_MAX_HALF_BLOCK;
        let e0 = b0 + n; let e1 = b1 + n; let e2 = b2 + n; let e3 = b3 + n; let e4 = b4 + n; let e5 = b5 + n;
        guard b0 >= 0 && e0 >= b0 && e0 <= spec.len
            && b1 >= 0 && e1 >= b1 && e1 <= spec.len
            && b2 >= 0 && e2 >= b2 && e2 <= spec.len
            && b3 >= 0 && e3 >= b3 && e3 <= spec.len
            && b4 >= 0 && e4 >= b4 && e4 <= spec.len
            && b5 >= 0 && e5 >= b5 && e5 <= spec.len else { return; }
        let s0 = spec[b0..e0];
        let s1 = spec[b1..e1];
        let s2 = spec[b2..e2];
        let s3 = spec[b3..e3];
        let s4 = spec[b4..e4];
        let s5 = spec[b5..e5];
        guard s0.len >= n && s1.len >= n && s2.len >= n && s3.len >= n && s4.len >= n && s5.len >= n else { return; }
        let cnt = end_i - start_i;
        let n4 = cnt >> 2;
        let mid_i = start_i + n4 * 4;
        var base = start_i * 6;
        for g in n4 {
            let i = start_i + g * 4;
            let r_end = base + 24;
            guard i >= 0 && i + 3 < end_i && base >= 0 && base <= r_end && r_end <= r2_buf.len else { break; }
            let r = r2_buf[base..r_end];
            s0[i] = r[0];      s1[i] = r[1];      s2[i] = r[2];      s3[i] = r[3];      s4[i] = r[4];      s5[i] = r[5];
            s0[i + 1] = r[6];  s1[i + 1] = r[7];  s2[i + 1] = r[8];  s3[i + 1] = r[9];  s4[i + 1] = r[10]; s5[i + 1] = r[11];
            s0[i + 2] = r[12]; s1[i + 2] = r[13]; s2[i + 2] = r[14]; s3[i + 2] = r[15]; s4[i + 2] = r[16]; s5[i + 2] = r[17];
            s0[i + 3] = r[18]; s1[i + 3] = r[19]; s2[i + 3] = r[20]; s3[i + 3] = r[21]; s4[i + 3] = r[22]; s5[i + 3] = r[23];
            base = r_end;
        }
        guard mid_i >= 0 && mid_i <= end_i else { return; }
        for i in mid_i..end_i {
            guard base >= 0 && base + 6 <= r2_buf.len else { break; }
            s0[i] = r2_buf[base];
            s1[i] = r2_buf[base + 1];
            s2[i] = r2_buf[base + 2];
            s3[i] = r2_buf[base + 3];
            s4[i] = r2_buf[base + 4];
            s5[i] = r2_buf[base + 5];
            base += 6;
        }
        return;
    }

    var ch_bases: i64[6] = [0; 6];
    for c in sub_ch {
        let b = sub_chs[c] * VORBIS_MAX_HALF_BLOCK;
        guard b >= 0 && b + n <= spec.len else { return; }
        ch_bases[c] = b;
    }
    var s_idx = start_i;
    var ch_loc: i64 = 0;
    let total_start = start_i * sub_ch;
    let total_end = end_i * sub_ch;
    for v in total_start..total_end {
        if v >= r_begin && v < r_end && v < r2_buf.len && s_idx < n && ch_loc >= 0 && ch_loc < 6 {
            let dst_idx = ch_bases[ch_loc] + s_idx;
            if dst_idx >= 0 && dst_idx < spec.len {
                spec[dst_idx] += r2_buf[v];
            }
        }
        ch_loc += 1;
        if ch_loc == sub_ch {
            ch_loc = 0;
            s_idx += 1;
        }
    }
}

// Decodes Vorbis Residue 0, 1, or 2 into channel spectral buffers inside `spec` (`ch * 4096`).
fn vorbis_decode_residue(
    r:         VorbisBitReader&,
    src:       const u8[:],
    pool:      const VorbisBookPool&,
    res:       const VorbisResidue&,
    n:         i64,
    sub_ch:    i64,
    sub_chs:   const i64[:],
    no_decode: const bool[:],
    classes:   u8[:],
    r2_buf:    f32[:],
    spec:      f32[:],
) {
    guard sub_ch >= 1 && sub_ch <= sub_chs.len && sub_ch <= no_decode.len else { return; }
    var all_skip = true;
    for c in sub_ch {
        if !no_decode[c] {
            all_skip = false;
        }
    }
    if all_skip {
        return;
    }

    let limit_max = if res.res_type == 2 { n * sub_ch } else { n };
    let r_begin = min(res.begin, limit_max);
    let r_end = min(res.end, limit_max);
    let r_size = r_end - r_begin;
    guard r_size > 0 && res.partition_size > 0 else { return; }

    let psize = res.partition_size;
    let parts = r_size / psize;
    let eff_ch: i64 = if res.res_type == 2 { 1 } else { sub_ch };
    guard parts > 0 && eff_ch > 0 && eff_ch <= no_decode.len && eff_ch * parts <= classes.len else { return; }

    let classbook = res.classbook;
    guard classbook >= 0 && classbook < pool.count && classbook < pool.books.len else { return; }
    let c_per_cw = pool.books[classbook].dim;
    guard c_per_cw >= 1 else { return; }

    let use_r2_flat = res.res_type == 2 && sub_ch >= 2 && sub_ch <= 6 && r_end <= r2_buf.len;
    let r2_zero_len = if use_r2_flat {
        min(((r_end + sub_ch - 1) / sub_ch) * sub_ch, r2_buf.len)
    } else {
        0
    };
    if use_r2_flat {
        vorbis_zero_f32(r2_buf, r2_zero_len);
    }

    let cls_cnt = res.classifications;
    let cls_recip = res.cls_recip;
    let max_pass = min(res.max_pass, 8);
    for pass in max_pass {
        var p_idx: i64 = 0;
        while p_idx < parts {
            if pass == 0 {
                for ch in eff_ch {
                    if res.res_type != 2 && no_decode[ch] {
                        continue;
                    }
                    let cw = vorbis_decode_scalar_cb(r, src, pool, pool.books[classbook]);
                    if cw < 0 {
                        return;
                    }
                    var temp: i64 = cw;
                    var k = c_per_cw - 1;
                    while k >= 0 {
                        var c_val: i64 = 0;
                        if cls_cnt >= 2 {
                            let q = (((temp as! u64) * cls_recip) >> 39) as! i64;
                            c_val = temp - q * cls_cnt;
                            temp = q;
                            guard c_val >= 0 && c_val < cls_cnt else { return; }
                        }
                        let cl_idx = ch * parts + p_idx + k;
                        if p_idx + k < parts && cl_idx >= 0 && cl_idx < classes.len {
                            classes[cl_idx] = c_val as! u8;
                        }
                        k -= 1;
                    }
                }
            }

            var j: i64 = 0;
            while j < c_per_cw && p_idx < parts {
                for ch in eff_ch {
                    if res.res_type != 2 && no_decode[ch] {
                        continue;
                    }
                    let cl_idx = ch * parts + p_idx;
                    guard cl_idx >= 0 && cl_idx < classes.len else { return; }
                    let cls: i64 = classes[cl_idx];
                    let b_idx = cls * 8 + pass;
                    guard cls >= 0 && cls < 64 && b_idx >= 0 && b_idx < res.books.len else { continue; }
                    let bk: i64 = res.books[b_idx];
                    if bk < 0 || bk >= pool.count || bk >= pool.books.len {
                        continue;
                    }
                    let dim = pool.books[bk].dim;
                    guard dim >= 1 && dim <= 64 else { continue; }
                    let off = r_begin + p_idx * psize;

                    if res.res_type == 0 {
                        var vq_tmp: f32[64] = [0.0; 64];
                        let real_ch = sub_chs[ch];
                        let ch_base = real_ch * VORBIS_MAX_HALF_BLOCK;
                        let step = psize / dim;
                        for s in step {
                            if !vorbis_decode_vq(r, src, pool, bk, vq_tmp[..]) {
                                return;
                            }
                            for d in dim {
                                let idx = off + s + d * step;
                                let s_idx = ch_base + idx;
                                if idx >= 0 && idx < n && s_idx >= 0 && s_idx < spec.len {
                                    spec[s_idx] += vq_tmp[d];
                                }
                            }
                        }
                    } else if res.res_type == 1 {
                        let ch_base = sub_chs[ch] * VORBIS_MAX_HALF_BLOCK;
                        let ch_end = ch_base + VORBIS_MAX_HALF_BLOCK;
                        guard ch_base >= 0 && ch_end >= ch_base && ch_end <= spec.len else { return; }
                        if !vorbis_decode_r1_part(
                            r, src, pool, bk, off, psize, n, spec[ch_base..ch_end],
                        ) {
                            return;
                        }
                    } else if use_r2_flat {
                        let book .= pool.books[bk];
                        if !book.seq_p && book.used_count != 1 && (book.lookup_type == 1 || book.lookup_type == 2)
                            && off >= 0 && psize >= 0 && off + psize <= r_end {
                            if !vorbis_decode_r1_fast(r, src, pool, book, off, psize, r_end, r2_buf) {
                                return;
                            }
                        } else if !vorbis_decode_r1_part(r, src, pool, bk, off, psize, r_end, r2_buf) {
                            return;
                        }
                    } else if sub_ch == 2 {
                        let b0 = sub_chs[0] * VORBIS_MAX_HALF_BLOCK;
                        let b1 = sub_chs[1] * VORBIS_MAX_HALF_BLOCK;
                        let e0 = b0 + VORBIS_MAX_HALF_BLOCK;
                        let e1 = b1 + VORBIS_MAX_HALF_BLOCK;
                        guard sub_chs[0] != sub_chs[1]
                            && b0 >= 0 && e0 >= b0 && e0 <= spec.len
                            && b1 >= 0 && e1 >= b1 && e1 <= spec.len else {
                            return;
                        }
                        if !vorbis_decode_r2_stereo_part(
                            r, src, pool, bk, off, psize, n,
                            spec[b0..e0],
                            spec[b1..e1],
                        ) {
                            return;
                        }
                    } else if sub_ch == 1 {
                        let b0 = sub_chs[0] * VORBIS_MAX_HALF_BLOCK;
                        let e0 = b0 + VORBIS_MAX_HALF_BLOCK;
                        guard b0 >= 0 && e0 >= b0 && e0 <= spec.len else { return; }
                        if !vorbis_decode_r1_part(
                            r, src, pool, bk, off, psize, n, spec[b0..e0],
                        ) {
                            return;
                        }
                    } else {
                        if !vorbis_decode_r2_multi_part(
                            r, src, pool, bk, off, psize, n, sub_ch, sub_chs, spec,
                        ) {
                            return;
                        }
                    }
                }
                p_idx += 1;
                j += 1;
            }
        }
    }
    if use_r2_flat {
        vorbis_deinterleave_r2(r2_buf, r_begin, r_end, n, sub_ch, sub_chs, spec);
    }
}

// Applies the Vorbis slope window in-place to one `cur_n`-sample IMDCT output buffer.
checkfree fn vorbis_apply_window(
    dec:      const OggVorbisDecoder&,
    pcm:      f32[:],
    bf:       u8,
    prev_win: u32,
    next_win: u32,
) {
    let bs0 = dec.info.blocksize_0;
    let bs1 = dec.info.blocksize_1;
    let h0 = bs0 >> 1;
    let h1 = bs1 >> 1;
    guard bs0 >= 64 && bs0 <= VORBIS_MAX_BLOCKSIZE && bs1 >= bs0 && bs1 <= VORBIS_MAX_BLOCKSIZE else { return; }
    guard h0 >= 32 && h0 <= VORBIS_MAX_HALF_BLOCK && h0 * 2 == bs0 else { return; }
    guard h1 >= 32 && h1 <= VORBIS_MAX_HALF_BLOCK && h1 * 2 == bs1 else { return; }

    if bf == 0 {
        guard pcm.len >= bs0 else { return; }
        let pcm_r = pcm[h0..bs0];
        guard pcm_r.len >= h0 else { return; }
        for i in h0 {
            pcm[i] *= dec.win0[i];
        }
        for i in h0 {
            pcm_r[i] *= dec.win0_rev[i];
        }
        return;
    }

    guard pcm.len >= bs1 else { return; }

    // Long block left half (`0 .. h1`).
    if prev_win != 0 {
        for i in h1 {
            pcm[i] *= dec.win1[i];
        }
    } else {
        let l_start = (bs1 >> 2) - (bs0 >> 2);
        guard l_start >= 0 && l_start + h0 <= bs1 else { return; }
        for i in l_start {
            pcm[i] = 0.0;
        }
        let dst_l = pcm[l_start..l_start + h0];
        guard dst_l.len >= h0 else { return; }
        for i in h0 {
            dst_l[i] *= dec.win0[i];
        }
    }

    // Long block right half (`h1 .. bs1`).
    if next_win != 0 {
        let pcm_r = pcm[h1..bs1];
        guard pcm_r.len >= h1 else { return; }
        for i in h1 {
            pcm_r[i] *= dec.win1_rev[i];
        }
    } else {
        let r_start = (3 * bs1 >> 2) - (bs0 >> 2);
        let r_end = r_start + h0;
        guard r_start >= 0 && r_end >= 0 && r_end <= bs1 else { return; }
        let dst_r = pcm[r_start..r_end];
        guard dst_r.len >= h0 else { return; }
        for i in h0 {
            dst_r[i] *= dec.win0_rev[i];
        }
        for i in r_end..bs1 {
            pcm[i] = 0.0;
        }
    }
}

// Inverse polar channel coupling helper (`checkfree`, branchless SIMD).
checkfree fn vorbis_uncouple(mag: f32[:], ang: f32[:], n2: i64) {
    guard n2 >= 0 && mag.len >= n2 && ang.len >= n2 else { return; }
    for i in n2 {
        let m = mag[i];
        let a = ang[i];
        let d = if m > 0.0 { a } else { -a };
        let ap = a > 0.0;
        mag[i] = if ap { m } else { m + d };
        ang[i] = if ap { m - d } else { m };
    }
}

// Maps Xiph Vorbis I Section 4.3.9 channel index to SMPTE PCM slot (`[FL, FR, C, LFE, RL, RR]`).
inline fn vorbis_smpte_slot(ch: i64, nch: i64) -> i64 {
    if nch == 3 || nch == 5 {
        if ch == 1 { return 2; }
        if ch == 2 { return 1; }
    } else if nch == 6 {
        if ch == 1 { return 2; }
        if ch == 2 { return 1; }
        if ch == 3 { return 4; }
        if ch == 4 { return 5; }
        if ch == 5 { return 3; }
    }
    return ch;
}

// Checkfree overlap-add + right-half save for one Vorbis channel (writing to interleaved slot `out_ch`).
checkfree fn vorbis_overlap_add_ch(
    prev_right: f32[:],
    cur_pcm:    const f32[:],
    out_pcm:    f32[:],
    has_prev:   bool,
    pn:         i64,
    cur_n:      i64,
    out_frames: i64,
    out_ch:     i64,
    nch:        i64,
) {
    let n2 = cur_n >> 1;
    guard n2 >= 32 && n2 <= VORBIS_MAX_HALF_BLOCK && n2 * 2 == cur_n else { return; }
    guard prev_right.len >= VORBIS_MAX_HALF_BLOCK && cur_pcm.len >= cur_n else { return; }
    guard nch >= 1 && nch <= VORBIS_MAX_CHANNELS && out_ch >= 0 && out_ch < nch else { return; }
    if has_prev {
        if pn == cur_n {
            if nch == 1 {
                guard out_pcm.len >= n2 else { return; }
                for i in n2 {
                    out_pcm[i] = prev_right[i] + cur_pcm[i];
                }
            } else if nch == 2 {
                guard out_pcm.len >= n2 * 2 else { return; }
                if out_ch == 0 {
                    for i in n2 {
                        out_pcm[i * 2] = prev_right[i] + cur_pcm[i];
                    }
                } else {
                    for i in n2 {
                        out_pcm[i * 2 + 1] = prev_right[i] + cur_pcm[i];
                    }
                }
            } else {
                guard out_pcm.len >= n2 * nch else { return; }
                for i in n2 {
                    let dst = i * nch + out_ch;
                    if dst >= 0 && dst < out_pcm.len {
                        out_pcm[dst] = prev_right[i] + cur_pcm[i];
                    }
                }
            }
        } else if pn < cur_n {
            let p_half = pn >> 1;
            let pad_len = (cur_n >> 2) - (pn >> 2);
            let cur_end = pad_len + out_frames;
            guard out_frames >= 0 && p_half >= 0 && p_half <= out_frames && p_half <= VORBIS_MAX_HALF_BLOCK else { return; }
            guard pad_len >= 0 && pad_len <= cur_end && cur_end <= cur_n else { return; }
            let cur_s = cur_pcm[pad_len..cur_end];
            guard cur_s.len >= out_frames else { return; }
            if nch == 1 {
                guard out_pcm.len >= out_frames else { return; }
                for i in p_half {
                    out_pcm[i] = prev_right[i] + cur_s[i];
                }
                for i in p_half..out_frames {
                    out_pcm[i] = cur_s[i];
                }
            } else if nch == 2 {
                guard out_pcm.len >= out_frames * 2 else { return; }
                if out_ch == 0 {
                    for i in p_half {
                        out_pcm[i * 2] = prev_right[i] + cur_s[i];
                    }
                    for i in p_half..out_frames {
                        out_pcm[i * 2] = cur_s[i];
                    }
                } else {
                    for i in p_half {
                        out_pcm[i * 2 + 1] = prev_right[i] + cur_s[i];
                    }
                    for i in p_half..out_frames {
                        out_pcm[i * 2 + 1] = cur_s[i];
                    }
                }
            } else {
                guard out_pcm.len >= out_frames * nch else { return; }
                for i in p_half {
                    let dst = i * nch + out_ch;
                    if dst >= 0 && dst < out_pcm.len {
                        out_pcm[dst] = prev_right[i] + cur_s[i];
                    }
                }
                for i in p_half..out_frames {
                    let dst = i * nch + out_ch;
                    if dst >= 0 && dst < out_pcm.len {
                        out_pcm[dst] = cur_s[i];
                    }
                }
            }
        } else {
            let pad_len = (pn >> 2) - (cur_n >> 2);
            let p_end = pad_len + n2;
            guard pad_len >= 0 && pad_len <= p_end && p_end <= out_frames && p_end <= VORBIS_MAX_HALF_BLOCK else { return; }
            let prev_mid = prev_right[pad_len..p_end];
            guard prev_mid.len >= n2 else { return; }
            if nch == 1 {
                guard out_pcm.len >= p_end else { return; }
                let out_mid = out_pcm[pad_len..p_end];
                guard out_mid.len >= n2 else { return; }
                for i in pad_len {
                    out_pcm[i] = prev_right[i];
                }
                for i in n2 {
                    out_mid[i] = prev_mid[i] + cur_pcm[i];
                }
            } else if nch == 2 {
                let s_off = pad_len * 2;
                let s_end = p_end * 2;
                guard s_off >= 0 && s_off <= s_end && s_end <= out_pcm.len else { return; }
                let out_mid = out_pcm[s_off..s_end];
                guard out_mid.len >= n2 * 2 else { return; }
                if out_ch == 0 {
                    for i in pad_len {
                        out_pcm[i * 2] = prev_right[i];
                    }
                    for i in n2 {
                        out_mid[i * 2] = prev_mid[i] + cur_pcm[i];
                    }
                } else {
                    for i in pad_len {
                        out_pcm[i * 2 + 1] = prev_right[i];
                    }
                    for i in n2 {
                        out_mid[i * 2 + 1] = prev_mid[i] + cur_pcm[i];
                    }
                }
            } else {
                guard out_pcm.len >= p_end * nch else { return; }
                for i in pad_len {
                    let dst = i * nch + out_ch;
                    if dst >= 0 && dst < out_pcm.len {
                        out_pcm[dst] = prev_right[i];
                    }
                }
                for i in n2 {
                    let dst = (pad_len + i) * nch + out_ch;
                    if dst >= 0 && dst < out_pcm.len {
                        out_pcm[dst] = prev_mid[i] + cur_pcm[i];
                    }
                }
            }
        }
    }

    let cur_right = cur_pcm[n2..cur_n];
    guard cur_right.len >= n2 else { return; }
    for i in n2 {
        prev_right[i] = cur_right[i];
    }
}

// Unit-stride SSE2 fused window + overlap-add for steady-state same-blocksize planar output (`checkfree`).
checkfree fn vorbis_window_ola_same_planar(
    cur_pcm:    const f32[:],
    win:        const f32[:],
    win_rev:    const f32[:],
    prev_right: f32[:],
    out_lin:    f32[:],
    n2:         i64,
) {
    guard n2 >= 32 && n2 <= VORBIS_MAX_HALF_BLOCK && n2 * 2 <= cur_pcm.len else { return; }
    guard win.len >= n2 && win_rev.len >= n2 && prev_right.len >= n2 && out_lin.len >= n2 else { return; }
    let cur_r = cur_pcm[n2..n2 * 2];
    guard cur_r.len >= n2 else { return; }
    for i in n2 {
        out_lin[i] = prev_right[i] + cur_pcm[i] * win[i];
        prev_right[i] = cur_r[i] * win_rev[i];
    }
}

// 4x-unrolled checkfree planar-to-interleaved 6-channel PCM gather for Vorbis 5.1 (`frames` frames).
checkfree fn vorbis_interleave_6ch(
    c0:      const f32[:],
    c1:      const f32[:],
    c2:      const f32[:],
    c3:      const f32[:],
    c4:      const f32[:],
    c5:      const f32[:],
    out_pcm: f32[:],
    frames:  i64,
) {
    guard frames > 0 && frames <= VORBIS_MAX_HALF_BLOCK else { return; }
    guard c0.len >= frames && c1.len >= frames && c2.len >= frames &&
          c3.len >= frames && c4.len >= frames && c5.len >= frames && out_pcm.len >= frames * 6 else {
        return;
    }
    let groups = frames >> 2;
    for g in groups {
        let i = g * 4;
        let d = g * 24;
        guard i >= 0 && i + 3 < frames && d >= 0 && d + 23 < out_pcm.len else { break; }
        out_pcm[d] = c0[i];      out_pcm[d + 1] = c1[i];      out_pcm[d + 2] = c2[i];
        out_pcm[d + 3] = c3[i];  out_pcm[d + 4] = c4[i];      out_pcm[d + 5] = c5[i];
        out_pcm[d + 6] = c0[i + 1];  out_pcm[d + 7] = c1[i + 1];  out_pcm[d + 8] = c2[i + 1];
        out_pcm[d + 9] = c3[i + 1];  out_pcm[d + 10] = c4[i + 1]; out_pcm[d + 11] = c5[i + 1];
        out_pcm[d + 12] = c0[i + 2]; out_pcm[d + 13] = c1[i + 2]; out_pcm[d + 14] = c2[i + 2];
        out_pcm[d + 15] = c3[i + 2]; out_pcm[d + 16] = c4[i + 2]; out_pcm[d + 17] = c5[i + 2];
        out_pcm[d + 18] = c0[i + 3]; out_pcm[d + 19] = c1[i + 3]; out_pcm[d + 20] = c2[i + 3];
        out_pcm[d + 21] = c3[i + 3]; out_pcm[d + 22] = c4[i + 3]; out_pcm[d + 23] = c5[i + 3];
    }
    let tail_start = groups * 4;
    for i in tail_start..frames {
        let d = i * 6;
        guard d >= 0 && d + 5 < out_pcm.len else { break; }
        out_pcm[d] = c0[i];     out_pcm[d + 1] = c1[i]; out_pcm[d + 2] = c2[i];
        out_pcm[d + 3] = c3[i]; out_pcm[d + 4] = c4[i]; out_pcm[d + 5] = c5[i];
    }
}

// Decodes one raw Vorbis I audio packet `p` (from Ogg, WebM, or MP4) into interleaved `f32` samples.
// The very first audio packet primes the overlap-add buffer and returns `frames_written: 0, err: None`.
fn decode_raw_packet(dec: OggVorbisDecoder&, p: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard dec.headers_parsed else { return DecodeResult { err: CodecError.InvalidHeader }; }
    guard p.len >= 1 else {
        return DecodeResult { bytes_consumed: p.len, frames_written: 0, err: CodecError.None };
    }

    var r = VorbisBitReader {};
    let ptype, ok_pt = r.read_bits(p, 1);
    guard ok_pt && ptype == 0 else { return DecodeResult { err: CodecError.CorruptedBitstream }; }

    let mode_bits = vorbis_ilog((dec.mode_count as! i32) - 1);
    let mode_u, ok_m = r.read_bits(p, mode_bits);
    guard ok_m && mode_u < dec.mode_count && mode_u < dec.modes.len else { return DecodeResult { err: CodecError.CorruptedBitstream }; }

    let mode = dec.modes[mode_u];
    let cur_n = if mode.blockflag != 0 { dec.info.blocksize_1 } else { dec.info.blocksize_0 };
    let n2 = cur_n >> 1;

    var prev_win: u32 = 0;
    var next_win: u32 = 0;
    if mode.blockflag != 0 {
        let pw, ok_pw = r.read_bits(p, 1);
        let nw, ok_nw = r.read_bits(p, 1);
        guard ok_pw && ok_nw else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        prev_win = pw;
        next_win = nw;
    }

    let nch: i64 = dec.info.channels;
    guard nch >= 1 && nch <= VORBIS_MAX_CHANNELS else {
        return DecodeResult { err: CodecError.UnsupportedChannelLayout };
    }
    guard cur_n > 0 && cur_n <= VORBIS_MAX_BLOCKSIZE else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }
    let out_frames: i64 = if dec.has_prev { (dec.prev_n >> 2) + (cur_n >> 2) } else { 0 };
    if out_frames > 0 && out_pcm.len < out_frames * nch {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let map_idx: i64 = mode.mapping;
    guard map_idx >= 0 && map_idx < dec.mappings.len else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }
    let mp .= dec.mappings[map_idx];
    let submaps = mp.submaps;
    let csteps = mp.coupling_steps;
    guard submaps >= 1 && submaps <= mp.submap_floor.len && submaps <= mp.submap_residue.len &&
          csteps >= 0 && csteps <= mp.magnitude.len && csteps <= mp.angle.len else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }

    // Phase 1: Floor decode per channel.
    var floor_y:   i32[390] = [0; 390]; // 6 ch x 65 (Floor 1)
    var f0_amp:    u32[6]   = [0; 6];
    var floor_nz:  bool[6]  = [false; 6];
    var no_decode: bool[6]  = [false; 6];
    for ch in nch {
        let sm: i64 = mp.mux[ch];
        guard sm >= 0 && sm < submaps else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        let fl_idx: i64 = mp.submap_floor[sm];
        guard fl_idx >= 0 && fl_idx < dec.floor_types.len && fl_idx < dec.floors.len && fl_idx < dec.floors0.len else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        var nz = false;
        if dec.floor_types[fl_idx] == 0 {
            let lsp_off = ch * 256;
            nz = vorbis_floor0_decode(
                r, p, dec.books, dec.floors0[fl_idx], f0_amp[ch], dec.f0_lsp[lsp_off..lsp_off + 256],
            );
        } else {
            let fy_off = ch * 65;
            nz = vorbis_floor1_decode(r, p, dec.books, dec.floors[fl_idx], floor_y[fy_off..fy_off + 65]);
        }
        floor_nz[ch] = nz;
        no_decode[ch] = !nz;
    }

    // Propagate non-zero flag across coupled channel pairs (Xiph Section 4.3.3).
    for k in csteps {
        let m_ch: i64 = mp.magnitude[k];
        let a_ch: i64 = mp.angle[k];
        if m_ch >= 0 && a_ch >= 0 && m_ch < nch && a_ch < nch && m_ch < VORBIS_MAX_CHANNELS && a_ch < VORBIS_MAX_CHANNELS && (!no_decode[m_ch] || !no_decode[a_ch]) {
            no_decode[m_ch] = false;
            no_decode[a_ch] = false;
        }
    }

    // Phase 2: Residue decode per submap (zero only active `0..n2` slices in decoder scratch).
    for ch in nch {
        let off = ch * VORBIS_MAX_HALF_BLOCK;
        vorbis_zero_f32(dec.spec[off..off + VORBIS_MAX_HALF_BLOCK], n2);
    }
    var ch_max_bin: i64[6] = [0; 6];
    for sm in submaps {
        var sub_skip: bool[6] = [true; 6];
        var sub_chs:  i64[6]  = [0; 6];
        var sub_ch:   i64     = 0;
        for ch in nch {
            if mp.mux[ch] == sm && sub_ch < VORBIS_MAX_CHANNELS {
                sub_skip[sub_ch] = no_decode[ch];
                sub_chs[sub_ch] = ch;
                sub_ch += 1;
            }
        }
        if sub_ch > 0 {
            guard sub_ch <= sub_chs.len && sub_ch <= sub_skip.len else {
                return DecodeResult { err: CodecError.CorruptedBitstream };
            }
            let res_idx: i64 = mp.submap_residue[sm];
            guard res_idx >= 0 && res_idx < dec.residues.len else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
            let res .= dec.residues[res_idx];
            if res.res_type == 2 {
                let r_end = min(res.end, n2 * sub_ch);
                let eff = min((r_end + sub_ch - 1) / sub_ch, n2);
                for c in sub_ch {
                    let rc = sub_chs[c];
                    if rc >= 0 && rc < ch_max_bin.len {
                        ch_max_bin[rc] = max(ch_max_bin[rc], eff);
                    }
                }
            } else {
                let r_end = min(res.end, n2);
                for c in sub_ch {
                    if !sub_skip[c] {
                        let rc = sub_chs[c];
                        if rc >= 0 && rc < ch_max_bin.len {
                            ch_max_bin[rc] = max(ch_max_bin[rc], r_end);
                        }
                    }
                }
            }
            vorbis_decode_residue(
                r, p, dec.books, res, n2,
                sub_ch, sub_chs[..], sub_skip[..], dec.res_classes[..], dec.r2_buf[..], dec.spec[..],
            );
        }
    }

    // Phase 3: Inverse channel polar coupling (reverse order, Xiph Section 4.3.4).
    var k = csteps - 1;
    while k >= 0 {
        guard k < csteps else { break; }
        let m_ch: i64 = mp.magnitude[k];
        let a_ch: i64 = mp.angle[k];
        if m_ch >= 0 && a_ch >= 0 && m_ch != a_ch && m_ch < nch && a_ch < nch && m_ch < ch_max_bin.len && a_ch < ch_max_bin.len {
            let mb = max(ch_max_bin[m_ch], ch_max_bin[a_ch]);
            ch_max_bin[m_ch] = mb;
            ch_max_bin[a_ch] = mb;
            let m_off = m_ch * VORBIS_MAX_HALF_BLOCK;
            let a_off = a_ch * VORBIS_MAX_HALF_BLOCK;
            vorbis_uncouple(
                dec.spec[m_off..m_off + VORBIS_MAX_HALF_BLOCK],
                dec.spec[a_off..a_off + VORBIS_MAX_HALF_BLOCK],
                n2,
            );
        }
        k -= 1;
    }

    // Phase 4: Multiply floor curve, execute O(N log N) IMDCT, apply window, and overlap-add.
    let use_planar_6ch = nch == 6 && dec.has_prev && out_frames > 0 && out_frames <= VORBIS_MAX_HALF_BLOCK;
    let fast_fused_6ch = use_planar_6ch && dec.prev_n == cur_n && (mode.blockflag == 0 || (prev_win != 0 && next_win != 0));
    if fast_fused_6ch && cur_n == 2048 {
        for ch in 6 {
            let sp_off = ch * VORBIS_MAX_HALF_BLOCK;
            let prev_off = ch * VORBIS_MAX_HALF_BLOCK;
            let ch_spec = dec.spec[sp_off..sp_off + VORBIS_MAX_HALF_BLOCK];
            let prev_s = dec.prev_right[prev_off..prev_off + VORBIS_MAX_HALF_BLOCK];
            if !floor_nz[ch] {
                guard n2 >= 0 && n2 <= ch_spec.len && n2 <= prev_s.len else {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                for i in n2 {
                    ch_spec[i] = prev_s[i];
                    prev_s[i] = 0.0;
                }
                continue;
            }
            let sm: i64 = mp.mux[ch];
            guard sm >= 0 && sm < submaps else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
            let fl_idx: i64 = mp.submap_floor[sm];
            guard fl_idx >= 0 && fl_idx < dec.floor_types.len && fl_idx < dec.floors.len && fl_idx < dec.floors0.len else {
                return DecodeResult { err: CodecError.CorruptedBitstream };
            }
            if dec.floor_types[fl_idx] == 0 {
                let lsp_off = ch * 256;
                if mode.blockflag == 0 {
                    if dec.f0_map0_fl != fl_idx {
                        vorbis_floor0_build_map(dec.floors0[fl_idx], n2, dec.f0_map0[..]);
                        dec.f0_map0_fl = fl_idx;
                    }
                    vorbis_floor0_apply(dec.floors0[fl_idx], dec.f0_map0[..], f0_amp[ch], dec.f0_lsp[lsp_off..lsp_off + 256], ch_spec, n2);
                } else {
                    if dec.f0_map1_fl != fl_idx {
                        vorbis_floor0_build_map(dec.floors0[fl_idx], n2, dec.f0_map1[..]);
                        dec.f0_map1_fl = fl_idx;
                    }
                    vorbis_floor0_apply(dec.floors0[fl_idx], dec.f0_map1[..], f0_amp[ch], dec.f0_lsp[lsp_off..lsp_off + 256], ch_spec, n2);
                }
            } else {
                let fl_n = ch_max_bin[ch];
                if fl_n > 0 {
                    let fy_off = ch * 65;
                    vorbis_floor1_apply(dec.floors[fl_idx], floor_y[fy_off..fy_off + 65], ch_spec, fl_n);
                }
            }
        }
        let m_stride = VORBIS_MAX_HALF_BLOCK;
        let win_s = if mode.blockflag == 0 { dec.win0[..] } else { dec.win1[..] };
        let win_rev_s = if mode.blockflag == 0 { dec.win0_rev[..] } else { dec.win1_rev[..] };
        let tw_re_s = if mode.blockflag == 0 { dec.tw_re0[..] } else { dec.tw_re1[..] };
        let tw_im_s = if mode.blockflag == 0 { dec.tw_im0[..] } else { dec.tw_im1[..] };
        let tw_re_br_s = if mode.blockflag == 0 { dec.tw_re_br0[..] } else { dec.tw_re_br1[..] };
        let tw_im_br_s = if mode.blockflag == 0 { dec.tw_im_br0[..] } else { dec.tw_im_br1[..] };
        let fft_re_s = if mode.blockflag == 0 { dec.fft_re0[..] } else { dec.fft_re1[..] };
        let fft_im_s = if mode.blockflag == 0 { dec.fft_im0[..] } else { dec.fft_im1[..] };
        let r4_tw_s = if mode.blockflag == 0 { dec.r4_tw0[..] } else { dec.r4_tw1[..] };
        let bitrev_s = if mode.blockflag == 0 { dec.bitrev0[..] } else { dec.bitrev1[..] };
        var start_ch: i64 = 0;
        if floor_nz[0] && floor_nz[1] && floor_nz[2] && floor_nz[3] {
            vorbis_imdct_2048_ola_inplace_4ch(
                dec.spec[0..m_stride],
                dec.spec[m_stride..2 * m_stride],
                dec.spec[2 * m_stride..3 * m_stride],
                dec.spec[3 * m_stride..4 * m_stride],
                dec.prev_right[0..m_stride],
                dec.prev_right[m_stride..2 * m_stride],
                dec.prev_right[2 * m_stride..3 * m_stride],
                dec.prev_right[3 * m_stride..4 * m_stride],
                win_s, win_rev_s, tw_re_s, tw_im_s, tw_re_br_s, tw_im_br_s, fft_re_s, fft_im_s, r4_tw_s, bitrev_s,
                dec.cur_pcm[0..4096],
            );
            start_ch = 4;
        }
        for ch in start_ch..6 {
            if floor_nz[ch] {
                let off = ch * m_stride;
                vorbis_imdct_2048_ola_inplace(
                    dec.spec[off..off + m_stride],
                    dec.prev_right[off..off + m_stride],
                    win_s, win_rev_s, tw_re_s, tw_im_s, tw_re_br_s, tw_im_br_s,
                    fft_re_s, fft_im_s, r4_tw_s, bitrev_s, dec.work_re[..], dec.work_im[..], ch_max_bin[ch],
                );
            }
        }
        let m = VORBIS_MAX_HALF_BLOCK;
        vorbis_interleave_6ch(
            dec.spec[0..m],
            dec.spec[2 * m..3 * m],
            dec.spec[m..2 * m],
            dec.spec[5 * m..6 * m],
            dec.spec[3 * m..4 * m],
            dec.spec[4 * m..5 * m],
            out_pcm,
            out_frames,
        );
        dec.prev_n = cur_n;
        dec.has_prev = true;
        return DecodeResult {
            bytes_consumed: p.len,
            frames_written: out_frames,
            err:            CodecError.None,
        };
    }
    for ch in nch {
        let sm: i64 = mp.mux[ch];
        guard sm >= 0 && sm < submaps else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        let fl_idx: i64 = mp.submap_floor[sm];
        guard fl_idx >= 0 && fl_idx < dec.floor_types.len && fl_idx < dec.floors.len && fl_idx < dec.floors0.len else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        let prev_off = ch * VORBIS_MAX_HALF_BLOCK;
        if fast_fused_6ch {
            let sp_off = ch * VORBIS_MAX_HALF_BLOCK;
            let ch_spec = dec.spec[sp_off..sp_off + VORBIS_MAX_HALF_BLOCK];
            let prev_s = dec.prev_right[prev_off..prev_off + VORBIS_MAX_HALF_BLOCK];
            if !floor_nz[ch] {
                guard n2 >= 0 && n2 <= ch_spec.len && n2 <= prev_s.len else {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                for i in n2 {
                    ch_spec[i] = prev_s[i];
                    prev_s[i] = 0.0;
                }
                continue;
            }
            if dec.floor_types[fl_idx] == 0 {
                let lsp_off = ch * 256;
                if mode.blockflag == 0 {
                    if dec.f0_map0_fl != fl_idx {
                        vorbis_floor0_build_map(dec.floors0[fl_idx], n2, dec.f0_map0[..]);
                        dec.f0_map0_fl = fl_idx;
                    }
                    vorbis_floor0_apply(dec.floors0[fl_idx], dec.f0_map0[..], f0_amp[ch], dec.f0_lsp[lsp_off..lsp_off + 256], ch_spec, n2);
                } else {
                    if dec.f0_map1_fl != fl_idx {
                        vorbis_floor0_build_map(dec.floors0[fl_idx], n2, dec.f0_map1[..]);
                        dec.f0_map1_fl = fl_idx;
                    }
                    vorbis_floor0_apply(dec.floors0[fl_idx], dec.f0_map1[..], f0_amp[ch], dec.f0_lsp[lsp_off..lsp_off + 256], ch_spec, n2);
                }
            } else {
                let fl_n = ch_max_bin[ch];
                if fl_n > 0 {
                    let fy_off = ch * 65;
                    vorbis_floor1_apply(dec.floors[fl_idx], floor_y[fy_off..fy_off + 65], ch_spec, fl_n);
                }
            }
            if mode.blockflag == 0 {
                vorbis_imdct(ch_spec, cur_n, dec.tw_re0[..], dec.tw_im0[..], dec.tw_re_br0[..], dec.tw_im_br0[..], dec.fft_re0[..], dec.fft_im0[..], dec.r4_tw0[..], dec.bitrev0[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
                vorbis_window_ola_same_planar(dec.cur_pcm[..], dec.win0[..], dec.win0_rev[..], prev_s, ch_spec, n2);
            } else {
                vorbis_imdct(ch_spec, cur_n, dec.tw_re1[..], dec.tw_im1[..], dec.tw_re_br1[..], dec.tw_im_br1[..], dec.fft_re1[..], dec.fft_im1[..], dec.r4_tw1[..], dec.bitrev1[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
                vorbis_window_ola_same_planar(dec.cur_pcm[..], dec.win1[..], dec.win1_rev[..], prev_s, ch_spec, n2);
            }
            continue;
        }

        if !floor_nz[ch] {
            vorbis_zero_f32(dec.cur_pcm[..], cur_n);
        } else {
            let sp_off = ch * VORBIS_MAX_HALF_BLOCK;
            let ch_spec = dec.spec[sp_off..sp_off + VORBIS_MAX_HALF_BLOCK];
            if dec.floor_types[fl_idx] == 0 {
                let lsp_off = ch * 256;
                if mode.blockflag == 0 {
                    if dec.f0_map0_fl != fl_idx {
                        vorbis_floor0_build_map(dec.floors0[fl_idx], n2, dec.f0_map0[..]);
                        dec.f0_map0_fl = fl_idx;
                    }
                    vorbis_floor0_apply(dec.floors0[fl_idx], dec.f0_map0[..], f0_amp[ch], dec.f0_lsp[lsp_off..lsp_off + 256], ch_spec, n2);
                } else {
                    if dec.f0_map1_fl != fl_idx {
                        vorbis_floor0_build_map(dec.floors0[fl_idx], n2, dec.f0_map1[..]);
                        dec.f0_map1_fl = fl_idx;
                    }
                    vorbis_floor0_apply(dec.floors0[fl_idx], dec.f0_map1[..], f0_amp[ch], dec.f0_lsp[lsp_off..lsp_off + 256], ch_spec, n2);
                }
            } else {
                let fl_n = ch_max_bin[ch];
                if fl_n > 0 {
                    let fy_off = ch * 65;
                    vorbis_floor1_apply(dec.floors[fl_idx], floor_y[fy_off..fy_off + 65], ch_spec, fl_n);
                }
            }
            if mode.blockflag == 0 {
                vorbis_imdct(ch_spec, cur_n, dec.tw_re0[..], dec.tw_im0[..], dec.tw_re_br0[..], dec.tw_im_br0[..], dec.fft_re0[..], dec.fft_im0[..], dec.r4_tw0[..], dec.bitrev0[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
            } else {
                vorbis_imdct(ch_spec, cur_n, dec.tw_re1[..], dec.tw_im1[..], dec.tw_re_br1[..], dec.tw_im_br1[..], dec.fft_re1[..], dec.fft_im1[..], dec.r4_tw1[..], dec.bitrev1[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
            }
            vorbis_apply_window(dec, dec.cur_pcm[..], mode.blockflag, prev_win, next_win);
        }

        if use_planar_6ch {
            let lin_off = ch * VORBIS_MAX_HALF_BLOCK;
            vorbis_overlap_add_ch(
                dec.prev_right[prev_off..prev_off + VORBIS_MAX_HALF_BLOCK],
                dec.cur_pcm[..],
                dec.spec[lin_off..lin_off + VORBIS_MAX_HALF_BLOCK],
                dec.has_prev,
                dec.prev_n,
                cur_n,
                out_frames,
                0,
                1,
            );
        } else {
            let out_slot = vorbis_smpte_slot(ch, nch);
            vorbis_overlap_add_ch(
                dec.prev_right[prev_off..prev_off + VORBIS_MAX_HALF_BLOCK],
                dec.cur_pcm[..],
                out_pcm,
                dec.has_prev,
                dec.prev_n,
                cur_n,
                out_frames,
                out_slot,
                nch,
            );
        }
    }
    if use_planar_6ch {
        let m = VORBIS_MAX_HALF_BLOCK;
        vorbis_interleave_6ch(
            dec.spec[0..m],
            dec.spec[2 * m..3 * m],
            dec.spec[m..2 * m],
            dec.spec[5 * m..6 * m],
            dec.spec[3 * m..4 * m],
            dec.spec[4 * m..5 * m],
            out_pcm,
            out_frames,
        );
    }

    dec.prev_n = cur_n;
    dec.has_prev = true;
    return DecodeResult {
        bytes_consumed: p.len,
        frames_written: out_frames,
        err:            CodecError.None,
    };
}

// Decodes the next Ogg Vorbis audio packet into interleaved `f32` samples in `out_pcm`.
// The very first audio packet primes the overlap-add buffer and returns `frames_written: 0, err: None`.
//
// Example:
//   let res = dec.decode_packet(ogg_bytes, pcm_buf);
fn decode_packet(dec: OggVorbisDecoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard dec.headers_parsed else { return DecodeResult { err: CodecError.InvalidHeader }; }
    let pkt, perr = dec.ogg.next_packet(src);
    if !perr.ok() {
        return DecodeResult { err: perr };
    }
    let plen = pkt.len;
    guard plen >= 0 && plen <= dec.ogg.pkt_buf.len else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }
    return dec.decode_raw_packet(dec.ogg.pkt_buf[..plen], out_pcm);
}

// Seeks inside an Ogg Vorbis stream to the Ogg page containing `target_frame`, resetting
// overlap-add state transactionally and returning `(page_start_granule, err)`.
//
// Example:
//   let start_gran, err = dec.seek_to_frame(ogg_bytes, 44100);
fn seek_to_frame(dec: OggVorbisDecoder&, src: const u8[:], target_frame: u64) -> u64, CodecError {
    guard dec.headers_parsed else { return 0, CodecError.InvalidHeader; }
    let gran, err = ogg_seek_granule(dec.ogg, src, target_frame);
    guard err.ok() else { return 0, err; }
    dec.has_prev = false;
    dec.prev_n = 0;
    for i in (VORBIS_MAX_CHANNELS * VORBIS_MAX_HALF_BLOCK) {
        dec.prev_right[i] = 0.0;
    }
    return gran, CodecError.None;
}

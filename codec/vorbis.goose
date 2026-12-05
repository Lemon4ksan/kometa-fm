// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Xiph Vorbis I decoder (mono & stereo, blocksizes 64..4096, Floor 1, Residue 0/1/2).
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, UFCS method API.
namespace kometa_codec;

import std;
import .types;
import .ogg_packet;
import .vorbis_tables;
import .vorbis_codebook;

const VORBIS_MAX_CHANNELS:   i64 = 2;
const VORBIS_MAX_BLOCKSIZE:  i64 = 4096;
const VORBIS_MAX_HALF_BLOCK: i64 = 2048;
const VORBIS_MAX_FLOORS:     i64 = 64;
const VORBIS_MAX_RESIDUES:   i64 = 64;
const VORBIS_MAX_MAPPINGS:   i64 = 64;
const VORBIS_MAX_MODES:      i64 = 64;
const VORBIS_MAX_FLOOR_PTS:  i64 = 65;

const VORBIS_FLOOR1_RANGES: i32[4] = [256, 128, 86, 64];

// Parsed Vorbis I identification header parameters.
struct VorbisInfo {
    channels:    u8  = 0,
    sample_rate: u32 = 0,
    blocksize_0: i64 = 0,
    blocksize_1: i64 = 0,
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
}

// Residue 0/1/2 configuration (Xiph Vorbis I Section 8.6).
struct VorbisResidue {
    res_type:        u8       = 0,
    begin:           i64      = 0,
    end:             i64      = 0,
    partition_size:  i64      = 0,
    classifications: i64      = 0,
    cls_recip:       u64      = 0, // ceil(2^32 / classifications) for division-free class unpack
    max_pass:        i64      = 0,
    classbook:       i64      = 0,
    cascade:         u8[64]   = [0; 64],
    books:           i16[512] = [-1; 512], // 64 classes x 8 passes
}

// Channel mapping configuration (Xiph Vorbis I Section 4.2.4).
struct VorbisMapping {
    submaps:        i64    = 1,
    coupling_steps: i64    = 0,
    magnitude:      u8[8]  = [0; 8],
    angle:          u8[8]  = [0; 8],
    mux:            u8[2]  = [0; 2],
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
    floors:         VorbisFloor1[64]  = [VorbisFloor1 { .. }; 64],
    res_count:      i64               = 0,
    residues:       VorbisResidue[64] = [VorbisResidue { .. }; 64],
    map_count:      i64               = 0,
    mappings:       VorbisMapping[64] = [VorbisMapping { .. }; 64],
    mode_count:     i64               = 0,
    modes:          VorbisMode[64]    = [VorbisMode { .. }; 64],
    win0:           f32[2048]         = [0.0; 2048],
    win1:           f32[2048]         = [0.0; 2048],
    tw_re0:         f32[1024]         = [0.0; 1024],
    tw_im0:         f32[1024]         = [0.0; 1024],
    fft_re0:        f32[1024]         = [0.0; 1024],
    fft_im0:        f32[1024]         = [0.0; 1024],
    r4_tw0:         f32[2432]         = [0.0; 2432],
    bitrev0:        u16[1024]         = [0; 1024],
    tw_re1:         f32[1024]         = [0.0; 1024],
    tw_im1:         f32[1024]         = [0.0; 1024],
    fft_re1:        f32[1024]         = [0.0; 1024],
    fft_im1:        f32[1024]         = [0.0; 1024],
    r4_tw1:         f32[2432]         = [0.0; 2432],
    bitrev1:        u16[1024]         = [0; 1024],
    prev_right:     f32[4096]         = [0.0; 4096], // 2 ch x 2048
    spec0:          f32[2048]         = [0.0; 2048],
    spec1:          f32[2048]         = [0.0; 2048],
    work_re:        f32[1024]         = [0.0; 1024],
    work_im:        f32[1024]         = [0.0; 1024],
    cur_pcm:        f32[4096]         = [0.0; 4096],
    res_classes:    u8[4096]          = [0; 4096],
    prev_n:         i64               = 0,
    has_prev:       bool              = false,
    headers_parsed: bool              = false,
}

// Resets packet reader, overlap-add history, and header state.
fn reset(dec: OggVorbisDecoder&) {
    dec.ogg.reset();
    dec.books.reset();
    dec.floor_count = 0;
    dec.res_count = 0;
    dec.map_count = 0;
    dec.mode_count = 0;
    dec.prev_n = 0;
    dec.has_prev = false;
    dec.headers_parsed = false;
    for i in 4096 {
        dec.prev_right[i] = 0.0;
    }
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

// Parses one Floor 1 definition and precomputes `sort_order`, `low_nb`, and `high_nb`.
fn vorbis_parse_floor1(r: VorbisBitReader&, src: const u8[:], f: VorbisFloor1&) -> CodecError {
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

    for i in (max_class + 1) {
        let d_m1, ok_d = r.read_bits(src, 3);
        let subs, ok_s = r.read_bits(src, 2);
        guard ok_d && ok_s else { return CodecError.CorruptedBitstream; }
        f.class_dim[i] = (d_m1 as! u8) + 1;
        f.class_subs[i] = subs as! u8;
        if subs != 0 {
            let m, ok_m = r.read_bits(src, 8);
            guard ok_m else { return CodecError.CorruptedBitstream; }
            f.class_master[i] = m as! u8;
        } else {
            f.class_master[i] = 0;
        }
        let nsub: i64 = 1 << subs;
        for j in nsub {
            let sb, ok_sb = r.read_bits(src, 8);
            guard ok_sb else { return CodecError.CorruptedBitstream; }
            f.subclass_books[i * 8 + j] = (sb as! i16) - 1;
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
        let c:   i64 = f.part_class[i];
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

    // Precompute low_neighbor and high_neighbor per Xiph Section 9.2.4/9.2.5.
    for i in 2..vals {
        let xi = f.x_list[i];
        var lo_idx: i64 = 0;
        var lo_x:   i32 = -1;
        var hi_idx: i64 = 1;
        var hi_x:   i32 = 1000000;
        for j in i {
            let xj = f.x_list[j];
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
    }

    // Insertion-sort point indices by `x_list` ascending for `render_line`.
    for i in vals {
        f.sort_order[i] = i as! u8;
    }
    for i in 1..vals {
        let key = f.sort_order[i];
        let key_x = f.x_list[key];
        var j = i - 1;
        while j >= 0 && f.x_list[f.sort_order[j]] > key_x {
            f.sort_order[j + 1] = f.sort_order[j];
            j -= 1;
        }
        f.sort_order[j + 1] = key;
    }
    return CodecError.None;
}

// Parses one Residue 0/1/2 configuration.
fn vorbis_parse_residue(r: VorbisBitReader&, src: const u8[:], rtype: u8, res: VorbisResidue&) -> CodecError {
    let beg, ok0 = r.read_bits(src, 24);
    let end, ok1 = r.read_bits(src, 24);
    let psz, ok2 = r.read_bits(src, 24);
    let cls, ok3 = r.read_bits(src, 6);
    let cbk, ok4 = r.read_bits(src, 8);
    guard ok0 && ok1 && ok2 && ok3 && ok4 else { return CodecError.CorruptedBitstream; }

    res.res_type = rtype;
    res.begin = beg;
    res.end = end;
    res.partition_size = (psz as i64) + 1;
    res.classifications = (cls as i64) + 1;
    if res.classifications >= 2 {
        let cu: u64 = res.classifications as! u64;
        res.cls_recip = (((1 as u64) << 32) + cu - 1) / cu;
    } else {
        res.cls_recip = 0;
    }
    res.max_pass = 0;
    res.classbook = cbk;

    for i in res.classifications {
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

    for i in res.classifications {
        let c = res.cascade[i];
        for b in 8 {
            if ((c >> b) & 1) != 0 {
                let bk, ok_b = r.read_bits(src, 8);
                guard ok_b else { return CodecError.CorruptedBitstream; }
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
    guard pkt1.len >= 30 else { return CodecError.InvalidHeader; }
    let p1 = dec.ogg.pkt_buf[..pkt1.len];
    guard p1[0] == 1 && p1[1] == 'v' && p1[2] == 'o' && p1[3] == 'r' &&
          p1[4] == 'b' && p1[5] == 'i' && p1[6] == 's' else {
        return CodecError.InvalidMagic;
    }
    let version = codec_read_le_u32(p1, 7);
    guard version == 0 else { return CodecError.UnsupportedFormat; }
    let ch = p1[11];
    let sr = codec_read_le_u32(p1, 12);
    guard ch == 1 || ch == 2 else { return CodecError.UnsupportedChannelLayout; }
    guard sr > 0 else { return CodecError.UnsupportedSampleRate; }

    let bs0_exp = p1[28] & 0x0F;
    let bs1_exp = (p1[28] >> 4) & 0x0F;
    guard bs0_exp >= 6 && bs0_exp <= 12 && bs1_exp >= bs0_exp && bs1_exp <= 12 else {
        return CodecError.UnsupportedBlockSize;
    }
    guard (p1[29] & 1) == 1 else { return CodecError.InvalidHeader; }

    dec.info = VorbisInfo {
        channels:    ch,
        sample_rate: sr,
        blocksize_0: (1 as i64) << bs0_exp,
        blocksize_1: (1 as i64) << bs1_exp,
    };

    // Packet 2: Comment header (`0x03 "vorbis"`).
    let pkt2, e2 = dec.ogg.next_packet(src);
    if !e2.ok() {
        return e2;
    }
    guard pkt2.len >= 7 else { return CodecError.InvalidHeader; }
    let p2 = dec.ogg.pkt_buf[..pkt2.len];
    guard p2[0] == 3 && p2[1] == 'v' && p2[2] == 'o' && p2[3] == 'r' &&
          p2[4] == 'b' && p2[5] == 'i' && p2[6] == 's' else {
        return CodecError.InvalidHeader;
    }

    // Packet 3: Setup header (`0x05 "vorbis"`).
    let pkt3, e3 = dec.ogg.next_packet(src);
    if !e3.ok() {
        return e3;
    }
    guard pkt3.len >= 8 else { return CodecError.InvalidHeader; }
    let p3 = dec.ogg.pkt_buf[..pkt3.len];
    guard p3[0] == 5 && p3[1] == 'v' && p3[2] == 'o' && p3[3] == 'r' &&
          p3[4] == 'b' && p3[5] == 'i' && p3[6] == 's' else {
        return CodecError.InvalidHeader;
    }

    var r = VorbisBitReader { byte_pos: 7, .. };

    // Codebooks.
    let cb_m1, ok_cb = r.read_bits(p3, 8);
    guard ok_cb else { return CodecError.CorruptedBitstream; }
    let cb_cnt: i64 = (cb_m1 as i64) + 1;
    guard cb_cnt <= VORBIS_MAX_CODEBOOKS else { return CodecError.UnsupportedFormat; }
    dec.books.count = cb_cnt;
    for i in cb_cnt {
        let cerr = vorbis_parse_codebook(r, p3, dec.books, i);
        if !cerr.ok() {
            return cerr;
        }
    }

    // Time-domain transforms (reserved placeholders, must be 0).
    let td_m1, ok_td = r.read_bits(p3, 6);
    guard ok_td else { return CodecError.CorruptedBitstream; }
    for _ in ((td_m1 as i64) + 1) {
        let v, ok_v = r.read_bits(p3, 16);
        guard ok_v && v == 0 else { return CodecError.InvalidHeader; }
    }

    // Floors (Floor 1).
    let fl_m1, ok_fl = r.read_bits(p3, 6);
    guard ok_fl else { return CodecError.CorruptedBitstream; }
    let fl_cnt: i64 = (fl_m1 as i64) + 1;
    guard fl_cnt <= VORBIS_MAX_FLOORS else { return CodecError.UnsupportedFormat; }
    dec.floor_count = fl_cnt;
    for i in fl_cnt {
        let ftype, ok_ft = r.read_bits(p3, 16);
        guard ok_ft else { return CodecError.CorruptedBitstream; }
        guard ftype == 1 else { return CodecError.UnsupportedFormat; }
        let ferr = vorbis_parse_floor1(r, p3, dec.floors[i]);
        if !ferr.ok() {
            return ferr;
        }
    }

    // Residues (0, 1, 2).
    let rs_m1, ok_rs = r.read_bits(p3, 6);
    guard ok_rs else { return CodecError.CorruptedBitstream; }
    let rs_cnt: i64 = (rs_m1 as i64) + 1;
    guard rs_cnt <= VORBIS_MAX_RESIDUES else { return CodecError.UnsupportedFormat; }
    dec.res_count = rs_cnt;
    for i in rs_cnt {
        let rtype, ok_rt = r.read_bits(p3, 16);
        guard ok_rt && rtype <= 2 else { return CodecError.UnsupportedFormat; }
        let rerr = vorbis_parse_residue(r, p3, rtype as! u8, dec.residues[i]);
        if !rerr.ok() {
            return rerr;
        }
    }

    // Mappings.
    let mp_m1, ok_mp = r.read_bits(p3, 6);
    guard ok_mp else { return CodecError.CorruptedBitstream; }
    let mp_cnt: i64 = (mp_m1 as i64) + 1;
    guard mp_cnt <= VORBIS_MAX_MAPPINGS else { return CodecError.UnsupportedFormat; }
    dec.map_count = mp_cnt;
    let ch_bits = vorbis_ilog((dec.info.channels as i32) - 1);
    for i in mp_cnt {
        let mtype, ok_mt = r.read_bits(p3, 16);
        guard ok_mt && mtype == 0 else { return CodecError.UnsupportedFormat; }
        var mp = VorbisMapping { .. };
        let has_sm, ok_sm = r.read_bits(p3, 1);
        guard ok_sm else { return CodecError.CorruptedBitstream; }
        if has_sm != 0 {
            let sm, ok_s = r.read_bits(p3, 4);
            guard ok_s else { return CodecError.CorruptedBitstream; }
            mp.submaps = (sm as i64) + 1;
        } else {
            mp.submaps = 1;
        }
        let has_cp, ok_cp = r.read_bits(p3, 1);
        guard ok_cp else { return CodecError.CorruptedBitstream; }
        if has_cp != 0 {
            let cs, ok_cs = r.read_bits(p3, 8);
            guard ok_cs else { return CodecError.CorruptedBitstream; }
            mp.coupling_steps = (cs as i64) + 1;
            guard mp.coupling_steps <= 8 else { return CodecError.UnsupportedFormat; }
            for k in mp.coupling_steps {
                let mg, ok_mg = r.read_bits(p3, ch_bits);
                let ag, ok_ag = r.read_bits(p3, ch_bits);
                guard ok_mg && ok_ag && mg != ag else { return CodecError.InvalidHeader; }
                mp.magnitude[k] = mg as! u8;
                mp.angle[k] = ag as! u8;
            }
        }
        let resv, ok_rv = r.read_bits(p3, 2);
        guard ok_rv && resv == 0 else { return CodecError.InvalidHeader; }
        if mp.submaps > 1 {
            for c in (dec.info.channels as i64) {
                let mx, ok_mx = r.read_bits(p3, 4);
                guard ok_mx && mx < mp.submaps else { return CodecError.InvalidHeader; }
                mp.mux[c] = mx as! u8;
            }
        }
        for s in mp.submaps {
            let _, ok_t = r.read_bits(p3, 8);
            let sf, ok_f = r.read_bits(p3, 8);
            let sr, ok_r = r.read_bits(p3, 8);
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
    let md_m1, ok_md = r.read_bits(p3, 6);
    guard ok_md else { return CodecError.CorruptedBitstream; }
    let md_cnt: i64 = (md_m1 as i64) + 1;
    guard md_cnt <= VORBIS_MAX_MODES else { return CodecError.UnsupportedFormat; }
    dec.mode_count = md_cnt;
    for i in md_cnt {
        let bf, ok_bf = r.read_bits(p3, 1);
        let wt, ok_wt = r.read_bits(p3, 16);
        let tt, ok_tt = r.read_bits(p3, 16);
        let mm, ok_mm = r.read_bits(p3, 8);
        guard ok_bf && ok_wt && ok_tt && ok_mm else { return CodecError.CorruptedBitstream; }
        guard wt == 0 && tt == 0 && mm < dec.map_count else { return CodecError.InvalidHeader; }
        dec.modes[i] = VorbisMode {
            blockflag: bf as! u8,
            mapping:   mm as! u8,
        };
    }

    let framing, ok_fr = r.read_bits(p3, 1);
    guard ok_fr && framing == 1 else { return CodecError.InvalidHeader; }

    // Precompute windows and O(N log N) IMDCT twiddle + bit-reversal tables for both blocksizes.
    vorbis_fill_window(dec.win0[..], dec.info.blocksize_0 >> 1);
    vorbis_fill_window(dec.win1[..], dec.info.blocksize_1 >> 1);
    vorbis_init_imdct_tables(dec.info.blocksize_0, dec.tw_re0[..], dec.tw_im0[..], dec.fft_re0[..], dec.fft_im0[..], dec.r4_tw0[..], dec.bitrev0[..]);
    vorbis_init_imdct_tables(dec.info.blocksize_1, dec.tw_re1[..], dec.tw_im1[..], dec.fft_re1[..], dec.fft_im1[..], dec.r4_tw1[..], dec.bitrev1[..]);

    dec.headers_parsed = true;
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
        let yi: i64 = clamp(y0, 0, 255);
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
        let yi: i64 = clamp(y, 0, 255);
        guard yi >= 0 && yi < 256 else { return; }
        out[x] *= VORBIS_FLOOR1_INVERSE_DB[yi];
    }
    x += 1;
    // Fast path for valid Vorbis Y range `[0, 255]`: monotonic Bresenham stays in `0..255` (`y & 255 == y`),
    // eliminating per-pixel `clamp` branches and `guard` checks.
    if y0 >= 0 && y0 <= 255 && y1 >= 0 && y1 <= 255 {
        while x < x_lim {
            err += ady2;
            if err >= adx {
                err -= adx;
                y += sy;
            } else {
                y += base;
            }
            let yi: i64 = y & 255;
            out[x] *= VORBIS_FLOOR1_INVERSE_DB[yi];
            x += 1;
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
        let yi: i64 = clamp(y, 0, 255);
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
    let nz, ok_nz = r.read_bits(src, 1);
    if !ok_nz || nz == 0 {
        return false;
    }
    let range = VORBIS_FLOOR1_RANGES[clamp(f.multiplier - 1, 0, 3)];
    let bits = vorbis_ilog(range - 1);
    let y0, ok0 = r.read_bits(src, bits);
    let y1, ok1 = r.read_bits(src, bits);
    if !ok0 || !ok1 {
        return false;
    }
    y_out[0] = y0 as! i32;
    y_out[1] = y1 as! i32;

    var off: i64 = 2;
    for i in f.partitions {
        let cls:   i64 = f.part_class[i];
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
        for _ in cdim {
            let book: i64 = f.subclass_books[cls * 8 + (cval & csub)];
            cval >>= (cbits as! u32);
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
    let mult_idx: i64 = clamp(f.multiplier - 1, 0, 3);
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
        let pred = vorbis_render_point(f.x_list[lo], final_y[lo], f.x_list[hi], final_y[hi], f.x_list[i]);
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
            lx = hx;
            ly = hy;
        }
    }
    let hx_i: i64 = hx;
    if hx_i >= 0 && hx_i < n {
        let yi: i64 = clamp(hy, 0, 255);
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

// Decodes Vorbis Residue 0, 1, or 2 into channel spectral buffers `spec0` (and `spec1` for stereo).
fn vorbis_decode_residue(
    r:         VorbisBitReader&,
    src:       const u8[:],
    pool:      const VorbisBookPool&,
    res:       const VorbisResidue&,
    n:         i64,
    ch_count:  i64,
    no_decode: const bool[:],
    classes:   u8[:],
    spec0:     f32[:],
    spec1:     f32[:],
) {
    var all_skip = true;
    for c in ch_count {
        if !no_decode[c] {
            all_skip = false;
        }
    }
    if all_skip {
        return;
    }

    let limit_max = if res.res_type == 2 { n * ch_count } else { n };
    let r_begin = min(res.begin, limit_max);
    let r_end = min(res.end, limit_max);
    let r_size = r_end - r_begin;
    guard r_size > 0 && res.partition_size > 0 else { return; }

    let psize = res.partition_size;
    let parts = r_size / psize;
    guard parts > 0 && parts <= 2048 else { return; }

    let classbook = res.classbook;
    guard classbook >= 0 && classbook < pool.count else { return; }
    let c_per_cw = pool.books[classbook].dim;
    guard c_per_cw >= 1 else { return; }

    // Residue 2 packs all channels into a single interleaved vector; 0 & 1 decode per channel.
    let eff_ch: i64 = if res.res_type == 2 { 1 } else { ch_count };
    var vq_tmp: f32[16] = [0.0; 16];

    let cls_cnt = res.classifications;
    let cls_recip = res.cls_recip;
    for pass in res.max_pass {
        var p_idx: i64 = 0;
        while p_idx < parts {
            if pass == 0 {
                for ch in eff_ch {
                    if res.res_type != 2 && no_decode[ch] {
                        continue;
                    }
                    let cw, ok_cw = vorbis_decode_scalar(r, src, pool, classbook);
                    if !ok_cw {
                        return;
                    }
                    var temp: i64 = cw;
                    var k = c_per_cw - 1;
                    while k >= 0 {
                        var c_val: i64 = 0;
                        if cls_cnt >= 2 {
                            let q = (((temp as! u64) * cls_recip) >> 32) as! i64;
                            c_val = temp - q * cls_cnt;
                            temp = q;
                        }
                        if p_idx + k < parts {
                            classes[ch * parts + p_idx + k] = c_val as! u8;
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
                    let cls: i64 = classes[ch * parts + p_idx];
                    let bk:  i64 = res.books[cls * 8 + pass];
                    if bk < 0 || bk >= pool.count {
                        continue;
                    }
                    let dim = pool.books[bk].dim;
                    guard dim >= 1 && dim <= 16 else { continue; }
                    let off = r_begin + p_idx * psize;

                    if res.res_type == 0 {
                        let step = psize / dim;
                        for s in step {
                            if !vorbis_decode_vq(r, src, pool, bk, vq_tmp[..]) {
                                return;
                            }
                            for d in dim {
                                let idx = off + s + d * step;
                                if idx < n {
                                    if ch == 0 {
                                        spec0[idx] += vq_tmp[d];
                                    } else {
                                        spec1[idx] += vq_tmp[d];
                                    }
                                }
                            }
                        }
                    } else if res.res_type == 1 {
                        if ch == 0 {
                            if !vorbis_decode_r1_part(r, src, pool, bk, off, psize, n, spec0) {
                                return;
                            }
                        } else {
                            if !vorbis_decode_r1_part(r, src, pool, bk, off, psize, n, spec1) {
                                return;
                            }
                        }
                    } else if ch_count == 2 {
                        if !vorbis_decode_r2_stereo_part(r, src, pool, bk, off, psize, n, spec0, spec1) {
                            return;
                        }
                    } else {
                        if !vorbis_decode_r1_part(r, src, pool, bk, off, psize, n, spec0) {
                            return;
                        }
                    }
                }
                p_idx += 1;
                j += 1;
            }
        }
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
            let w = dec.win0[i];
            let rev = h0 - 1 - i;
            guard rev >= 0 && rev < h0 else { return; }
            pcm[i] *= w;
            pcm_r[rev] *= w;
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
            let rev = h1 - 1 - i;
            guard rev >= 0 && rev < h1 else { return; }
            pcm_r[rev] *= dec.win1[i];
        }
    } else {
        let r_start = (3 * bs1 >> 2) - (bs0 >> 2);
        let r_end = r_start + h0;
        guard r_start >= 0 && r_end >= 0 && r_end <= bs1 else { return; }
        let dst_r = pcm[r_start..r_end];
        guard dst_r.len >= h0 else { return; }
        for i in h0 {
            let rev = h0 - 1 - i;
            guard rev >= 0 && rev < h0 else { return; }
            dst_r[i] *= dec.win0[rev];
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

// Checkfree overlap-add + right-half save for one Vorbis channel.
checkfree fn vorbis_overlap_add_ch(
    prev_right: f32[:],
    cur_pcm:    const f32[:],
    out_pcm:    f32[:],
    has_prev:   bool,
    pn:         i64,
    cur_n:      i64,
    out_frames: i64,
    ch:         i64,
    nch:        i64,
) {
    let n2 = cur_n >> 1;
    guard n2 >= 32 && n2 <= VORBIS_MAX_HALF_BLOCK && n2 * 2 == cur_n else { return; }
    guard prev_right.len >= VORBIS_MAX_HALF_BLOCK && cur_pcm.len >= cur_n else { return; }
    guard (nch == 1 && ch == 0) || (nch == 2 && (ch == 0 || ch == 1)) else { return; }
    if has_prev {
        if pn == cur_n {
            if nch == 1 {
                guard out_pcm.len >= n2 else { return; }
                for i in n2 {
                    out_pcm[i] = prev_right[i] + cur_pcm[i];
                }
            } else {
                guard out_pcm.len >= n2 * 2 else { return; }
                if ch == 0 {
                    for i in n2 {
                        out_pcm[i * 2] = prev_right[i] + cur_pcm[i];
                    }
                } else {
                    for i in n2 {
                        out_pcm[i * 2 + 1] = prev_right[i] + cur_pcm[i];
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
            } else {
                guard out_pcm.len >= out_frames * 2 else { return; }
                if ch == 0 {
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
            } else {
                let s_off = pad_len * 2;
                let s_end = p_end * 2;
                guard s_off >= 0 && s_off <= s_end && s_end <= out_pcm.len else { return; }
                let out_mid = out_pcm[s_off..s_end];
                guard out_mid.len >= n2 * 2 else { return; }
                if ch == 0 {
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
            }
        }
    }

    let cur_right = cur_pcm[n2..cur_n];
    guard cur_right.len >= n2 else { return; }
    for i in n2 {
        prev_right[i] = cur_right[i];
    }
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
    let p = dec.ogg.pkt_buf[..pkt.len];
    guard pkt.len >= 1 else {
        return DecodeResult { bytes_consumed: pkt.len, frames_written: 0, err: CodecError.None };
    }

    var r = VorbisBitReader {};
    let ptype, ok_pt = r.read_bits(p, 1);
    guard ok_pt && ptype == 0 else { return DecodeResult { err: CodecError.CorruptedBitstream }; }

    let mode_bits = vorbis_ilog((dec.mode_count as! i32) - 1);
    let mode_u, ok_m = r.read_bits(p, mode_bits);
    guard ok_m && mode_u < dec.mode_count else { return DecodeResult { err: CodecError.CorruptedBitstream }; }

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

    let nch:        i64 = dec.info.channels;
    let out_frames: i64 = if dec.has_prev { (dec.prev_n >> 2) + (cur_n >> 2) } else { 0 };
    if out_frames > 0 && out_pcm.len < out_frames * nch {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let mp = dec.mappings[mode.mapping];

    // Phase 1: Floor decode per channel.
    var floor_y:   i32[130] = [0; 130]; // 2 ch x 65
    var no_decode: bool[2]  = [false; 2];
    for ch in nch {
        let sm:     i64 = mp.mux[ch];
        let fl_idx: i64 = mp.submap_floor[sm];
        let nz = vorbis_floor1_decode(r, p, dec.books, dec.floors[fl_idx], floor_y[ch * 65..ch * 65 + 65]);
        no_decode[ch] = !nz;
    }

    // Propagate non-zero flag across coupled channel pairs (Xiph Section 4.3.3).
    for k in mp.coupling_steps {
        let m_ch: i64 = mp.magnitude[k];
        let a_ch: i64 = mp.angle[k];
        if !no_decode[m_ch] || !no_decode[a_ch] {
            no_decode[m_ch] = false;
            no_decode[a_ch] = false;
        }
    }

    // Phase 2: Residue decode per submap (zero only active `0..n2` slice in decoder scratch).
    vorbis_zero_f32(dec.spec0[..], n2);
    if nch > 1 {
        vorbis_zero_f32(dec.spec1[..], n2);
    }
    for sm in mp.submaps {
        var sub_skip: bool[2] = [true; 2];
        var sub_ch:   i64     = 0;
        for ch in nch {
            if mp.mux[ch] == sm {
                sub_skip[sub_ch] = no_decode[ch];
                sub_ch += 1;
            }
        }
        if sub_ch > 0 {
            let res_idx: i64 = mp.submap_residue[sm];
            vorbis_decode_residue(r, p, dec.books, dec.residues[res_idx], n2, sub_ch, sub_skip[..], dec.res_classes[..], dec.spec0[..], dec.spec1[..]);
        }
    }

    // Phase 3: Inverse channel polar coupling (reverse order, Xiph Section 4.3.4).
    var k = mp.coupling_steps - 1;
    while k >= 0 {
        let m_ch: i64 = mp.magnitude[k];
        let a_ch: i64 = mp.angle[k];
        if m_ch == 0 && a_ch == 1 {
            vorbis_uncouple(dec.spec0[..], dec.spec1[..], n2);
        } else if m_ch == 1 && a_ch == 0 {
            vorbis_uncouple(dec.spec1[..], dec.spec0[..], n2);
        }
        k -= 1;
    }

    // Phase 4: Multiply floor curve, execute O(N log N) IMDCT, apply window, and overlap-add.
    for ch in nch {
        let sm:     i64 = mp.mux[ch];
        let fl_idx: i64 = mp.submap_floor[sm];
        if no_decode[ch] {
            vorbis_zero_f32(dec.cur_pcm[..], cur_n);
        } else {
            if ch == 0 {
                vorbis_floor1_apply(dec.floors[fl_idx], floor_y[0..65], dec.spec0[..], n2);
                if mode.blockflag == 0 {
                    vorbis_imdct(dec.spec0[..], cur_n, dec.tw_re0[..], dec.tw_im0[..], dec.fft_re0[..], dec.fft_im0[..], dec.r4_tw0[..], dec.bitrev0[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
                } else {
                    vorbis_imdct(dec.spec0[..], cur_n, dec.tw_re1[..], dec.tw_im1[..], dec.fft_re1[..], dec.fft_im1[..], dec.r4_tw1[..], dec.bitrev1[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
                }
            } else {
                vorbis_floor1_apply(dec.floors[fl_idx], floor_y[65..130], dec.spec1[..], n2);
                if mode.blockflag == 0 {
                    vorbis_imdct(dec.spec1[..], cur_n, dec.tw_re0[..], dec.tw_im0[..], dec.fft_re0[..], dec.fft_im0[..], dec.r4_tw0[..], dec.bitrev0[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
                } else {
                    vorbis_imdct(dec.spec1[..], cur_n, dec.tw_re1[..], dec.tw_im1[..], dec.fft_re1[..], dec.fft_im1[..], dec.r4_tw1[..], dec.bitrev1[..], dec.work_re[..], dec.work_im[..], dec.cur_pcm[..]);
                }
            }
            vorbis_apply_window(dec, dec.cur_pcm[..], mode.blockflag, prev_win, next_win);
        }

        let prev_off = ch * VORBIS_MAX_HALF_BLOCK;
        vorbis_overlap_add_ch(
            dec.prev_right[prev_off..prev_off + VORBIS_MAX_HALF_BLOCK],
            dec.cur_pcm[..],
            out_pcm,
            dec.has_prev,
            dec.prev_n,
            cur_n,
            out_frames,
            ch,
            nch,
        );
    }

    dec.prev_n = cur_n;
    dec.has_prev = true;
    return DecodeResult {
        bytes_consumed: pkt.len,
        frames_written: out_frames,
        err:            CodecError.None,
    };
}

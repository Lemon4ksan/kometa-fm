// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Monkey's Audio (APE) lossless audio decoder (`MAC ` containers, versions 3950..3990).
// Pure-Goose Sans-IO: zero heap allocations, zero data stacks, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;

const APE_MAGIC_0: u8 = 'M';
const APE_MAGIC_1: u8 = 'A';
const APE_MAGIC_2: u8 = 'C';
const APE_MAGIC_3: u8 = ' ';

const APE_MIN_VERSION:       u16 = 3950;
const APE_NEW_FMT_VERSION:   u16 = 3980;
const APE_NEW_RANGE_VERSION: u16 = 3990;
const APE_MAX_VERSION:       u16 = 3990;
const APE_DESC_MIN_BYTES:    u32 = 52;
const APE_NEW_HDR_MIN_BYTES: u32 = 24;
const APE_OLD_HDR_BYTES:     i64 = 32;

const APE_FLAG_8_BIT:             u16 = 1;
const APE_FLAG_CRC:               u16 = 2;
const APE_FLAG_HAS_PEAK_LEVEL:    u16 = 4;
const APE_FLAG_24_BIT:            u16 = 8;
const APE_FLAG_HAS_SEEK_ELEMENTS: u16 = 16;
const APE_FLAG_CREATE_WAV_HEADER: u16 = 32;

const APE_FRAMECODE_MONO_SILENCE:   u32 = 1;
const APE_FRAMECODE_STEREO_SILENCE: u32 = 3;
const APE_FRAMECODE_PSEUDO_STEREO:  u32 = 4;

const APE_COMP_FAST:       u16 = 1000;
const APE_COMP_NORMAL:     u16 = 2000;
const APE_COMP_HIGH:       u16 = 3000;
const APE_COMP_EXTRA_HIGH: u16 = 4000;
const APE_COMP_INSANE:     u16 = 5000;

const APE_MAX_CHANNELS:      u8  = 2;
const APE_MAX_NN_FILTERS:    i64 = 3;
const APE_TOTAL_NN_TAPS:     i64 = 1552;
const APE_TOTAL_NN_HIST:     i64 = 3104;
const APE_MAX_SEEK_CACHE:    i64 = 4096;
const APE_MAX_BLOCKS_FRAME:  u32 = 1179648;
const APE_CHUNK_MAX_SAMPLES: i64 = 34560;
const APE_RANGE_BOT:         u32 = 1 << 23;

const APE_INV_I8:  f32 = 1.0 / 128.0;
const APE_INV_I16: f32 = 1.0 / 32768.0;
const APE_INV_I24: f32 = 1.0 / 8388608.0;

const APE_NN_ORDERS: u16[15] = [
    0, 0, 0,
    16, 0, 0,
    64, 0, 0,
    32, 256, 0,
    16, 256, 1280,
];
const APE_NN_FRACBITS: u8[15] = [
    0, 0, 0,
    11, 0, 0,
    11, 0, 0,
    10, 13, 0,
    11, 13, 15,
];
const APE_NN_STAGES: u8[5] = [0, 1, 1, 2, 3];

const APE_COUNTS_3970: u32[65] = [
    0, 14824, 28224, 39348, 47855, 53994, 58171, 60926,
    62682, 63786, 64463, 64878, 65126, 65276, 65365, 65419,
    65450, 65469, 65480, 65487, 65491, 65493, 65494, 65495,
    65496, 65497, 65498, 65499, 65500, 65501, 65502, 65503,
    65504, 65505, 65506, 65507, 65508, 65509, 65510, 65511,
    65512, 65513, 65514, 65515, 65516, 65517, 65518, 65519,
    65520, 65521, 65522, 65523, 65524, 65525, 65526, 65527,
    65528, 65529, 65530, 65531, 65532, 65533, 65534, 65535,
    65536,
];

const APE_COUNTS_3990: u32[65] = [
    0, 19578, 36160, 48417, 56323, 60899, 63265, 64435,
    64971, 65232, 65351, 65416, 65447, 65466, 65476, 65482,
    65485, 65488, 65490, 65491, 65492, 65493, 65494, 65495,
    65496, 65497, 65498, 65499, 65500, 65501, 65502, 65503,
    65504, 65505, 65506, 65507, 65508, 65509, 65510, 65511,
    65512, 65513, 65514, 65515, 65516, 65517, 65518, 65519,
    65520, 65521, 65522, 65523, 65524, 65525, 65526, 65527,
    65528, 65529, 65530, 65531, 65532, 65533, 65534, 65535,
    65536,
];

const APE_CRC32_LUT: u32[256] = [
    0x00000000, 0x77073096, 0xEE0E612C, 0x990951BA, 0x076DC419, 0x706AF48F, 0xE963A535, 0x9E6495A3,
    0x0EDB8832, 0x79DCB8A4, 0xE0D5E91E, 0x97D2D988, 0x09B64C2B, 0x7EB17CBD, 0xE7B82D07, 0x90BF1D91,
    0x1DB71064, 0x6AB020F2, 0xF3B97148, 0x84BE41DE, 0x1ADAD47D, 0x6DDDE4EB, 0xF4D4B551, 0x83D385C7,
    0x136C9856, 0x646BA8C0, 0xFD62F97A, 0x8A65C9EC, 0x14015C4F, 0x63066CD9, 0xFA0F3D63, 0x8D080DF5,
    0x3B6E20C8, 0x4C69105E, 0xD56041E4, 0xA2677172, 0x3C03E4D1, 0x4B04D447, 0xD20D85FD, 0xA50AB56B,
    0x35B5A8FA, 0x42B2986C, 0xDBBBC9D6, 0xACBCF940, 0x32D86CE3, 0x45DF5C75, 0xDCD60DCF, 0xABD13D59,
    0x26D930AC, 0x51DE003A, 0xC8D75180, 0xBFD06116, 0x21B4F4B5, 0x56B3C423, 0xCFBA9599, 0xB8BDA50F,
    0x2802B89E, 0x5F058808, 0xC60CD9B2, 0xB10BE924, 0x2F6F7C87, 0x58684C11, 0xC1611DAB, 0xB6662D3D,
    0x76DC4190, 0x01DB7106, 0x98D220BC, 0xEFD5102A, 0x71B18589, 0x06B6B51F, 0x9FBFE4A5, 0xE8B8D433,
    0x7807C9A2, 0x0F00F934, 0x9609A88E, 0xE10E9818, 0x7F6A0DBB, 0x086D3D2D, 0x91646C97, 0xE6635C01,
    0x6B6B51F4, 0x1C6C6162, 0x856530D8, 0xF262004E, 0x6C0695ED, 0x1B01A57B, 0x8208F4C1, 0xF50FC457,
    0x65B0D9C6, 0x12B7E950, 0x8BBEB8EA, 0xFCB9887C, 0x62DD1DDF, 0x15DA2D49, 0x8CD37CF3, 0xFBD44C65,
    0x4DB26158, 0x3AB551CE, 0xA3BC0074, 0xD4BB30E2, 0x4ADFA541, 0x3DD895D7, 0xA4D1C46D, 0xD3D6F4FB,
    0x4369E96A, 0x346ED9FC, 0xAD678846, 0xDA60B8D0, 0x44042D73, 0x33031DE5, 0xAA0A4C5F, 0xDD0D7CC9,
    0x5005713C, 0x270241AA, 0xBE0B1010, 0xC90C2086, 0x5768B525, 0x206F85B3, 0xB966D409, 0xCE61E49F,
    0x5EDEF90E, 0x29D9C998, 0xB0D09822, 0xC7D7A8B4, 0x59B33D17, 0x2EB40D81, 0xB7BD5C3B, 0xC0BA6CAD,
    0xEDB88320, 0x9ABFB3B6, 0x03B6E20C, 0x74B1D29A, 0xEAD54739, 0x9DD277AF, 0x04DB2615, 0x73DC1683,
    0xE3630B12, 0x94643B84, 0x0D6D6A3E, 0x7A6A5AA8, 0xE40ECF0B, 0x9309FF9D, 0x0A00AE27, 0x7D079EB1,
    0xF00F9344, 0x8708A3D2, 0x1E01F268, 0x6906C2FE, 0xF762575D, 0x806567CB, 0x196C3671, 0x6E6B06E7,
    0xFED41B76, 0x89D32BE0, 0x10DA7A5A, 0x67DD4ACC, 0xF9B9DF6F, 0x8EBEEFF9, 0x17B7BE43, 0x60B08ED5,
    0xD6D6A3E8, 0xA1D1937E, 0x38D8C2C4, 0x4FDFF252, 0xD1BB67F1, 0xA6BC5767, 0x3FB506DD, 0x48B2364B,
    0xD80D2BDA, 0xAF0A1B4C, 0x36034AF6, 0x41047A60, 0xDF60EFC3, 0xA867DF55, 0x316E8EEF, 0x4669BE79,
    0xCB61B38C, 0xBC66831A, 0x256FD2A0, 0x5268E236, 0xCC0C7795, 0xBB0B4703, 0x220216B9, 0x5505262F,
    0xC5BA3BBE, 0xB2BD0B28, 0x2BB45A92, 0x5CB36A04, 0xC2D7FFA7, 0xB5D0CF31, 0x2CD99E8B, 0x5BDEAE1D,
    0x9B64C2B0, 0xEC63F226, 0x756AA39C, 0x026D930A, 0x9C0906A9, 0xEB0E363F, 0x72076785, 0x05005713,
    0x95BF4A82, 0xE2B87A14, 0x7BB12BAE, 0x0CB61B38, 0x92D28E9B, 0xE5D5BE0D, 0x7CDCEFB7, 0x0BDBDF21,
    0x86D3D2D4, 0xF1D4E242, 0x68DDB3F8, 0x1FDA836E, 0x81BE16CD, 0xF6B9265B, 0x6FB077E1, 0x18B74777,
    0x88085AE6, 0xFF0F6A70, 0x66063BCA, 0x11010B5C, 0x8F659EFF, 0xF862AE69, 0x616BFFD3, 0x166CCF45,
    0xA00AE278, 0xD70DD2EE, 0x4E048354, 0x3903B3C2, 0xA7672661, 0xD06016F7, 0x4969474D, 0x3E6E77DB,
    0xAED16A4A, 0xD9D65ADC, 0x40DF0B66, 0x37D83BF0, 0xA9BCAE53, 0xDEBB9EC5, 0x47B2CF7F, 0x30B5FFE9,
    0xBDBDF21C, 0xCABAC28A, 0x53B39330, 0x24B4A3A6, 0xBAD03605, 0xCDD70693, 0x54DE5729, 0x23D967BF,
    0xB3667A2E, 0xC4614AB8, 0x5D681B02, 0x2A6F2B94, 0xB40BBE37, 0xC30C8EA1, 0x5A05DF1B, 0x2D02EF8D,
];

// Parsed Monkey's Audio (`MAC `) container header and seektable geometry.
struct ApeHeader {
    version:            u16 = 0,
    compression_level:  u16 = 0,
    format_flags:       u16 = 0,
    channels:           u8  = 0,
    bits_per_sample:    u8  = 0,
    sample_rate:        u32 = 0,
    blocks_per_frame:   u32 = 0,
    final_frame_blocks: u32 = 0,
    total_ape_frames:   u32 = 0,
    total_samples:      u64 = 0,
    seektable_off:      i64 = 0,
    seektable_len:      i64 = 0,
    audio_data_off:     i64 = 0,
    audio_data_bytes:   u64 = 0,
}

// Byte-swapped 32-bit range decoder state for one Monkey's Audio frame.
struct ApeRangeState {
    buf:     u32 = 0,
    low:     u32 = 0,
    range:   u32 = 128,
    help:    u32 = 0,
    ptr:     i64 = 0,
    overrun: i64 = 0,
}

// Adaptive Rice / ksum state per channel.
struct ApeRiceState {
    k:    i32 = 10,
    ksum: u32 = 16384,
}

// Stereo/mono linear predictor state reset at every APE frame boundary.
struct ApePredState {
    o_a:  i32[4] = [0; 4],
    x_a:  i32[5] = [0; 5],
    c_aa: i32[4] = [360, 317, -109, 98],
    c_ba: i32[5] = [0; 5],
    f_a:  i32    = 0,
    l_a:  i32    = 0,
    o_b:  i32[4] = [0; 4],
    x_b:  i32[5] = [0; 5],
    c_ab: i32[4] = [360, 317, -109, 98],
    c_bb: i32[5] = [0; 5],
    f_b:  i32    = 0,
    l_b:  i32    = 0,
}

// Streaming Monkey's Audio (`.ape`) decoder with zero heap and zero data-stack allocations.
struct ApeDecoder {
    header:                 ApeHeader     = ApeHeader { .. },
    initialized:            bool          = false,
    stream_pos:             i64           = 0,
    cur_ape_frame:          u32           = 0,
    in_frame:               bool          = false,
    frame_blocks_total:     u32           = 0,
    frame_blocks_done:      u32           = 0,
    frame_flags:            u32           = 0,
    frame_expected_crc:     u32           = 0,
    frame_crc_state:        u32           = 0xFFFFFFFF,
    frame_end_rel:          i64           = -1,
    frame_aligned_file_off: i64           = 0,
    rc:                     ApeRangeState = ApeRangeState { .. },
    rice0:                  ApeRiceState  = ApeRiceState { .. },
    rice1:                  ApeRiceState  = ApeRiceState { .. },
    pred:                   ApePredState  = ApePredState { .. },
    nn_pos0:                i64[3]        = [0, 0, 0],
    nn_pos1:                i64[3]        = [0, 0, 0],
    nn_avg0:                i32[3]        = [0, 0, 0],
    nn_avg1:                i32[3]        = [0, 0, 0],
    nn_w:                   i32[3200]     = [0; 3200],
    nn_delay:               i32[6400]     = [0; 6400],
    nn_delta:               i32[6400]     = [0; 6400],
    seektable_cached:       i64           = 0,
    seektable:              u32[4096]     = [0; 4096],
}

inline fn ape_sgn(x: i32) -> i32 {
    if x > 0 { return 1; }
    if x < 0 { return -1; }
    return 0;
}

inline fn ape_sclip16(x: i32) -> i32 {
    if x < -32768 { return -32768; }
    if x > 32767 { return 32767; }
    return x;
}

inline fn ape_cdiv(x: i64, d: i64) -> i64 {
    if x < 0 {
        return -((-x) / d);
    }
    return x / d;
}

inline fn ape_wrap_i32(x: i64) -> i32 {
    return ((x as! u64) as! u32) as! i32;
}

inline fn ape_crc32_byte(crc: u32, b: u8) -> u32 {
    let idx: i64 = (crc ^ b) & 0xFF;
    return APE_CRC32_LUT[idx] ^ (crc >> 8);
}

fn ape_comp_index(comp: u16) -> i64 {
    if comp == APE_COMP_FAST { return 0; }
    if comp == APE_COMP_NORMAL { return 1; }
    if comp == APE_COMP_HIGH { return 2; }
    if comp == APE_COMP_EXTRA_HIGH { return 3; }
    if comp == APE_COMP_INSANE { return 4; }
    return -1;
}

inline fn ape_rc_read_byte(rc: ApeRangeState&, src: const u8[:]) -> u8 {
    let idx: i64 = rc.ptr ^ 3;
    rc.ptr += 1;
    if idx >= 0 && idx < src.len {
        return src[idx];
    }
    rc.overrun += 1;
    return 0;
}

fn ape_rc_init(rc: ApeRangeState&, src: const u8[:], start_ptr: i64) {
    rc.ptr = start_ptr;
    rc.range = 128;
    rc.help = 0;
    rc.overrun = 0;
    let _ = ape_rc_read_byte(rc, src);
    rc.buf = ape_rc_read_byte(rc, src);
    rc.low = rc.buf >> 1;
}

inline fn ape_rc_norm(rc: ApeRangeState&, src: const u8[:]) {
    if rc.range == 0 {
        rc.range = 1;
    }
    while rc.range <= APE_RANGE_BOT {
        let b: u32 = ape_rc_read_byte(rc, src);
        rc.buf = ((rc.buf << 8) & 0xFFFF) | b;
        rc.low = (rc.low << 8) | ((rc.buf >> 1) & 0xFF);
        rc.range = rc.range << 8;
    }
}

inline fn ape_rc_get_freq(rc: ApeRangeState&, src: const u8[:], tot_f: u32) -> u32 {
    ape_rc_norm(rc, src);
    if tot_f == 0 {
        return 0;
    }
    rc.help = rc.range / tot_f;
    if rc.help == 0 {
        return 0;
    }
    return rc.low / rc.help;
}

inline fn ape_rc_update(rc: ApeRangeState&, sy_f: u32, lt_f: u32) {
    rc.low = rc.low - rc.help * lt_f;
    rc.range = rc.help * sy_f;
    if rc.range == 0 {
        rc.range = 1;
    }
}

inline fn ape_rc_decode_bits(rc: ApeRangeState&, src: const u8[:], n: i64) -> u32 {
    ape_rc_norm(rc, src);
    rc.range = rc.range >> (n as! u32);
    if rc.range == 0 {
        rc.range = 1;
    }
    let r = rc.low / rc.range;
    rc.low = rc.low - r * rc.range;
    return r;
}

inline fn ape_rc_decode_sym(rc: ApeRangeState&, src: const u8[:], counts: const u32[:]) -> u32 {
    guard counts.len >= 65 else { return 0; }
    let cf = ape_rc_get_freq(rc, src, 65536);
    var lo: i64 = if counts[32] <= cf { 32 } else { 0 };
    if counts[lo + 16] <= cf { lo += 16; }
    guard lo >= 0 && lo <= 48 else { return 0; }
    if counts[lo + 8] <= cf { lo += 8; }
    guard lo >= 0 && lo <= 56 else { return 0; }
    if counts[lo + 4] <= cf { lo += 4; }
    guard lo >= 0 && lo <= 60 else { return 0; }
    if counts[lo + 2] <= cf { lo += 2; }
    guard lo >= 0 && lo <= 62 else { return 0; }
    if counts[lo + 1] <= cf { lo += 1; }
    guard lo >= 0 && lo < 64 else { return 0; }
    let lt = counts[lo];
    let sy = counts[lo + 1] - lt;
    ape_rc_update(rc, sy, lt);
    return lo as! u32;
}

fn ape_rc_decode_value(rc: ApeRangeState&, rice: ApeRiceState&, src: const u8[:], ver: u16) -> i32 {
    var res: u32 = 0;
    if ver >= APE_NEW_RANGE_VERSION {
        let piv_raw: u32 = rice.ksum >> 5;
        let pivot:   u32 = if piv_raw > 1 { piv_raw } else { 1 };
        var ov: u32 = ape_rc_decode_sym(rc, src, APE_COUNTS_3990[..]);
        if ov == 63 {
            let hi = ape_rc_decode_bits(rc, src, 16);
            let lo = ape_rc_decode_bits(rc, src, 16);
            ov = (hi << 16) | lo;
        }
        var b: u32 = 0;
        if pivot < 65536 {
            b = ape_rc_get_freq(rc, src, pivot);
            ape_rc_update(rc, 1, b);
        } else {
            var p:     u32 = pivot;
            var lbits: i64 = 0;
            while p >= 65536 {
                p = p >> 1;
                lbits += 1;
            }
            let hb = ape_rc_get_freq(rc, src, p + 1);
            ape_rc_update(rc, 1, hb);
            b = (hb << (lbits as! u32)) + ape_rc_decode_bits(rc, src, lbits);
        }
        res = ov * pivot + b;
        rice.ksum = rice.ksum + ((res >> 1) + (res & 1)) - ((rice.ksum + 16) >> 5);
    } else {
        let k: i32 = rice.k;
        var ov: u32 = ape_rc_decode_sym(rc, src, APE_COUNTS_3970[..]);
        if ov == 63 {
            let hi = ape_rc_decode_bits(rc, src, 16);
            let lo = ape_rc_decode_bits(rc, src, 16);
            ov = (hi << 16) | lo;
        }
        let tmpk: i64 = if k > 1 { k - 1 } else { 0 };
        var x: u32 = 0;
        if tmpk > 16 {
            let lo16 = ape_rc_decode_bits(rc, src, 16);
            let hi_rem = ape_rc_decode_bits(rc, src, tmpk - 16);
            x = lo16 | (hi_rem << 16);
        } else if tmpk > 0 {
            x = ape_rc_decode_bits(rc, src, tmpk);
        }
        res = (ov << (tmpk as! u32)) + x;
        rice.ksum = rice.ksum + ((res >> 1) + (res & 1)) - ((rice.ksum + 16) >> 5);
        let ksum64: u64 = rice.ksum;
        if rice.k > 0 && ksum64 < ((1 as u64) << ((rice.k + 4) as! u64)) {
            rice.k -= 1;
        } else if rice.k < 31 && ksum64 >= ((1 as u64) << ((rice.k + 5) as! u64)) {
            rice.k += 1;
        }
    }
    if (res & 1) != 0 {
        return ((res >> 1) + 1) as! i32;
    }
    let mag: u32 = res >> 1;
    return (0 - mag) as! i32;
}

fn ape_nn_apply(
    w:        i32[:],
    delay:    i32[:],
    delta:    i32[:],
    pos:      i64&,
    avg:      i32&,
    order:    i64,
    fracbits: i64,
    ver:      u16,
    x:        i32,
) -> i32 {
    guard order >= 16 && w.len >= order && delay.len >= order * 2 && delta.len >= order * 2 else {
        return x;
    }
    var p: i64 = pos;
    guard p >= 0 && p <= order else { return x; }
    if p == order {
        let d_dst = delay[0..order];
        let d_src = delay[order..order * 2];
        let dl_dst = delta[0..order];
        let dl_src = delta[order..order * 2];
        for i in order {
            d_dst[i] = d_src[i];
            dl_dst[i] = dl_src[i];
        }
        p = 0;
    }
    let tail: i64 = p + order;
    guard p >= 0 && p < order && tail >= 8 && tail < delay.len && tail < delta.len else {
        return x;
    }
    let w_win = w[0..order];
    let d_win = delay[p..tail];
    let dl_win = delta[p..tail];
    var dot: i64 = 0;
    if x != 0 {
        let s: i64 = if x > 0 { 1 } else { -1 };
        for i in order {
            let wi = w_win[i];
            dot += (d_win[i] as i64) * wi;
            w_win[i] = ape_wrap_i32(wi + s * dl_win[i]);
        }
    } else {
        for i in order {
            dot += (d_win[i] as i64) * w_win[i];
        }
    }
    let half: i64 = (1 as i64) << (fracbits - 1);
    let res:  i32 = ape_wrap_i32((x as i64) + (ape_wrap_i32(dot + half) >> fracbits));
    delay[tail] = ape_sclip16(res);
    if ver >= APE_NEW_FMT_VERSION {
        let res64: i64 = res;
        let ab:    i64 = if res64 < 0 { -res64 } else { res64 };
        let avg64: i64 = avg;
        var d: i32 = 0;
        if res != 0 {
            let mag: i32 = if ab > avg64 * 3 {
                32
            } else if ab > (avg64 * 4) / 3 {
                16
            } else {
                8
            };
            d = ape_sgn(res) * mag;
        }
        avg = ape_wrap_i32(avg64 + ape_cdiv(ab - avg64, 16));
        delta[tail] = d;
        delta[tail - 1] = delta[tail - 1] >> 1;
        delta[tail - 2] = delta[tail - 2] >> 1;
        delta[tail - 8] = delta[tail - 8] >> 1;
    } else {
        delta[tail] = ape_sgn(res) * 4;
        delta[tail - 4] = delta[tail - 4] >> 1;
        delta[tail - 8] = delta[tail - 8] >> 1;
    }
    pos = p + 1;
    return res;
}

fn ape_pred_reset(p: ApePredState&) {
    p = ApePredState { .. };
}

inline fn ape_pred_step_mono(p: ApePredState&, v0: i32) -> i32 {
    let pred_a: i64 = (p.o_a[0] as i64) * p.c_aa[0]
                    + (p.o_a[1] as i64) * p.c_aa[1]
                    + (p.o_a[2] as i64) * p.c_aa[2]
                    + (p.o_a[3] as i64) * p.c_aa[3];
    let cur_a: i32 = ape_wrap_i32((v0 as i64) + (ape_wrap_i32(pred_a) >> 10));
    if v0 != 0 {
        let s: i32 = if v0 > 0 { 1 } else { -1 };
        for k in 4 {
            p.c_aa[k] = ape_wrap_i32(p.c_aa[k] + (s as i64) * ape_sgn(p.o_a[k]));
        }
    }
    p.o_a[3] = p.o_a[2];
    p.o_a[2] = p.o_a[1];
    p.o_a[1] = ape_wrap_i32((cur_a as i64) - p.o_a[0]);
    p.o_a[0] = cur_a;
    p.f_a = ape_wrap_i32(cur_a + (((p.f_a as i64) * 31) >> 5));
    return p.f_a;
}

inline fn ape_pred_step_stereo(p: ApePredState&, v0: i32, v1: i32, out_left: i32&, out_right: i32&) {
    let pa_o: i64 = (p.o_a[0] as i64) * p.c_aa[0]
                  + (p.o_a[1] as i64) * p.c_aa[1]
                  + (p.o_a[2] as i64) * p.c_aa[2]
                  + (p.o_a[3] as i64) * p.c_aa[3];
    let pa_x: i64 = (p.x_a[0] as i64) * p.c_ba[0]
                  + (p.x_a[1] as i64) * p.c_ba[1]
                  + (p.x_a[2] as i64) * p.c_ba[2]
                  + (p.x_a[3] as i64) * p.c_ba[3]
                  + (p.x_a[4] as i64) * p.c_ba[4];
    let pa_sum: i32 = ape_wrap_i32((ape_wrap_i32(pa_o) as i64) + (ape_wrap_i32(pa_x) >> 1));
    let cur_a:  i32 = ape_wrap_i32((v0 as i64) + (pa_sum >> 10));
    if v0 != 0 {
        let s: i32 = if v0 > 0 { 1 } else { -1 };
        for k in 4 {
            p.c_aa[k] = ape_wrap_i32(p.c_aa[k] + (s as i64) * ape_sgn(p.o_a[k]));
        }
        for k in 5 {
            p.c_ba[k] = ape_wrap_i32(p.c_ba[k] + (s as i64) * ape_sgn(p.x_a[k]));
        }
    }
    p.o_a[3] = p.o_a[2];
    p.o_a[2] = p.o_a[1];
    p.o_a[1] = ape_wrap_i32((cur_a as i64) - p.o_a[0]);
    p.o_a[0] = cur_a;
    p.f_a = ape_wrap_i32(cur_a + (((p.f_a as i64) * 31) >> 5));

    p.x_b[4] = p.x_b[3];
    p.x_b[3] = p.x_b[2];
    p.x_b[2] = p.x_b[1];
    p.x_b[1] = ape_wrap_i32((cur_a as i64) - p.l_a);
    p.x_b[0] = cur_a;
    p.l_a = cur_a;

    let pb_o: i64 = (p.o_b[0] as i64) * p.c_ab[0]
                  + (p.o_b[1] as i64) * p.c_ab[1]
                  + (p.o_b[2] as i64) * p.c_ab[2]
                  + (p.o_b[3] as i64) * p.c_ab[3];
    let pb_x: i64 = (p.x_b[0] as i64) * p.c_bb[0]
                  + (p.x_b[1] as i64) * p.c_bb[1]
                  + (p.x_b[2] as i64) * p.c_bb[2]
                  + (p.x_b[3] as i64) * p.c_bb[3]
                  + (p.x_b[4] as i64) * p.c_bb[4];
    let pb_sum: i32 = ape_wrap_i32((ape_wrap_i32(pb_o) as i64) + (ape_wrap_i32(pb_x) >> 1));
    let cur_b:  i32 = ape_wrap_i32((v1 as i64) + (pb_sum >> 10));
    if v1 != 0 {
        let s: i32 = if v1 > 0 { 1 } else { -1 };
        for k in 4 {
            p.c_ab[k] = ape_wrap_i32(p.c_ab[k] + (s as i64) * ape_sgn(p.o_b[k]));
        }
        for k in 5 {
            p.c_bb[k] = ape_wrap_i32(p.c_bb[k] + (s as i64) * ape_sgn(p.x_b[k]));
        }
    }
    p.o_b[3] = p.o_b[2];
    p.o_b[2] = p.o_b[1];
    p.o_b[1] = ape_wrap_i32((cur_b as i64) - p.o_b[0]);
    p.o_b[0] = cur_b;
    p.f_b = ape_wrap_i32(cur_b + (((p.f_b as i64) * 31) >> 5));

    p.x_a[4] = p.x_a[3];
    p.x_a[3] = p.x_a[2];
    p.x_a[2] = p.x_a[1];
    p.x_a[1] = ape_wrap_i32((cur_b as i64) - p.l_b);
    p.x_a[0] = cur_b;
    p.l_b = cur_b;

    let left:  i32 = ape_wrap_i32(p.f_b - ape_cdiv(p.f_a, 2));
    let right: i32 = ape_wrap_i32((left as i64) + p.f_a);
    out_left = left;
    out_right = right;
}

fn ape_nn_channel(dec: ApeDecoder&, ch_idx: i64, x_in: i32) -> i32 {
    guard ch_idx == 0 || ch_idx == 1 else { return x_in; }
    let comp_idx = ape_comp_index(dec.header.compression_level);
    guard comp_idx >= 0 && comp_idx < 5 else { return x_in; }
    let stages: i64 = APE_NN_STAGES[comp_idx];
    if stages == 0 {
        return x_in;
    }
    guard stages >= 1 && stages <= 3 else { return x_in; }
    let ch_w_base:   i64    = ch_idx * 1600;
    let ch_h_base:   i64    = ch_idx * 3200;
    let stage_w_off: i64[3] = [0, 64, 320];
    let stage_h_off: i64[3] = [0, 128, 640];
    var v: i32 = x_in;
    for st in stages {
        let ord: i64 = APE_NN_ORDERS[comp_idx * 3 + st];
        let fb:  i64 = APE_NN_FRACBITS[comp_idx * 3 + st];
        let w_s: i64 = ch_w_base + stage_w_off[st];
        let h_s: i64 = ch_h_base + stage_h_off[st];
        guard w_s + ord <= 3200 && h_s + ord * 2 <= 6400 else { break; }
        if ch_idx == 0 {
            v = ape_nn_apply(
                dec.nn_w[w_s..w_s + ord],
                dec.nn_delay[h_s..h_s + ord * 2],
                dec.nn_delta[h_s..h_s + ord * 2],
                dec.nn_pos0[st],
                dec.nn_avg0[st],
                ord,
                fb,
                dec.header.version,
                v,
            );
        } else {
            v = ape_nn_apply(
                dec.nn_w[w_s..w_s + ord],
                dec.nn_delay[h_s..h_s + ord * 2],
                dec.nn_delta[h_s..h_s + ord * 2],
                dec.nn_pos1[st],
                dec.nn_avg1[st],
                ord,
                fb,
                dec.header.version,
                v,
            );
        }
    }
    return v;
}

fn ape_clear_frame_dsp(dec: ApeDecoder&) {
    dec.rice0 = ApeRiceState { .. };
    dec.rice1 = ApeRiceState { .. };
    ape_pred_reset(dec.pred);
    for i in 3 {
        dec.nn_pos0[i] = 0;
        dec.nn_pos1[i] = 0;
        dec.nn_avg0[i] = 0;
        dec.nn_avg1[i] = 0;
    }
    let comp_idx = ape_comp_index(dec.header.compression_level);
    let stages:      i64 = if comp_idx >= 0 && comp_idx < 5 { APE_NN_STAGES[comp_idx] } else { 3 };
    let clear_w_len: i64 = if stages == 0 { 0 } else if stages == 1 { 64 } else if stages == 2 { 320 } else { 1600 };
    let clear_h_len: i64 = clear_w_len * 2;
    for i in clear_w_len {
        dec.nn_w[i] = 0;
        dec.nn_w[1600 + i] = 0;
    }
    for i in clear_h_len {
        dec.nn_delay[i] = 0;
        dec.nn_delay[3200 + i] = 0;
        dec.nn_delta[i] = 0;
        dec.nn_delta[3200 + i] = 0;
    }
}

// Clears frame-level DSP, range decoder, and seek positioning for a seek jump.
fn flush_for_seek(dec: ApeDecoder&) {
    ape_clear_frame_dsp(dec);
    dec.rc = ApeRangeState { .. };
    dec.in_frame = false;
    dec.frame_blocks_total = 0;
    dec.frame_blocks_done = 0;
    dec.frame_flags = 0;
    dec.frame_expected_crc = 0;
    dec.frame_crc_state = 0xFFFFFFFF;
    dec.frame_end_rel = -1;
    dec.frame_aligned_file_off = 0;
}

// Flushes streaming state back to frame 0 while retaining parsed container metadata.
fn flush(dec: ApeDecoder&) {
    dec.flush_for_seek();
    dec.stream_pos = 0;
    dec.cur_ape_frame = 0;
}

// Resets all decoder state including parsed container metadata.
fn reset(dec: ApeDecoder&) {
    dec.header = ApeHeader { .. };
    dec.initialized = false;
    dec.seektable_cached = 0;
    dec.flush();
}

// Converts the parsed `ApeDecoder` header into `AudioStreamInfo`.
fn to_audio_info(dec: const ApeDecoder&) -> AudioStreamInfo {
    guard dec.initialized else {
        return AudioStreamInfo { .. };
    }
    return AudioStreamInfo {
        format:          AudioFormat.Unknown,
        sample_rate:     dec.header.sample_rate,
        channels:        dec.header.channels,
        bits_per_sample: dec.header.bits_per_sample,
        total_frames:    dec.header.total_samples,
    };
}

fn ape_parse_header(src: const u8[:]) -> ApeHeader, CodecError {
    guard src.len >= 6 else { return ApeHeader { .. }, CodecError.NeedMoreInput; }
    guard src[0] == APE_MAGIC_0 && src[1] == APE_MAGIC_1 && src[2] == APE_MAGIC_2 && src[3] == APE_MAGIC_3 else {
        return ApeHeader { .. }, CodecError.InvalidMagic;
    }
    let ver = codec_read_le_u16(src, 4);
    guard ver >= APE_MIN_VERSION && ver <= APE_MAX_VERSION else {
        return ApeHeader { .. }, CodecError.UnsupportedFormat;
    }

    var hdr = ApeHeader { version: ver };
    if ver >= APE_NEW_FMT_VERSION {
        guard src.len >= 12 else { return ApeHeader { .. }, CodecError.NeedMoreInput; }
        let desc_bytes = codec_read_le_u32(src, 8);
        guard desc_bytes >= APE_DESC_MIN_BYTES && desc_bytes <= 0x100000 else {
            return ApeHeader { .. }, CodecError.InvalidHeader;
        }
        guard src.len >= desc_bytes else { return ApeHeader { .. }, CodecError.NeedMoreInput; }

        let hdr_bytes = codec_read_le_u32(src, 12);
        let seek_bytes = codec_read_le_u32(src, 16);
        let wav_hdr_bytes = codec_read_le_u32(src, 20);
        let audio_lo = codec_read_le_u32(src, 24);
        let audio_hi = codec_read_le_u32(src, 28);
        let _term_bytes = codec_read_le_u32(src, 32);

        guard hdr_bytes >= APE_NEW_HDR_MIN_BYTES && hdr_bytes <= 0x100000 else {
            return ApeHeader { .. }, CodecError.InvalidHeader;
        }
        let hdr_off: i64 = desc_bytes;
        guard hdr_off + hdr_bytes <= src.len else {
            return ApeHeader { .. }, CodecError.NeedMoreInput;
        }

        hdr.compression_level = codec_read_le_u16(src, hdr_off);
        hdr.format_flags = codec_read_le_u16(src, hdr_off + 2);
        hdr.blocks_per_frame = codec_read_le_u32(src, hdr_off + 4);
        hdr.final_frame_blocks = codec_read_le_u32(src, hdr_off + 8);
        hdr.total_ape_frames = codec_read_le_u32(src, hdr_off + 12);
        let bps_u16 = codec_read_le_u16(src, hdr_off + 16);
        let ch_u16 = codec_read_le_u16(src, hdr_off + 18);
        hdr.sample_rate = codec_read_le_u32(src, hdr_off + 20);
        guard bps_u16 <= 255 && ch_u16 <= 255 else {
            return ApeHeader { .. }, CodecError.InvalidHeader;
        }
        hdr.bits_per_sample = bps_u16 as! u8;
        hdr.channels = ch_u16 as! u8;

        guard (seek_bytes % 4) == 0 else { return ApeHeader { .. }, CodecError.InvalidHeader; }
        hdr.seektable_off = hdr_off + hdr_bytes;
        hdr.seektable_len = seek_bytes / 4;
        guard hdr.seektable_off + seek_bytes <= src.len else {
            return ApeHeader { .. }, CodecError.NeedMoreInput;
        }
        guard hdr.seektable_len >= hdr.total_ape_frames else {
            return ApeHeader { .. }, CodecError.InvalidHeader;
        }
        let min_audio_off:     i64 = hdr.seektable_off + seek_bytes;
        let default_audio_off: i64 = min_audio_off + wav_hdr_bytes;
        let s0:                i64 = if hdr.seektable_len > 0 { codec_read_le_u32(src, hdr.seektable_off) } else { default_audio_off };
        guard s0 >= min_audio_off else { return ApeHeader { .. }, CodecError.InvalidHeader; }
        hdr.audio_data_off = s0;
        hdr.audio_data_bytes = ((audio_hi as u64) << 32) | audio_lo;
        guard hdr.audio_data_bytes <= 0x7FFFFFFFFFFFFFFF - (s0 as u64) else {
            return ApeHeader { .. }, CodecError.InvalidHeader;
        }
    } else {
        guard src.len >= APE_OLD_HDR_BYTES else { return ApeHeader { .. }, CodecError.NeedMoreInput; }
        hdr.compression_level = codec_read_le_u16(src, 6);
        hdr.format_flags = codec_read_le_u16(src, 8);
        let ch_u16 = codec_read_le_u16(src, 10);
        hdr.sample_rate = codec_read_le_u32(src, 12);
        let wav_hdr_bytes = codec_read_le_u32(src, 16);
        let _term_bytes = codec_read_le_u32(src, 20);
        hdr.total_ape_frames = codec_read_le_u32(src, 24);
        hdr.final_frame_blocks = codec_read_le_u32(src, 28);
        hdr.blocks_per_frame = 294912;

        guard ch_u16 <= 255 else { return ApeHeader { .. }, CodecError.UnsupportedChannelLayout; }
        hdr.channels = ch_u16 as! u8;
        let has8 = (hdr.format_flags & APE_FLAG_8_BIT) != 0;
        let has24 = (hdr.format_flags & APE_FLAG_24_BIT) != 0;
        guard !(has8 && has24) else { return ApeHeader { .. }, CodecError.UnsupportedBitDepth; }
        hdr.bits_per_sample = if has8 { 8 } else if has24 { 24 } else { 16 };

        var cur: i64 = APE_OLD_HDR_BYTES;
        if (hdr.format_flags & APE_FLAG_HAS_PEAK_LEVEL) != 0 {
            guard cur + 4 <= src.len else { return ApeHeader { .. }, CodecError.NeedMoreInput; }
            cur += 4;
        }
        var seek_len: i64 = hdr.total_ape_frames;
        if (hdr.format_flags & APE_FLAG_HAS_SEEK_ELEMENTS) != 0 {
            guard cur + 4 <= src.len else { return ApeHeader { .. }, CodecError.NeedMoreInput; }
            seek_len = codec_read_le_u32(src, cur);
            cur += 4;
        }
        guard seek_len >= hdr.total_ape_frames else {
            return ApeHeader { .. }, CodecError.InvalidHeader;
        }
        hdr.seektable_off = cur;
        hdr.seektable_len = seek_len;
        let min_audio_off: i64 = cur + seek_len * 4;
        guard min_audio_off <= src.len else { return ApeHeader { .. }, CodecError.NeedMoreInput; }
        let s0: i64 = if seek_len > 0 { codec_read_le_u32(src, cur) } else { min_audio_off + wav_hdr_bytes };
        guard s0 >= min_audio_off else { return ApeHeader { .. }, CodecError.InvalidHeader; }
        hdr.audio_data_off = s0;
        hdr.audio_data_bytes = 0;
    }

    guard ape_comp_index(hdr.compression_level) >= 0 else {
        return ApeHeader { .. }, CodecError.UnsupportedFormat;
    }
    guard hdr.channels == 1 || hdr.channels == 2 else {
        return ApeHeader { .. }, CodecError.UnsupportedChannelLayout;
    }
    guard hdr.bits_per_sample == 8 || hdr.bits_per_sample == 16 || hdr.bits_per_sample == 24 else {
        return ApeHeader { .. }, CodecError.UnsupportedBitDepth;
    }
    guard hdr.sample_rate > 0 && hdr.sample_rate <= 384000 else {
        return ApeHeader { .. }, CodecError.UnsupportedSampleRate;
    }
    guard hdr.total_ape_frames > 0 else {
        return ApeHeader { .. }, CodecError.InvalidHeader;
    }
    guard hdr.blocks_per_frame > 0 && hdr.blocks_per_frame <= APE_MAX_BLOCKS_FRAME else {
        return ApeHeader { .. }, CodecError.UnsupportedBlockSize;
    }
    guard hdr.final_frame_blocks > 0 && hdr.final_frame_blocks <= hdr.blocks_per_frame else {
        return ApeHeader { .. }, CodecError.InvalidHeader;
    }

    var prev_off: u32 = 0;
    for i in hdr.total_ape_frames as i64 {
        let entry = codec_read_le_u32(src, hdr.seektable_off + i * 4);
        guard entry >= hdr.audio_data_off && (i == 0 || entry >= prev_off) else {
            return ApeHeader { .. }, CodecError.InvalidHeader;
        }
        prev_off = entry;
    }

    hdr.total_samples = ((hdr.total_ape_frames - 1) as u64) * hdr.blocks_per_frame
                      + hdr.final_frame_blocks;
    return hdr, CodecError.None;
}

// Initializes an existing `ApeDecoder` in-place from a Monkey's Audio (`MAC `) stream prefix.
fn init(dec: ApeDecoder&, src: const u8[:]) -> CodecError {
    let hdr, err = ape_parse_header(src);
    guard err.ok() else {
        return err;
    }
    dec.reset();
    dec.header = hdr;
    dec.initialized = true;
    let n_cache: i64 = if hdr.total_ape_frames < APE_MAX_SEEK_CACHE {
        hdr.total_ape_frames
    } else {
        APE_MAX_SEEK_CACHE
    };
    guard hdr.seektable_off >= 0 && n_cache >= 0 && n_cache <= APE_MAX_SEEK_CACHE &&
        hdr.seektable_off + n_cache * 4 <= src.len else {
        return CodecError.InvalidHeader;
    }
    for i in n_cache {
        dec.seektable[i] = codec_read_le_u32(src, hdr.seektable_off + i * 4);
    }
    dec.seektable_cached = n_cache;
    return CodecError.None;
}

// Parses a Monkey's Audio (`MAC `) header + seektable and returns an initialized `ApeDecoder`.
//
// Example:
//   var dec, err = kometa_codec::ape_init(ape_bytes);
//   assert(err.ok());
fn ape_init(src: const u8[:]) -> ApeDecoder, CodecError {
    var dec = ApeDecoder { .. };
    let err = dec.init(src);
    guard err.ok() else {
        return ApeDecoder { .. }, err;
    }
    return dec, CodecError.None;
}

fn ape_frame_file_off(dec: const ApeDecoder&, src: const u8[:], frame_idx: u32) -> i64 {
    let idx: i64 = frame_idx;
    guard idx >= 0 && idx < dec.header.total_ape_frames && idx < dec.seektable_cached else {
        if idx < 0 || idx >= dec.header.total_ape_frames {
            return -1;
        }
        let off_in_file: i64 = dec.header.seektable_off + idx * 4;
        let off_in_src:  i64 = off_in_file - dec.stream_pos;
        guard off_in_src >= 0 && off_in_src + 4 <= src.len else {
            return -1;
        }
        return codec_read_le_u32(src, off_in_src);
    }
    return dec.seektable[idx];
}

fn ape_rc_read_be32(rc: ApeRangeState&, src: const u8[:]) -> u32, bool {
    let b0: u32 = ape_rc_read_byte(rc, src);
    let b1: u32 = ape_rc_read_byte(rc, src);
    let b2: u32 = ape_rc_read_byte(rc, src);
    let b3: u32 = ape_rc_read_byte(rc, src);
    if rc.overrun > 0 {
        return 0, false;
    }
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3, true;
}

inline fn ape_frame_is_pseudo(ch: u8, fflags: u32) -> bool {
    return ch == 2 && (fflags & APE_FRAMECODE_PSEUDO_STEREO) != 0;
}

inline fn ape_frame_is_silent(ch: u8, fflags: u32) -> bool {
    if ch == 1 || ape_frame_is_pseudo(ch, fflags) {
        return (fflags & APE_FRAMECODE_STEREO_SILENCE) != 0;
    }
    return (fflags & APE_FRAMECODE_STEREO_SILENCE) == APE_FRAMECODE_STEREO_SILENCE;
}

inline fn ape_emit_sample(bps: u8, s: i32, crc: u32&) -> f32 {
    let u: u32 = s as! u32;
    if bps == 8 {
        let u8_val:  u8  = ((u + 128) & 0xFF) as! u8;
        let signed8: i32 = (u8_val as i32) - 128;
        crc = ape_crc32_byte(crc, u8_val);
        return signed8 * APE_INV_I8;
    }
    if bps == 16 {
        let u16_val:  u16 = (u & 0xFFFF) as! u16;
        let signed16: i16 = u16_val as! i16;
        crc = ape_crc32_byte(crc, (u16_val & 0xFF) as! u8);
        crc = ape_crc32_byte(crc, ((u16_val >> 8) & 0xFF) as! u8);
        return signed16 * APE_INV_I16;
    }
    let u24: u32 = u & 0xFFFFFF;
    crc = ape_crc32_byte(crc, (u24 & 0xFF) as! u8);
    crc = ape_crc32_byte(crc, ((u24 >> 8) & 0xFF) as! u8);
    crc = ape_crc32_byte(crc, ((u24 >> 16) & 0xFF) as! u8);
    let signed24: i32 = if (u24 & 0x800000) != 0 { (u24 | 0xFF000000) as! i32 } else { u24 as! i32 };
    return signed24 * APE_INV_I24;
}

// Seeks to the APE frame containing `target_frame` (clamped to `total_samples`).
// Resets frame DSP state via `flush_for_seek`, positions `dec` at that APE frame,
// and returns `(aligned_byte_off, skip_frames_in_frame, err)`.
//
// Example:
//   let off, skip, err = dec.seek_to_frame(ape_bytes, 48000);
//   assert(err.ok());
fn seek_to_frame(dec: ApeDecoder&, src: const u8[:], target_frame: u64) -> i64, u64, CodecError {
    guard dec.initialized && dec.header.blocks_per_frame > 0 else {
        return 0, 0, CodecError.InvalidHeader;
    }
    var target = target_frame;
    if target > dec.header.total_samples {
        target = dec.header.total_samples;
    }
    if target == dec.header.total_samples {
        dec.flush_for_seek();
        dec.cur_ape_frame = dec.header.total_ape_frames;
        dec.stream_pos = src.len;
        return src.len, 0, CodecError.None;
    }
    let bpf:       u64 = dec.header.blocks_per_frame;
    let frame_u64: u64 = target / bpf;
    let skip_u64:  u64 = target % bpf;
    guard frame_u64 < dec.header.total_ape_frames else {
        return 0, 0, CodecError.InvalidHeader;
    }
    let frame_idx: u32 = frame_u64 as! u32;
    let file_off: i64 = if frame_idx < dec.seektable_cached {
        dec.seektable[frame_idx]
    } else {
        let st_off = dec.header.seektable_off + (frame_idx as i64) * 4;
        guard st_off + 4 <= src.len else {
            return 0, 0, CodecError.NeedMoreInput;
        }
        codec_read_le_u32(src, st_off)
    };
    guard file_off >= dec.header.audio_data_off else {
        return 0, 0, CodecError.NeedMoreInput;
    }
    let base_pos = dec.header.audio_data_off;
    let rel = file_off - base_pos;
    let aligned_off = base_pos + (rel - (rel & 3));
    guard aligned_off <= src.len else {
        return 0, 0, CodecError.NeedMoreInput;
    }
    dec.flush_for_seek();
    dec.cur_ape_frame = frame_idx;
    dec.stream_pos = aligned_off;
    return aligned_off, skip_u64, CodecError.None;
}

// Decodes up to `AUDIO_DECODE_CHUNK_MIN_F32` normalized `f32` samples from `src` into `out_pcm`.
// Streams huge APE frames incrementally, verifies per-frame IEEE CRC-32 (`zlib.crc32 >> 1`),
// and rolls back partial frame mutations on any error.
//
// Example:
//   var out: f32[AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; AUDIO_DECODE_CHUNK_MIN_F32];
//   let res = dec.decode_chunk(ape_bytes[pos..], out);
//   assert(res.err.ok());
fn decode_chunk(dec: ApeDecoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard dec.initialized else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    let ch: i64 = dec.header.channels;
    guard ch == 1 || ch == 2 else {
        return DecodeResult { err: CodecError.UnsupportedChannelLayout };
    }
    if dec.cur_ape_frame >= dec.header.total_ape_frames {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }
    guard out_pcm.len >= ch else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let saved_frame_idx = dec.cur_ape_frame;
    let saved_stream_pos = dec.stream_pos;
    var committed = false;
    defer if !committed {
        dec.flush_for_seek();
        dec.cur_ape_frame = saved_frame_idx;
        dec.stream_pos = saved_stream_pos;
    }

    let base_pos = dec.header.audio_data_off;
    if !dec.in_frame {
        let frame_file_off = ape_frame_file_off(dec, src, dec.cur_ape_frame);
        guard frame_file_off >= base_pos else {
            return DecodeResult { err: CodecError.NeedMoreInput };
        }
        let rel_to_base = frame_file_off - base_pos;
        let aligned_rel = rel_to_base - (rel_to_base & 3);
        let aligned_file_off = base_pos + aligned_rel;
        let frame_byte_skip = rel_to_base & 3;
        let src_off = aligned_file_off - dec.stream_pos;
        guard src_off >= 0 && src_off <= src.len else {
            return DecodeResult { err: CodecError.NeedMoreInput };
        }
        let frame_src = src[src_off..];

        var end_rel: i64 = -1;
        if dec.cur_ape_frame + 1 < dec.header.total_ape_frames {
            let next_file_off = ape_frame_file_off(dec, src, dec.cur_ape_frame + 1);
            guard next_file_off >= 0 else {
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
            guard next_file_off >= frame_file_off else {
                return DecodeResult { err: CodecError.InvalidHeader };
            }
            end_rel = next_file_off - aligned_file_off;
            let min_word_end: i64 = (end_rel + 3) - ((end_rel + 3) & 3);
            guard frame_src.len >= min_word_end else {
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
        } else if dec.header.audio_data_bytes > 0 {
            let audio_end: i64 = base_pos + (dec.header.audio_data_bytes as! i64);
            guard dec.stream_pos + src.len >= audio_end else {
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
            end_rel = audio_end - aligned_file_off;
        }

        ape_clear_frame_dsp(dec);
        dec.rc = ApeRangeState { ptr: frame_byte_skip };
        let crc_raw, crc_ok = ape_rc_read_be32(dec.rc, frame_src);
        guard crc_ok else {
            return DecodeResult { err: CodecError.NeedMoreInput };
        }
        var fflags: u32 = 0;
        if (crc_raw & 0x80000000) != 0 {
            let ff_val, ff_ok = ape_rc_read_be32(dec.rc, frame_src);
            guard ff_ok else {
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
            fflags = ff_val;
        }

        let silent = ape_frame_is_silent(dec.header.channels, fflags);
        if !silent {
            guard dec.rc.ptr + 2 <= frame_src.len else {
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
            ape_rc_init(dec.rc, frame_src, dec.rc.ptr);
            guard dec.rc.overrun == 0 else {
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
        }

        dec.frame_aligned_file_off = aligned_file_off;
        dec.frame_expected_crc = crc_raw & 0x7FFFFFFF;
        dec.frame_flags = fflags;
        dec.frame_crc_state = 0xFFFFFFFF;
        dec.frame_end_rel = end_rel;
        dec.frame_blocks_total = if dec.cur_ape_frame + 1 == dec.header.total_ape_frames {
            dec.header.final_frame_blocks
        } else {
            dec.header.blocks_per_frame
        };
        dec.frame_blocks_done = 0;
        dec.in_frame = true;
    }

    let src_off = dec.frame_aligned_file_off - dec.stream_pos;
    guard src_off >= 0 && src_off <= src.len else {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }
    let frame_src = src[src_off..];

    let cap_limit:      i64 = if out_pcm.len < APE_CHUNK_MAX_SAMPLES { out_pcm.len } else { APE_CHUNK_MAX_SAMPLES };
    let max_out_blocks: i64 = cap_limit / ch;
    let rem_blocks:     i64 = dec.frame_blocks_total - dec.frame_blocks_done;
    let n_blocks:       i64 = if rem_blocks < max_out_blocks { rem_blocks } else { max_out_blocks };
    guard n_blocks >= 0 && n_blocks * ch <= out_pcm.len else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let silent = ape_frame_is_silent(dec.header.channels, dec.frame_flags);
    let pseudo = ape_frame_is_pseudo(dec.header.channels, dec.frame_flags);
    let bps = dec.header.bits_per_sample;
    let ver = dec.header.version;
    let comp_idx = ape_comp_index(dec.header.compression_level);
    guard comp_idx >= 0 && comp_idx < 5 else {
        return DecodeResult { err: CodecError.UnsupportedFormat };
    }
    let stages: i64 = APE_NN_STAGES[comp_idx];

    if silent {
        if ch == 1 {
            let z = ape_emit_sample(bps, 0, dec.frame_crc_state);
            // Must feed CRC per block for checksum verification.
            if n_blocks > 0 {
                out_pcm[0] = z;
                for b in 1..n_blocks {
                    out_pcm[b] = ape_emit_sample(bps, 0, dec.frame_crc_state);
                }
            }
        } else {
            for b in n_blocks {
                out_pcm[b * 2] = ape_emit_sample(bps, 0, dec.frame_crc_state);
                out_pcm[b * 2 + 1] = ape_emit_sample(bps, 0, dec.frame_crc_state);
            }
        }
    } else if ch == 1 {
        let ord0: i64 = if stages == 1 { APE_NN_ORDERS[comp_idx * 3] } else { 0 };
        let fb0:  i64 = if stages == 1 { APE_NN_FRACBITS[comp_idx * 3] } else { 0 };
        for b in n_blocks {
            let r0 = ape_rc_decode_value(dec.rc, dec.rice0, frame_src, ver);
            let v0: i32 = if stages == 0 {
                r0
            } else if stages == 1 {
                ape_nn_apply(
                    dec.nn_w[0..ord0], dec.nn_delay[0..ord0 * 2], dec.nn_delta[0..ord0 * 2],
                    dec.nn_pos0[0], dec.nn_avg0[0], ord0, fb0, ver, r0,
                )
            } else {
                ape_nn_channel(dec, 0, r0)
            };
            let s0 = ape_pred_step_mono(dec.pred, v0);
            out_pcm[b] = ape_emit_sample(bps, s0, dec.frame_crc_state);
            if dec.rc.overrun > 8 {
                if dec.frame_end_rel >= 0 && frame_src.len >= dec.frame_end_rel {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
        }
    } else if pseudo {
        let ord0: i64 = if stages == 1 { APE_NN_ORDERS[comp_idx * 3] } else { 0 };
        let fb0:  i64 = if stages == 1 { APE_NN_FRACBITS[comp_idx * 3] } else { 0 };
        for b in n_blocks {
            let r0 = ape_rc_decode_value(dec.rc, dec.rice0, frame_src, ver);
            let v0: i32 = if stages == 0 {
                r0
            } else if stages == 1 {
                ape_nn_apply(
                    dec.nn_w[0..ord0], dec.nn_delay[0..ord0 * 2], dec.nn_delta[0..ord0 * 2],
                    dec.nn_pos0[0], dec.nn_avg0[0], ord0, fb0, ver, r0,
                )
            } else {
                ape_nn_channel(dec, 0, r0)
            };
            let s0 = ape_pred_step_mono(dec.pred, v0);
            out_pcm[b * 2] = ape_emit_sample(bps, s0, dec.frame_crc_state);
            out_pcm[b * 2 + 1] = ape_emit_sample(bps, s0, dec.frame_crc_state);
            if dec.rc.overrun > 8 {
                if dec.frame_end_rel >= 0 && frame_src.len >= dec.frame_end_rel {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
        }
    } else if stages == 1 {
        let ord0: i64 = APE_NN_ORDERS[comp_idx * 3];
        let fb0:  i64 = APE_NN_FRACBITS[comp_idx * 3];
        let w0 = dec.nn_w[0..ord0];
        let d0 = dec.nn_delay[0..ord0 * 2];
        let dl0 = dec.nn_delta[0..ord0 * 2];
        let w1 = dec.nn_w[1600..1600 + ord0];
        let d1 = dec.nn_delay[3200..3200 + ord0 * 2];
        let dl1 = dec.nn_delta[3200..3200 + ord0 * 2];
        for b in n_blocks {
            let r0 = ape_rc_decode_value(dec.rc, dec.rice0, frame_src, ver);
            let r1 = ape_rc_decode_value(dec.rc, dec.rice1, frame_src, ver);
            let v0 = ape_nn_apply(w0, d0, dl0, dec.nn_pos0[0], dec.nn_avg0[0], ord0, fb0, ver, r0);
            let v1 = ape_nn_apply(w1, d1, dl1, dec.nn_pos1[0], dec.nn_avg1[0], ord0, fb0, ver, r1);
            var left:  i32 = 0;
            var right: i32 = 0;
            ape_pred_step_stereo(dec.pred, v0, v1, left, right);
            out_pcm[b * 2] = ape_emit_sample(bps, left, dec.frame_crc_state);
            out_pcm[b * 2 + 1] = ape_emit_sample(bps, right, dec.frame_crc_state);
            if dec.rc.overrun > 8 {
                if dec.frame_end_rel >= 0 && frame_src.len >= dec.frame_end_rel {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
        }
    } else {
        for b in n_blocks {
            let r0 = ape_rc_decode_value(dec.rc, dec.rice0, frame_src, ver);
            let r1 = ape_rc_decode_value(dec.rc, dec.rice1, frame_src, ver);
            let v0: i32 = if stages == 0 { r0 } else { ape_nn_channel(dec, 0, r0) };
            let v1: i32 = if stages == 0 { r1 } else { ape_nn_channel(dec, 1, r1) };
            var left:  i32 = 0;
            var right: i32 = 0;
            ape_pred_step_stereo(dec.pred, v0, v1, left, right);
            out_pcm[b * 2] = ape_emit_sample(bps, left, dec.frame_crc_state);
            out_pcm[b * 2 + 1] = ape_emit_sample(bps, right, dec.frame_crc_state);
            if dec.rc.overrun > 8 {
                if dec.frame_end_rel >= 0 && frame_src.len >= dec.frame_end_rel {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
        }
    }

    dec.frame_blocks_done += n_blocks as! u32;
    if dec.frame_blocks_done < dec.frame_blocks_total {
        committed = true;
        return DecodeResult {
            bytes_consumed: 0,
            frames_written: n_blocks,
            err:            CodecError.None,
        };
    }

    let computed_crc: u32 = (dec.frame_crc_state ^ 0xFFFFFFFF) >> 1;
    if !silent && dec.rc.overrun > 0 {
        if dec.rc.overrun > 4 || computed_crc != dec.frame_expected_crc {
            if dec.frame_end_rel >= 0 && frame_src.len >= dec.frame_end_rel {
                return DecodeResult { err: CodecError.CorruptedBitstream };
            }
            return DecodeResult { err: CodecError.NeedMoreInput };
        }
    }
    guard computed_crc == dec.frame_expected_crc else {
        return DecodeResult { err: CodecError.ChecksumMismatch };
    }

    dec.cur_ape_frame += 1;
    dec.in_frame = false;

    var next_aligned: i64 = dec.stream_pos + src.len;
    if dec.cur_ape_frame < dec.header.total_ape_frames {
        let next_file_off = ape_frame_file_off(dec, src, dec.cur_ape_frame);
        guard next_file_off >= base_pos else {
            return DecodeResult { err: CodecError.InvalidHeader };
        }
        let rel_n = next_file_off - base_pos;
        next_aligned = base_pos + (rel_n - (rel_n & 3));
    } else if dec.header.audio_data_bytes > 0 {
        let end_off = base_pos + (dec.header.audio_data_bytes as! i64);
        if end_off < next_aligned {
            next_aligned = end_off;
        }
    } else {
        let approx_end = dec.frame_aligned_file_off + ((dec.rc.ptr + 3) - ((dec.rc.ptr + 3) & 3));
        if approx_end < next_aligned {
            next_aligned = approx_end;
        }
    }

    var consumed: i64 = next_aligned - dec.stream_pos;
    if consumed < 0 { consumed = 0; }
    if consumed > src.len { consumed = src.len; }
    dec.stream_pos += consumed;
    committed = true;
    return DecodeResult {
        bytes_consumed: consumed,
        frames_written: n_blocks,
        err:            CodecError.None,
    };
}

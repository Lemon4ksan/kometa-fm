// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation Apple Lossless (ALAC) decoder (1..8 ch, 16/20/24/32-bit).
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero C shims, zero libm.
namespace kometa_codec;

import std;
import .types;
import .bitreader;

const ALAC_MAX_CHANNELS:      i64 = 8;
const ALAC_MAX_FRAME_SAMPLES: i64 = 8192;
const ALAC_MAX_CHUNK_F32:     i64 = 34560; // matches AUDIO_DECODE_CHUNK_MIN_F32
const ALAC_MAX_LPC_ORDER:     i64 = 31;
const ALAC_MAGIC_COOKIE_LEN:  i64 = 24;
const ALAC_MAX_SAMPLE_RATE:   u32 = 768000;
const ALAC_DOWNMIX_INV_SQRT2: f32 = 0.70710678;

const ALAC_INV_I16:     f32 = 1.0 / 32768.0;
const ALAC_INV_I20:     f32 = 1.0 / 524288.0;
const ALAC_INV_I24:     f32 = 1.0 / 8388608.0;
const ALAC_INV_I32_F64: f64 = 1.0 / 2147483648.0;

// Syntax element tags (ISO/IEC 14496-3 / Apple ALAC bitstream).
const ALAC_TAG_SCE: u32 = 0;
const ALAC_TAG_CPE: u32 = 1;
const ALAC_TAG_CCE: u32 = 2;
const ALAC_TAG_LFE: u32 = 3;
const ALAC_TAG_DSE: u32 = 4;
const ALAC_TAG_PCE: u32 = 5;
const ALAC_TAG_FIL: u32 = 6;
const ALAC_TAG_END: u32 = 7;

// Golomb-Rice adaptive history constants (`ag_dec.c`).
const ALAC_AG_QBSHIFT:        u32 = 9;
const ALAC_AG_BITOFF:         i32 = 24;
const ALAC_AG_MOFF:           u32 = 16;
const ALAC_AG_MDENSHIFT:      u32 = 6;
const ALAC_AG_MAX_PREFIX:     i32 = 9;
const ALAC_AG_MAX_RUN_BITS:   i32 = 16;
const ALAC_AG_MAX_RUN_ESCAPE: u64 = 0xFFFF;
const ALAC_AG_MAX_MEAN_CLAMP: u64 = 0xFFFF;

// ALAC bitstream channel index -> SMPTE output channel index (`(channels - 1) * 8 + alac_ch`).
const ALAC_CHANNEL_MAP: u8[64] = [
    0, 0, 0, 0, 0, 0, 0, 0, // 1 ch: [C]
    0, 1, 0, 0, 0, 0, 0, 0, // 2 ch: [L, R]
    2, 0, 1, 0, 0, 0, 0, 0, // 3 ch: [C, L, R] -> [FL, FR, FC]
    2, 0, 1, 3, 0, 0, 0, 0, // 4 ch: [C, L, R, Cs] -> [FL, FR, FC, BC]
    2, 0, 1, 3, 4, 0, 0, 0, // 5 ch: [C, L, R, Ls, Rs] -> [FL, FR, FC, BL, BR]
    2, 0, 1, 4, 5, 3, 0, 0, // 6 ch: [C, L, R, Ls, Rs, LFE] -> [FL, FR, FC, LFE, BL, BR]
    2, 0, 1, 4, 5, 6, 3, 0, // 7 ch: [C, L, R, Ls, Rs, Cs, LFE] -> [FL, FR, FC, LFE, BL, BR, BC]
    2, 6, 7, 0, 1, 4, 5, 3, // 8 ch: [C, Lc, Rc, L, R, Ls, Rs, LFE] -> [FL, FR, FC, LFE, BL, BR, FLC, FRC]
];

// Parsed 24-byte `ALACSpecificConfig` magic cookie parameters.
struct AlacConfig {
    frame_length:       u32 = 0,
    compatible_version: u8  = 0,
    bit_depth:          u8  = 0,
    pb:                 u8  = 40,
    mb:                 u8  = 10,
    kb:                 u8  = 14,
    num_channels:       u8  = 0,
    max_run:            u16 = 0,
    max_frame_bytes:    u32 = 0,
    avg_bit_rate:       u32 = 0,
    sample_rate:        u32 = 0,
}

// Zero-allocation Apple Lossless (ALAC) decoder (1..8 ch, 16/20/24/32-bit PCM -> f32).
// Declare locally or embed inside `AudioDecoder` and pass by `AlacDecoder&`.
struct AlacDecoder {
    config:         AlacConfig                  = AlacConfig { .. },
    raw_channels:   u8                          = 0,
    channels:       u8                          = 0,
    downmix_stereo: bool                        = false,
    initialized:    bool                        = false,
    ch_buf:         i32[ALAC_MAX_CHUNK_F32]     = [0; ALAC_MAX_CHUNK_F32],
    shift_a:        u32[ALAC_MAX_FRAME_SAMPLES] = [0; ALAC_MAX_FRAME_SAMPLES],
    shift_b:        u32[ALAC_MAX_FRAME_SAMPLES] = [0; ALAC_MAX_FRAME_SAMPLES],
}

// Resets parsed ALAC configuration and initialization state (preserves `downmix_stereo`).
fn reset(dec: AlacDecoder&) {
    dec.config = AlacConfig { .. };
    dec.raw_channels = 0;
    dec.channels = 0;
    dec.initialized = false;
}

// Clears scratch sample and shift buffers while keeping stream configuration for seeking.
fn flush(dec: AlacDecoder&) {
    dec.ch_buf[0] = 0;
    dec.shift_a[0] = 0;
    dec.shift_b[0] = 0;
}

// Enables or disables automatic ITU-R BS.775 stereo downmix for multichannel (>2 ch) output.
fn set_downmix_stereo(dec: AlacDecoder&, enabled: bool) {
    dec.downmix_stereo = enabled;
    if dec.initialized && dec.raw_channels > 2 {
        dec.channels = if enabled { 2 } else { dec.raw_channels };
    }
}

// Converts `AlacDecoder` configuration into the shared `AudioStreamInfo` contract
// (leaves `format: AudioFormat.Unknown` for Stage-2 integrator mapping).
inline fn to_audio_info(dec: const AlacDecoder&) -> AudioStreamInfo {
    if !dec.initialized {
        return AudioStreamInfo { .. };
    }
    return AudioStreamInfo {
        format:          AudioFormat.Unknown,
        sample_rate:     dec.config.sample_rate,
        channels:        dec.channels,
        bits_per_sample: dec.config.bit_depth,
        total_frames:    0,
    };
}

inline fn alac_match_fourcc(src: const u8[:], off: i64, c0: u8, c1: u8, c2: u8, c3: u8) -> bool {
    guard off >= 0 && off <= src.len && src.len - off >= 4 else { return false; }
    return src[off] == c0 && src[off + 1] == c1 && src[off + 2] == c2 && src[off + 3] == c3;
}

// Unwraps optional QuickTime `frma` / `wave` / `alac` atom headers and FullBox version+flags
// to locate the 24-byte `ALACSpecificConfig` slice.
fn alac_unwrap_magic_cookie(cookie: const u8[:]) -> const u8[:], CodecError {
    guard cookie.len >= ALAC_MAGIC_COOKIE_LEN else {
        return cookie, CodecError.InvalidHeader;
    }

    var s = cookie;
    if s.len >= 12 && alac_match_fourcc(s, 4, 'w', 'a', 'v', 'e') {
        let wave_sz: i64 = codec_read_be_u32(s, 0);
        guard wave_sz >= 12 && wave_sz <= s.len else { return s, CodecError.InvalidHeader; }
        var p: i64 = 8;
        var found = false;
        while p + 8 <= wave_sz {
            let bsz: i64 = codec_read_be_u32(s, p);
            guard bsz >= 8 && bsz <= wave_sz - p else { return s, CodecError.InvalidHeader; }
            if alac_match_fourcc(s, p + 4, 'a', 'l', 'a', 'c') {
                s = s[p..p + bsz];
                found = true;
                break;
            }
            p += bsz;
        }
        guard found else { return s, CodecError.InvalidHeader; }
    }

    if s.len >= 12 && alac_match_fourcc(s, 4, 'f', 'r', 'm', 'a') {
        let frma_sz = codec_read_be_u32(s, 0);
        guard frma_sz == 12 && alac_match_fourcc(s, 8, 'a', 'l', 'a', 'c') else {
            return s, CodecError.InvalidHeader;
        }
        s = s[12..];
    }

    if s.len >= 12 && alac_match_fourcc(s, 4, 'a', 'l', 'a', 'c') {
        let box_sz: i64 = codec_read_be_u32(s, 0);
        guard box_sz >= 32 && box_sz <= s.len else { return s, CodecError.InvalidHeader; }
        let ver_flags = codec_read_be_u32(s, 8);
        if box_sz >= 36 && ver_flags == 0 {
            s = s[12..box_sz];
        } else if box_sz == 32 && ver_flags != 0 {
            s = s[8..box_sz];
        } else {
            return s, CodecError.InvalidHeader;
        }
    } else if s.len >= 28 {
        if codec_read_be_u32(s, 0) == 0 {
            s = s[4..];
        } else if s.len == 28 {
            return s, CodecError.InvalidHeader;
        }
    }

    guard s.len >= ALAC_MAGIC_COOKIE_LEN else { return s, CodecError.InvalidHeader; }
    return s[..ALAC_MAGIC_COOKIE_LEN], CodecError.None;
}

// Parses and validates a 24-byte `ALACSpecificConfig` (or 28/36-byte `alac` / `wave` / `frma`
// wrapper box) into `dec`. Preserves `dec.downmix_stereo` and rolls back via `defer` on error.
//
// Example:
//   var dec = kometa_codec::AlacDecoder { .. };
//   let err = kometa_codec::alac_init_magic_cookie(dec, cookie_bytes);
//   assert(err.ok());
fn alac_init_magic_cookie(dec: AlacDecoder&, cookie: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    dec.reset();
    dec.downmix_stereo = keep_dm;

    var committed = false;
    defer if !committed {
        dec.reset();
        dec.downmix_stereo = keep_dm;
    }

    let cfg_bytes, uerr = alac_unwrap_magic_cookie(cookie);
    guard uerr.ok() else { return uerr; }

    let frame_len = codec_read_be_u32(cfg_bytes, 0);
    let comp_ver = cfg_bytes[4];
    let bit_depth = cfg_bytes[5];
    let pb = cfg_bytes[6];
    let mb = cfg_bytes[7];
    let kb = cfg_bytes[8];
    let num_ch = cfg_bytes[9];
    let max_run = codec_read_be_u16(cfg_bytes, 10);
    let max_frame_bytes = codec_read_be_u32(cfg_bytes, 12);
    let avg_bit_rate = codec_read_be_u32(cfg_bytes, 16);
    let sample_rate = codec_read_be_u32(cfg_bytes, 20);

    guard comp_ver == 0 else { return CodecError.UnsupportedFormat; }
    guard bit_depth == 16 || bit_depth == 20 || bit_depth == 24 || bit_depth == 32 else {
        return CodecError.UnsupportedBitDepth;
    }
    guard num_ch >= 1 && num_ch <= ALAC_MAX_CHANNELS else {
        return CodecError.UnsupportedChannelLayout;
    }
    guard sample_rate >= 1 && sample_rate <= ALAC_MAX_SAMPLE_RATE else {
        return CodecError.UnsupportedSampleRate;
    }
    let fl_i64: i64 = frame_len;
    let ch_i64: i64 = num_ch;
    guard fl_i64 >= 1 && fl_i64 <= ALAC_MAX_FRAME_SAMPLES && fl_i64 * ch_i64 <= ALAC_MAX_CHUNK_F32 else {
        return CodecError.UnsupportedBlockSize;
    }

    dec.config = AlacConfig {
        frame_length:       frame_len,
        compatible_version: comp_ver,
        bit_depth:          bit_depth,
        pb:                 pb,
        mb:                 mb,
        kb:                 kb,
        num_channels:       num_ch,
        max_run:            max_run,
        max_frame_bytes:    max_frame_bytes,
        avg_bit_rate:       avg_bit_rate,
        sample_rate:        sample_rate,
    };
    dec.raw_channels = num_ch;
    dec.channels = if keep_dm && num_ch > 2 { 2 } else { num_ch };
    dec.initialized = true;
    committed = true;
    return CodecError.None;
}

inline fn alac_sign_extend_i32(v: u32, bits: i32) -> i32 {
    if bits >= 32 {
        return v as! i32;
    }
    let sh: u64 = (32 - bits) as! u64;
    return ((v << (sh as! u32)) as! i32) >> sh;
}

inline fn alac_lead32(x: u32) -> i32 {
    if x == 0 {
        return 32;
    }
    return (clz(x) as! i32) - 32;
}

inline fn alac_pcm_scale_f32(sample: i32, bit_depth: u8) -> f32 {
    if bit_depth == 16 {
        return sample * ALAC_INV_I16;
    }
    if bit_depth == 20 {
        return sample * ALAC_INV_I20;
    }
    if bit_depth == 24 {
        return sample * ALAC_INV_I24;
    }
    return (sample * ALAC_INV_I32_F64) as f32;
}

// Reads up to 9 consecutive `1` bits; if `< 9`, consumes the terminating `0` bit as well.
fn alac_read_unary_ones_9(r: BitReader&, src: const u8[:]) -> i32, bool {
    if r.bit_count < ALAC_AG_MAX_PREFIX {
        r.refill(src);
    }
    let avail = r.bit_count;
    guard avail > 0 else { return 0, false; }

    let inv:      u64 = ~r.bit_buf;
    let ones_raw: i32 = if inv != 0 { clz(inv) as! i32 } else { 64 };
    if ones_raw >= ALAC_AG_MAX_PREFIX && avail >= ALAC_AG_MAX_PREFIX {
        r.consume(ALAC_AG_MAX_PREFIX);
        return ALAC_AG_MAX_PREFIX, true;
    }
    if ones_raw < avail && ones_raw < ALAC_AG_MAX_PREFIX {
        r.consume(ones_raw + 1);
        return ones_raw, true;
    }

    var ones: i32 = 0;
    while ones < ALAC_AG_MAX_PREFIX {
        let b, ok = r.read_u32(src, 1);
        guard ok else { return 0, false; }
        if b == 0 {
            return ones, true;
        }
        ones += 1;
    }
    return ALAC_AG_MAX_PREFIX, true;
}

// Decodes one unsigned Golomb-Rice value (`dyn_get_32bit` / `dyn_get_16bit`, `ag_dec.c`).
fn alac_dyn_get(r: BitReader&, src: const u8[:], k: i32, max_bits: i32) -> u64, bool {
    let prefix, ok_p = alac_read_unary_ones_9(r, src);
    guard ok_p else { return 0, false; }
    if prefix >= ALAC_AG_MAX_PREFIX {
        let raw, ok_raw = r.read_u32(src, max_bits);
        guard ok_raw else { return 0, false; }
        return raw, true;
    }
    if k <= 0 {
        return 0, true;
    }
    if k == 1 {
        return prefix as u64, true;
    }
    let m: u64 = ((1 as u64) << (k as! u64)) - 1;
    let hi, ok_hi = r.read_u32(src, k - 1);
    guard ok_hi else { return 0, false; }
    if hi == 0 {
        return (prefix as u64) * m, true;
    }
    let lo, ok_lo = r.read_u32(src, 1);
    guard ok_lo else { return 0, false; }
    let rem: u64 = (((hi as u64) << 1) | lo) - 1;
    return (prefix as u64) * m + rem, true;
}

// Slow byte-by-byte tail refill near EOF when fewer than 4 bytes remain.
fn alac_refill_slow(src: const u8[:], slen: i64, bpos: i64&, bbuf: u64&, bcnt: i32&) {
    while bcnt <= 56 && bpos >= 0 && bpos < slen {
        bbuf |= (src[bpos] as u64) << ((56 - bcnt) as! u64);
        bcnt += 8;
        bpos += 1;
    }
}

// Decodes adaptive Golomb-Rice residuals (`ag_dec.c`) for one channel into `out[0..ns]`.
fn alac_dyn_decomp(
    r:         BitReader&,
    src:       const u8[:],
    out:       i32[:],
    ns:        i64,
    chan_bits: i32,
    pb:        u32,
    mb0:       u32,
    kb:        u32,
) -> CodecError {
    guard ns >= 1 && ns <= out.len else { return CodecError.CorruptedBitstream; }
    guard chan_bits >= 1 && chan_bits <= 32 else { return CodecError.UnsupportedBitDepth; }

    let slen = src.len;
    var bpos = r.byte_pos;
    var bbuf = r.bit_buf;
    var bcnt = r.bit_count;
    defer {
        r.byte_pos = bpos;
        r.bit_buf = bbuf;
        r.bit_count = bcnt;
    }

    var mb:    u32 = mb0;
    var zmode: u32 = 0;
    var i:     i64 = 0;

    while i < ns {
        let m_q:   u32 = mb >> ALAC_AG_QBSHIFT;
        let k_raw: i32 = 31 - alac_lead32(m_q + 3);
        let k:     i32 = if k_raw > (kb as! i32) { kb as! i32 } else { k_raw };

        if bcnt < 25 {
            if bpos >= 0 && bpos + 3 < slen {
                let w: u64 = ((src[bpos] as u64) << 24) |
                    ((src[bpos + 1] as u64) << 16) |
                    ((src[bpos + 2] as u64) << 8) |
                    src[bpos + 3];
                bbuf |= w << ((32 - bcnt) as! u64);
                bcnt += 32;
                bpos += 4;
            } else {
                alac_refill_slow(src, slen, bpos, bbuf, bcnt);
            }
        }
        guard bcnt > 0 else { return CodecError.NeedMoreInput; }

        var n_raw: i64 = 0;
        let inv:      u64 = ~bbuf;
        let ones_raw: i32 = if inv != 0 { clz(inv) as! i32 } else { 64 };
        if ones_raw < ALAC_AG_MAX_PREFIX && ones_raw < bcnt {
            let prefix: i64 = ones_raw;
            let drop = ones_raw + 1;
            bbuf <<= (drop as! u64);
            bcnt -= drop;
            if k <= 0 {
                n_raw = 0;
            } else if k == 1 {
                n_raw = prefix;
            } else {
                let m: i64 = ((1 as i64) << (k as! u64)) - 1;
                if bcnt < k {
                    alac_refill_slow(src, slen, bpos, bbuf, bcnt);
                    guard bcnt >= k - 1 else { return CodecError.NeedMoreInput; }
                }
                let hi: i64 = (bbuf >> ((65 - k) as! u64)) as! i64;
                bbuf <<= ((k - 1) as! u64);
                bcnt -= (k - 1);
                if hi == 0 {
                    n_raw = prefix * m;
                } else {
                    if bcnt == 0 {
                        alac_refill_slow(src, slen, bpos, bbuf, bcnt);
                        guard bcnt > 0 else { return CodecError.NeedMoreInput; }
                    }
                    let lo: i64 = (bbuf >> 63) as! i64;
                    bbuf <<= 1;
                    bcnt -= 1;
                    n_raw = prefix * m + (((hi << 1) | lo) - 1);
                }
            }
        } else {
            r.byte_pos = bpos;
            r.bit_buf = bbuf;
            r.bit_count = bcnt;
            let v_esc, ok_e = alac_dyn_get(r, src, k, chan_bits);
            bpos = r.byte_pos;
            bbuf = r.bit_buf;
            bcnt = r.bit_count;
            guard ok_e else { return CodecError.NeedMoreInput; }
            n_raw = v_esc as! i64;
        }

        let n: i64 = n_raw + zmode;
        zmode = 0;
        let signed_val: i64 = (n >> 1) ^ -(n & 1);
        out[i] = signed_val as! i32;
        i += 1;

        if n > (ALAC_AG_MAX_MEAN_CLAMP as! i64) {
            mb = ALAC_AG_MAX_MEAN_CLAMP as! u32;
        } else {
            let pb64:    i64 = pb;
            let mb64:    i64 = mb;
            let next_mb: i64 = pb64 * n + mb64 - ((pb64 * mb64) >> 9);
            mb = if next_mb <= 0xFFFF_FFFF { next_mb as! u32 } else { 0xFFFF_FFFF };
        }

        if mb < 128 && i < ns {
            let k_z_raw: i32 = alac_lead32(mb) - ALAC_AG_BITOFF + (((mb + ALAC_AG_MOFF) >> ALAC_AG_MDENSHIFT) as! i32);
            let k_z:     i32 = if k_z_raw > 16 { 16 } else if k_z_raw < 0 { 0 } else { k_z_raw };
            r.byte_pos = bpos;
            r.bit_buf = bbuf;
            r.bit_count = bcnt;
            let z_u64, ok_z = alac_dyn_get(r, src, k_z, ALAC_AG_MAX_RUN_BITS);
            bpos = r.byte_pos;
            bbuf = r.bit_buf;
            bcnt = r.bit_count;
            guard ok_z else { return CodecError.NeedMoreInput; }
            let z: i64 = z_u64 as! i64;
            guard z >= 0 && z <= ns - i else { return CodecError.CorruptedBitstream; }
            let zs = out[i..i + z];
            for j in z {
                zs[j] = 0;
            }
            i += z;
            if z_u64 < ALAC_AG_MAX_RUN_ESCAPE {
                zmode = 1;
            }
            mb = 0;
        }
    }

    return CodecError.None;
}

// Wrapping +/-1 helpers for ALAC adaptive 16-bit predictor coefficients.
checkfree inline fn alac_inc_i16(v: i16) -> i16 {
    return (((v as! u16) + 1) as! i16);
}

checkfree inline fn alac_dec_i16(v: i16) -> i16 {
    return (((v as! u16) - 1) as! i16);
}

// In-place adaptive FIR predictor reconstruction (`dp_dec.c`), orders 0..31.
checkfree fn alac_predictor_fir_adapt(
    buf:       i32[:],
    ns:        i64,
    coefs:     i16[:],
    order:     i64,
    den_shift: i32,
    chan_bits: i32,
) {
    guard ns >= 1 && ns <= buf.len else { return; }
    guard order >= 0 && order <= ALAC_MAX_LPC_ORDER else { return; }
    guard den_shift >= 0 && den_shift <= 15 else { return; }
    guard chan_bits >= 1 && chan_bits <= 32 else { return; }

    buf[0] = alac_sign_extend_i32(buf[0] as! u32, chan_bits);
    if order == 0 {
        for i in 1..ns {
            buf[i] = alac_sign_extend_i32(buf[i] as! u32, chan_bits);
        }
        return;
    }
    if order == 31 {
        var prev: i64 = buf[0];
        for i in 1..ns {
            let ext = alac_sign_extend_i32((prev + buf[i]) as! u32, chan_bits);
            buf[i] = ext;
            prev = ext;
        }
        return;
    }

    guard order <= coefs.len else { return; }
    let warm_end = if ns < order + 1 { ns } else { order + 1 };
    var prev_w: i64 = buf[0];
    for i in 1..warm_end {
        let ext = alac_sign_extend_i32((prev_w + buf[i]) as! u32, chan_bits);
        buf[i] = ext;
        prev_w = ext;
    }
    if ns <= order + 1 {
        return;
    }

    let den_half: i64 = if den_shift > 0 { (1 as i64) << ((den_shift - 1) as! u64) } else { 0 };
    let q_shift:  u64 = den_shift as! u64;

    if order == 6 {
        var c0: i16 = coefs[0]; var c1: i16 = coefs[1]; var c2: i16 = coefs[2];
        var c3: i16 = coefs[3]; var c4: i16 = coefs[4]; var c5: i16 = coefs[5];
        for i in 7..ns {
            guard i - 7 >= 0 && i < buf.len else { break; }
            let w0: i64 = buf[i - 7];
            let w1: i64 = buf[i - 6]; let w2: i64 = buf[i - 5]; let w3: i64 = buf[i - 4];
            let w4: i64 = buf[i - 3]; let w5: i64 = buf[i - 2]; let w6: i64 = buf[i - 1];
            let s1: i64 = den_half + c0 * (w6 - w0) + c1 * (w5 - w0) + c2 * (w4 - w0) +
                c3 * (w3 - w0) + c4 * (w2 - w0) + c5 * (w1 - w0);
            var ev: i64 = buf[i];
            buf[i] = alac_sign_extend_i32((w0 + (s1 >> q_shift) + ev) as! u32, chan_bits);
            if ev > 0 {
                let d1 = w0 - w1;
                if d1 > 0 { c5 = alac_dec_i16(c5); ev -= d1 >> q_shift; } else if d1 < 0 { c5 = alac_inc_i16(c5); ev -= (-d1) >> q_shift; }
                if ev > 0 {
                    let d2 = w0 - w2;
                    if d2 > 0 { c4 = alac_dec_i16(c4); ev -= (d2 >> q_shift) * 2; } else if d2 < 0 { c4 = alac_inc_i16(c4); ev -= ((-d2) >> q_shift) * 2; }
                    if ev > 0 {
                        let d3 = w0 - w3;
                        if d3 > 0 { c3 = alac_dec_i16(c3); ev -= (d3 >> q_shift) * 3; } else if d3 < 0 { c3 = alac_inc_i16(c3); ev -= ((-d3) >> q_shift) * 3; }
                        if ev > 0 {
                            let d4 = w0 - w4;
                            if d4 > 0 { c2 = alac_dec_i16(c2); ev -= (d4 >> q_shift) * 4; } else if d4 < 0 { c2 = alac_inc_i16(c2); ev -= ((-d4) >> q_shift) * 4; }
                            if ev > 0 {
                                let d5 = w0 - w5;
                                if d5 > 0 { c1 = alac_dec_i16(c1); ev -= (d5 >> q_shift) * 5; } else if d5 < 0 { c1 = alac_inc_i16(c1); ev -= ((-d5) >> q_shift) * 5; }
                                if ev > 0 {
                                    let d6 = w0 - w6;
                                    if d6 > 0 { c0 = alac_dec_i16(c0); } else if d6 < 0 { c0 = alac_inc_i16(c0); }
                                }
                            }
                        }
                    }
                }
            } else if ev < 0 {
                let d1 = w0 - w1;
                if d1 > 0 { c5 = alac_inc_i16(c5); ev -= (-d1) >> q_shift; } else if d1 < 0 { c5 = alac_dec_i16(c5); ev -= d1 >> q_shift; }
                if ev < 0 {
                    let d2 = w0 - w2;
                    if d2 > 0 { c4 = alac_inc_i16(c4); ev -= ((-d2) >> q_shift) * 2; } else if d2 < 0 { c4 = alac_dec_i16(c4); ev -= (d2 >> q_shift) * 2; }
                    if ev < 0 {
                        let d3 = w0 - w3;
                        if d3 > 0 { c3 = alac_inc_i16(c3); ev -= ((-d3) >> q_shift) * 3; } else if d3 < 0 { c3 = alac_dec_i16(c3); ev -= (d3 >> q_shift) * 3; }
                        if ev < 0 {
                            let d4 = w0 - w4;
                            if d4 > 0 { c2 = alac_inc_i16(c2); ev -= ((-d4) >> q_shift) * 4; } else if d4 < 0 { c2 = alac_dec_i16(c2); ev -= (d4 >> q_shift) * 4; }
                            if ev < 0 {
                                let d5 = w0 - w5;
                                if d5 > 0 { c1 = alac_inc_i16(c1); ev -= ((-d5) >> q_shift) * 5; } else if d5 < 0 { c1 = alac_dec_i16(c1); ev -= (d5 >> q_shift) * 5; }
                                if ev < 0 {
                                    let d6 = w0 - w6;
                                    if d6 > 0 { c0 = alac_inc_i16(c0); } else if d6 < 0 { c0 = alac_dec_i16(c0); }
                                }
                            }
                        }
                    }
                }
            }
        }
        coefs[0] = c0; coefs[1] = c1; coefs[2] = c2;
        coefs[3] = c3; coefs[4] = c4; coefs[5] = c5;
        return;
    }

    for i in (order + 1)..ns {
        let top_idx = i - 1 - order;
        guard top_idx >= 0 && i < buf.len else { break; }
        let top: i64 = buf[top_idx];
        var s1: i64 = den_half;
        for j in 0..order {
            let s_idx = i - 1 - j;
            guard s_idx >= 0 && s_idx < buf.len else { break; }
            s1 += coefs[j] * (buf[s_idx] - top);
        }
        var ev: i64 = buf[i];
        buf[i] = alac_sign_extend_i32((top + (s1 >> q_shift) + ev) as! u32, chan_bits);

        if ev > 0 {
            for j in 0..order {
                let hist_idx = i - order + j;
                let coef_idx = order - 1 - j;
                guard hist_idx >= 0 && hist_idx < buf.len && coef_idx >= 0 && coef_idx < coefs.len else { break; }
                let val: i64 = top - buf[hist_idx];
                if val > 0 {
                    coefs[coef_idx] = alac_dec_i16(coefs[coef_idx]);
                    ev -= (val >> q_shift) * (j + 1);
                } else if val < 0 {
                    coefs[coef_idx] = alac_inc_i16(coefs[coef_idx]);
                    ev -= ((-val) >> q_shift) * (j + 1);
                }
                if ev <= 0 { break; }
            }
        } else if ev < 0 {
            for j in 0..order {
                let hist_idx = i - order + j;
                let coef_idx = order - 1 - j;
                guard hist_idx >= 0 && hist_idx < buf.len && coef_idx >= 0 && coef_idx < coefs.len else { break; }
                let val: i64 = top - buf[hist_idx];
                if val > 0 {
                    coefs[coef_idx] = alac_inc_i16(coefs[coef_idx]);
                    ev -= ((-val) >> q_shift) * (j + 1);
                } else if val < 0 {
                    coefs[coef_idx] = alac_dec_i16(coefs[coef_idx]);
                    ev -= (val >> q_shift) * (j + 1);
                }
                if ev >= 0 { break; }
            }
        }
    }
}

// Applies joint-stereo unmixing (`mix_bits`/`mix_res`) and optional `shift_bits` reattachment
// in place on planar `u[0..ns]` and `v[0..ns]` (`matrix_dec.c`).
checkfree fn alac_unmix_pair(
    u:          i32[:],
    v:          i32[:],
    shift_u:    const u32[:],
    shift_v:    const u32[:],
    ns:         i64,
    mix_bits:   u8,
    mix_res:    i8,
    shift_bits: i32,
    bit_depth:  i32,
) {
    guard ns >= 1 && ns <= u.len && ns <= v.len else { return; }
    guard shift_bits >= 0 && shift_bits < bit_depth else { return; }
    if shift_bits > 0 {
        guard ns <= shift_u.len && ns <= shift_v.len else { return; }
    }

    let mb_sh: u64 = mix_bits;
    let mr:    i64 = mix_res;
    let sb_sh: u64 = shift_bits as! u64;

    if mr != 0 {
        guard mix_bits <= 32 else { return; }
        for i in 0..ns {
            let ui:    i64 = u[i];
            let vi:    i64 = v[i];
            let r_val: i64 = ui - ((vi * mr) >> mb_sh);
            let l_val: i64 = r_val + vi;
            if shift_bits > 0 {
                let lu: u32 = ((l_val as! u32) << sb_sh) | shift_u[i];
                let ru: u32 = ((r_val as! u32) << sb_sh) | shift_v[i];
                u[i] = alac_sign_extend_i32(lu, bit_depth);
                v[i] = alac_sign_extend_i32(ru, bit_depth);
            } else {
                u[i] = alac_sign_extend_i32(l_val as! u32, bit_depth);
                v[i] = alac_sign_extend_i32(r_val as! u32, bit_depth);
            }
        }
        return;
    }

    if shift_bits > 0 {
        for i in 0..ns {
            let lu: u32 = ((u[i] as! u32) << sb_sh) | shift_u[i];
            let ru: u32 = ((v[i] as! u32) << sb_sh) | shift_v[i];
            u[i] = alac_sign_extend_i32(lu, bit_depth);
            v[i] = alac_sign_extend_i32(ru, bit_depth);
        }
    } else {
        for i in 0..ns {
            u[i] = alac_sign_extend_i32(u[i] as! u32, bit_depth);
            v[i] = alac_sign_extend_i32(v[i] as! u32, bit_depth);
        }
    }
}

// Reattaches shifted lower bits on a single-channel element (`SCE`/`LFE`).
checkfree fn alac_reattach_mono(
    u:          i32[:],
    shift_u:    const u32[:],
    ns:         i64,
    shift_bits: i32,
    bit_depth:  i32,
) {
    guard ns >= 1 && ns <= u.len && shift_bits >= 0 && shift_bits < bit_depth else { return; }
    if shift_bits > 0 {
        guard ns <= shift_u.len else { return; }
        let sb_sh: u64 = shift_bits as! u64;
        for i in 0..ns {
            let su: u32 = ((u[i] as! u32) << sb_sh) | shift_u[i];
            u[i] = alac_sign_extend_i32(su, bit_depth);
        }
    } else {
        for i in 0..ns {
            u[i] = alac_sign_extend_i32(u[i] as! u32, bit_depth);
        }
    }
}

// Interleaves planar `ch_buf` (`ch * ns + s`) into normalized `[-1.0, 1.0)` `f32` PCM.
checkfree fn alac_interleave_f32(
    ch_buf:    const i32[:],
    channels:  i64,
    ns:        i64,
    bit_depth: u8,
    out_f32:   f32[:],
) {
    guard channels >= 1 && channels <= ALAC_MAX_CHANNELS && ns >= 1 else { return; }
    guard channels * ns <= ch_buf.len && channels * ns <= out_f32.len else { return; }

    let is_f64_32 = bit_depth != 16 && bit_depth != 20 && bit_depth != 24;
    let scale: f32 = if bit_depth == 16 {
        ALAC_INV_I16
    } else if bit_depth == 20 {
        ALAC_INV_I20
    } else {
        ALAC_INV_I24
    };

    if channels == 1 {
        guard ns <= ch_buf.len && ns <= out_f32.len else { return; }
        if is_f64_32 {
            for i in 0..ns { out_f32[i] = (ch_buf[i] * ALAC_INV_I32_F64) as f32; }
        } else {
            for i in 0..ns { out_f32[i] = ch_buf[i] * scale; }
        }
        return;
    }
    if channels == 2 {
        let ns2 = ns + ns;
        guard 0 <= ns && ns <= ns2 && ns2 <= ch_buf.len && ns2 <= out_f32.len else { return; }
        let c0 = ch_buf[0..ns];
        let c1 = ch_buf[ns..ns2];
        let o2 = out_f32[0..ns2];
        guard c0.len == ns && c1.len == ns && o2.len >= ns * 2 else { return; }
        if is_f64_32 {
            for i in 0..ns {
                o2[i * 2] = (c0[i] * ALAC_INV_I32_F64) as f32;
                o2[i * 2 + 1] = (c1[i] * ALAC_INV_I32_F64) as f32;
            }
        } else {
            for i in 0..ns {
                o2[i * 2] = c0[i] * scale;
                o2[i * 2 + 1] = c1[i] * scale;
            }
        }
        return;
    }
    for i in 0..ns {
        let dst_base = i * channels;
        for c in 0..channels {
            let s_idx = c * ns + i;
            let d_idx = dst_base + c;
            if s_idx >= 0 && s_idx < ch_buf.len && d_idx >= 0 && d_idx < out_f32.len {
                out_f32[d_idx] = alac_pcm_scale_f32(ch_buf[s_idx], bit_depth);
            }
        }
    }
}

// Downmixes `ns` planar SMPTE channels from `ch_buf` directly into interleaved stereo `out_f32`.
checkfree fn alac_downmix_planar_f32(
    ch_buf:    const i32[:],
    channels:  i64,
    ns:        i64,
    bit_depth: u8,
    out_f32:   f32[:],
) {
    guard channels >= 3 && channels <= ALAC_MAX_CHANNELS && ns >= 1 else { return; }
    guard channels * ns <= ch_buf.len && ns * 2 <= out_f32.len else { return; }

    let o1 = ns;
    let o2 = o1 + ns;
    let o3 = o2 + ns;
    let o4 = o3 + ns;
    let o5 = o4 + ns;
    let o6 = o5 + ns;
    let o7 = o6 + ns;
    let b3 = if channels >= 4 { o3 } else { 0 };
    let e3 = b3 + ns;
    let b4 = if channels >= 5 { o4 } else { 0 };
    let e4 = b4 + ns;
    let b5 = if channels >= 6 { o5 } else { 0 };
    let e5 = b5 + ns;
    let b6 = if channels >= 7 { o6 } else { 0 };
    let e6 = b6 + ns;
    let b7 = if channels >= 8 { o7 } else { 0 };
    let e7 = b7 + ns;
    guard 0 <= o1 && o1 <= o2 && o2 <= o3 && o3 <= ch_buf.len else { return; }
    guard 0 <= b3 && b3 <= e3 && e3 <= ch_buf.len && 0 <= b4 && b4 <= e4 && e4 <= ch_buf.len else { return; }
    guard 0 <= b5 && b5 <= e5 && e5 <= ch_buf.len && 0 <= b6 && b6 <= e6 && e6 <= ch_buf.len else { return; }
    guard 0 <= b7 && b7 <= e7 && e7 <= ch_buf.len else { return; }

    let c0 = ch_buf[0..o1];
    let c1 = ch_buf[o1..o2];
    let c2 = ch_buf[o2..o3];
    let c3 = ch_buf[b3..e3];
    let c4 = ch_buf[b4..e4];
    let c5 = ch_buf[b5..e5];
    let c6 = ch_buf[b6..e6];
    let c7 = ch_buf[b7..e7];
    guard c0.len >= ns && c1.len >= ns && c2.len >= ns && c3.len >= ns &&
          c4.len >= ns && c5.len >= ns && c6.len >= ns && c7.len >= ns else { return; }

    let c = ALAC_DOWNMIX_INV_SQRT2;
    for i in 0..ns {
        let b = i + i;
        guard b >= 0 && b + 1 < out_f32.len else { break; }
        let fl = alac_pcm_scale_f32(c0[i], bit_depth);
        let fr = alac_pcm_scale_f32(c1[i], bit_depth);
        let fc = alac_pcm_scale_f32(c2[i], bit_depth);
        var l: f32 = fl + c * fc;
        var r: f32 = fr + c * fc;
        if channels == 4 {
            // [FL, FR, FC, BC]
            let bc = alac_pcm_scale_f32(c3[i], bit_depth);
            l += 0.5 * bc;
            r += 0.5 * bc;
        } else if channels == 5 {
            // [FL, FR, FC, BL, BR]
            l += c * alac_pcm_scale_f32(c3[i], bit_depth);
            r += c * alac_pcm_scale_f32(c4[i], bit_depth);
        } else if channels == 6 {
            // [FL, FR, FC, LFE, BL, BR] (LFE omitted)
            l += c * alac_pcm_scale_f32(c4[i], bit_depth);
            r += c * alac_pcm_scale_f32(c5[i], bit_depth);
        } else if channels == 7 {
            // [FL, FR, FC, LFE, BL, BR, BC] (LFE omitted)
            let bc = alac_pcm_scale_f32(c6[i], bit_depth);
            l += c * alac_pcm_scale_f32(c4[i], bit_depth) + 0.5 * bc;
            r += c * alac_pcm_scale_f32(c5[i], bit_depth) + 0.5 * bc;
        } else {
            // 8 ch: [FL, FR, FC, LFE, BL, BR, FLC, FRC] (LFE omitted)
            l += c * alac_pcm_scale_f32(c4[i], bit_depth) + c * alac_pcm_scale_f32(c6[i], bit_depth);
            r += c * alac_pcm_scale_f32(c5[i], bit_depth) + c * alac_pcm_scale_f32(c7[i], bit_depth);
        }
        out_f32[b] = l;
        out_f32[b + 1] = r;
    }
}

// Downmixes `frames` interleaved SMPTE PCM frames (`1..8` ch) into interleaved stereo `out_stereo`
// (`frames * 2` floats). Returns stereo frames written (`0` if invalid).
//
// Example:
//   let n = kometa_codec::alac_downmix_to_stereo(pcm_51[..], stereo[..], frames, 6);
fn alac_downmix_to_stereo(in_pcm: const f32[:], out_stereo: f32[:], frames: i64, channels: i64) -> i64 {
    guard frames > 0 && channels >= 1 && channels <= ALAC_MAX_CHANNELS else { return 0; }
    guard in_pcm.len >= frames * channels && out_stereo.len >= frames * 2 else { return 0; }

    let c = ALAC_DOWNMIX_INV_SQRT2;
    if channels == 1 {
        for f in 0..frames {
            let m = in_pcm[f];
            out_stereo[f * 2] = m;
            out_stereo[f * 2 + 1] = m;
        }
        return frames;
    }
    if channels == 2 {
        for f in 0..frames {
            out_stereo[f * 2] = in_pcm[f * 2];
            out_stereo[f * 2 + 1] = in_pcm[f * 2 + 1];
        }
        return frames;
    }
    for f in 0..frames {
        let b = f * channels;
        let cv = c * in_pcm[b + 2];
        var l: f32 = in_pcm[b] + cv;
        var r: f32 = in_pcm[b + 1] + cv;
        if channels == 4 {
            let bc = in_pcm[b + 3];
            l += 0.5 * bc;
            r += 0.5 * bc;
        } else if channels == 5 {
            l += c * in_pcm[b + 3];
            r += c * in_pcm[b + 4];
        } else if channels == 6 {
            l += c * in_pcm[b + 4];
            r += c * in_pcm[b + 5];
        } else if channels == 7 {
            let bc = in_pcm[b + 6];
            l += c * in_pcm[b + 4] + 0.5 * bc;
            r += c * in_pcm[b + 5] + 0.5 * bc;
        } else if channels == 8 {
            l += c * in_pcm[b + 4] + c * in_pcm[b + 6];
            r += c * in_pcm[b + 5] + c * in_pcm[b + 7];
        }
        out_stereo[f * 2] = l;
        out_stereo[f * 2 + 1] = r;
    }
    return frames;
}

fn alac_skip_bytes(br: BitReader&, pkt: const u8[:], count: i64) -> CodecError {
    for _ in 0..count {
        let _, ok = br.read_u32(pkt, 8);
        guard ok else { return CodecError.NeedMoreInput; }
    }
    return CodecError.None;
}

// Decodes one container-demuxed ALAC packet (`mdat` access unit) into interleaved `f32` PCM
// in `[-1.0, 1.0)`. Never writes `out_interleaved_f32` if any element fails or output buffer is small.
//
// Example:
//   let res = dec.decode_packet_f32(pkt_bytes, pcm_f32[..]);
//   assert(res.err.ok());
fn decode_packet_f32(dec: AlacDecoder&, pkt: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    guard dec.initialized && dec.raw_channels >= 1 && dec.raw_channels <= ALAC_MAX_CHANNELS else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    guard pkt.len > 0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }

    var committed = false;
    defer if !committed {
        dec.flush();
    }

    let raw_ch:    i64 = dec.raw_channels;
    let out_ch:    i64 = if dec.downmix_stereo && raw_ch > 2 { 2 } else { raw_ch };
    let bit_depth: i32 = dec.config.bit_depth;
    let frame_len: i64 = dec.config.frame_length;

    var br = BitReader {};
    var ch_idx:     i64 = 0;
    var pkt_frames: i64 = 0;
    var seen_audio = false;
    var seen_end = false;

    while br.bits_remaining(pkt) >= 3 {
        let tag, ok_tag = br.read_u32(pkt, 3);
        guard ok_tag else { return DecodeResult { err: CodecError.NeedMoreInput }; }

        if tag == ALAC_TAG_END {
            br.align_byte();
            seen_end = true;
            break;
        }
        if tag == ALAC_TAG_FIL {
            let cnt0, ok_c0 = br.read_u32(pkt, 4);
            guard ok_c0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
            var cnt: i64 = cnt0;
            if cnt0 == 15 {
                let esc, ok_e = br.read_u32(pkt, 8);
                guard ok_e else { return DecodeResult { err: CodecError.NeedMoreInput }; }
                cnt += (esc as i64) - 1;
            }
            let serr = alac_skip_bytes(br, pkt, cnt);
            guard serr.ok() else { return DecodeResult { err: serr }; }
            continue;
        }
        if tag == ALAC_TAG_DSE {
            let _, ok_it = br.read_u32(pkt, 4);
            let align, ok_al = br.read_u32(pkt, 1);
            let cnt0, ok_c0 = br.read_u32(pkt, 8);
            guard ok_it && ok_al && ok_c0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
            var cnt: i64 = cnt0;
            if cnt0 == 255 {
                let esc, ok_e = br.read_u32(pkt, 8);
                guard ok_e else { return DecodeResult { err: CodecError.NeedMoreInput }; }
                cnt += esc;
            }
            if align != 0 {
                br.align_byte();
            }
            let serr = alac_skip_bytes(br, pkt, cnt);
            guard serr.ok() else { return DecodeResult { err: serr }; }
            continue;
        }
        guard tag == ALAC_TAG_SCE || tag == ALAC_TAG_CPE || tag == ALAC_TAG_LFE else {
            return DecodeResult { err: CodecError.UnsupportedFormat };
        }

        let elem_ch: i64 = if tag == ALAC_TAG_CPE { 2 } else { 1 };
        guard ch_idx + elem_ch <= raw_ch else { return DecodeResult { err: CodecError.CorruptedBitstream }; }

        let _, ok_inst = br.read_u32(pkt, 4);
        let unused, ok_un = br.read_u32(pkt, 12);
        let has_sz, ok_hs = br.read_u32(pkt, 1);
        let bytes_shifted, ok_bs = br.read_u32(pkt, 2);
        let is_uncomp, ok_uc = br.read_u32(pkt, 1);
        guard ok_inst && ok_un && ok_hs && ok_bs && ok_uc else {
            return DecodeResult { err: CodecError.NeedMoreInput };
        }
        guard unused == 0 else { return DecodeResult { err: CodecError.ReservedField }; }

        var ns: i64 = frame_len;
        if has_sz != 0 {
            let ns_u32, ok_ns = br.read_u32(pkt, 32);
            guard ok_ns else { return DecodeResult { err: CodecError.NeedMoreInput }; }
            ns = ns_u32;
        }
        guard ns >= 1 && ns <= frame_len && ns <= ALAC_MAX_FRAME_SAMPLES && ns * raw_ch <= ALAC_MAX_CHUNK_F32 else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        if !seen_audio {
            guard out_interleaved_f32.len >= ns * out_ch else {
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            pkt_frames = ns;
            seen_audio = true;
        } else {
            guard ns == pkt_frames else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        }

        let map_base = (raw_ch - 1) * 8;
        let out_c0: i64 = ALAC_CHANNEL_MAP[map_base + ch_idx];
        let off0 = out_c0 * ns;

        if is_uncomp != 0 {
            if elem_ch == 2 {
                let out_c1: i64 = ALAC_CHANNEL_MAP[map_base + ch_idx + 1];
                let off1 = out_c1 * ns;
                for s in 0..ns {
                    let s0, ok0 = br.read_i32_signed(pkt, bit_depth);
                    let s1, ok1 = br.read_i32_signed(pkt, bit_depth);
                    guard ok0 && ok1 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
                    dec.ch_buf[off0 + s] = s0;
                    dec.ch_buf[off1 + s] = s1;
                }
            } else {
                for s in 0..ns {
                    let s0, ok0 = br.read_i32_signed(pkt, bit_depth);
                    guard ok0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
                    dec.ch_buf[off0 + s] = s0;
                }
            }
            ch_idx += elem_ch;
            continue;
        }

        let shift_bits: i32 = (bytes_shifted as! i32) * 8;
        guard shift_bits < bit_depth else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        let chan_bits: i32 = bit_depth - shift_bits + (if elem_ch == 2 { 1 } else { 0 });
        guard chan_bits >= 1 && chan_bits <= 32 else { return DecodeResult { err: CodecError.UnsupportedBitDepth }; }

        let mix_bits_u32, ok_mb = br.read_u32(pkt, 8);
        let mix_res_i32, ok_mr = br.read_i32_signed(pkt, 8);
        guard ok_mb && ok_mr else { return DecodeResult { err: CodecError.NeedMoreInput }; }
        let mix_bits: u8 = mix_bits_u32 as! u8;
        let mix_res:  i8 = mix_res_i32 as! i8;
        if mix_res != 0 {
            guard mix_bits <= 32 else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        }

        var modes:   u32[2]  = [0; 2];
        var quants:  i32[2]  = [0; 2];
        var pb_facs: u32[2]  = [0; 2];
        var orders:  i64[2]  = [0; 2];
        var coefs0:  i16[32] = [0; 32];
        var coefs1:  i16[32] = [0; 32];

        for c in 0..elem_ch {
            let md, ok_m = br.read_u32(pkt, 4);
            let qt, ok_q = br.read_u32(pkt, 4);
            let pf, ok_p = br.read_u32(pkt, 3);
            let ord, ok_o = br.read_u32(pkt, 5);
            guard ok_m && ok_q && ok_p && ok_o else { return DecodeResult { err: CodecError.NeedMoreInput }; }
            guard md == 0 || md == 15 else { return DecodeResult { err: CodecError.UnsupportedFormat }; }
            modes[c] = md;
            quants[c] = qt as! i32;
            pb_facs[c] = pf;
            orders[c] = ord;
            for j in 0..(ord as i64) {
                let cv, ok_cv = br.read_i32_signed(pkt, 16);
                guard ok_cv else { return DecodeResult { err: CodecError.NeedMoreInput }; }
                if c == 0 {
                    coefs0[j] = cv as! i16;
                } else {
                    coefs1[j] = cv as! i16;
                }
            }
        }

        if shift_bits > 0 {
            if elem_ch == 2 {
                for s in 0..ns {
                    let sh0, ok0 = br.read_u32(pkt, shift_bits);
                    let sh1, ok1 = br.read_u32(pkt, shift_bits);
                    guard ok0 && ok1 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
                    dec.shift_a[s] = sh0;
                    dec.shift_b[s] = sh1;
                }
            } else {
                for s in 0..ns {
                    let sh0, ok0 = br.read_u32(pkt, shift_bits);
                    guard ok0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
                    dec.shift_a[s] = sh0;
                }
            }
        }

        let pb0: u32 = (pb_facs[0] * dec.config.pb) >> 2;
        let err0 = alac_dyn_decomp(
            br, pkt, dec.ch_buf[off0..off0 + ns], ns, chan_bits, pb0, dec.config.mb, dec.config.kb,
        );
        guard err0.ok() else { return DecodeResult { err: err0 }; }
        if modes[0] == 15 {
            alac_predictor_fir_adapt(dec.ch_buf[off0..off0 + ns], ns, coefs0[..0], 31, 0, chan_bits);
        }
        alac_predictor_fir_adapt(
            dec.ch_buf[off0..off0 + ns], ns, coefs0[..orders[0]], orders[0], quants[0], chan_bits,
        );

        if elem_ch == 2 {
            let out_c1: i64 = ALAC_CHANNEL_MAP[map_base + ch_idx + 1];
            let off1 = out_c1 * ns;
            let pb1: u32 = (pb_facs[1] * dec.config.pb) >> 2;
            let err1 = alac_dyn_decomp(
                br, pkt, dec.ch_buf[off1..off1 + ns], ns, chan_bits, pb1, dec.config.mb, dec.config.kb,
            );
            guard err1.ok() else { return DecodeResult { err: err1 }; }
            if modes[1] == 15 {
                alac_predictor_fir_adapt(dec.ch_buf[off1..off1 + ns], ns, coefs1[..0], 31, 0, chan_bits);
            }
            alac_predictor_fir_adapt(
                dec.ch_buf[off1..off1 + ns], ns, coefs1[..orders[1]], orders[1], quants[1], chan_bits,
            );
            alac_unmix_pair(
                dec.ch_buf[off0..off0 + ns], dec.ch_buf[off1..off1 + ns],
                dec.shift_a[..ns], dec.shift_b[..ns], ns, mix_bits, mix_res, shift_bits, bit_depth,
            );
        } else {
            alac_reattach_mono(dec.ch_buf[off0..off0 + ns], dec.shift_a[..ns], ns, shift_bits, bit_depth);
        }

        ch_idx += elem_ch;
    }

    if !seen_end || ch_idx != raw_ch || !seen_audio {
        if !seen_end && br.bits_remaining(pkt) < 3 {
            return DecodeResult { err: CodecError.NeedMoreInput };
        }
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }

    if dec.downmix_stereo && raw_ch > 2 {
        alac_downmix_planar_f32(dec.ch_buf[..raw_ch * pkt_frames], raw_ch, pkt_frames, dec.config.bit_depth, out_interleaved_f32);
    } else {
        alac_interleave_f32(dec.ch_buf[..raw_ch * pkt_frames], raw_ch, pkt_frames, dec.config.bit_depth, out_interleaved_f32);
    }

    committed = true;
    return DecodeResult {
        bytes_consumed: pkt.len,
        frames_written: pkt_frames,
        err:            CodecError.None,
    };
}

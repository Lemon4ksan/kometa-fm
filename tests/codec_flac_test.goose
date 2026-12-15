// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: codec flac tests ok
import std;
import kometa_codec from "..";

// ---- test-only rfc 9639 flac bitstream writer ------------------------------

struct TestBitWriter {
    buf:     u8[4096] = [0; 4096],
    len:     i64      = 0,
    cur:     u8       = 0,
    cur_bit: i32      = 0,
}

fn bw_push_byte(w: TestBitWriter&, b: u8) {
    assert(w.cur_bit == 0 && w.len < 4096);
    w.buf[w.len] = b;
    w.len += 1;
}

fn bw_write_bits(w: TestBitWriter&, val: u64, n: i32) {
    assert(n >= 0 && n <= 36);
    for k in 0..n {
        let shift: u64 = (n - 1 - k) as! u64;
        let bit:   u8  = ((val >> shift) & 1) as! u8;
        w.cur = (w.cur << 1) | bit;
        w.cur_bit += 1;
        if w.cur_bit == 8 {
            assert(w.len < 4096);
            w.buf[w.len] = w.cur;
            w.len += 1;
            w.cur = 0;
            w.cur_bit = 0;
        }
    }
}

fn bw_write_signed(w: TestBitWriter&, val: i32, n: i32) {
    assert(n >= 1 && n <= 32);
    let mask: u64 = if n == 32 { 0xFFFFFFFF } else { ((1 as u64) << (n as! u64)) - 1 };
    let raw:  u64 = (val as! u64) & mask;
    bw_write_bits(w, raw, n);
}

fn bw_write_unary(w: TestBitWriter&, zeros: u32) {
    for _ in 0..(zeros as i64) {
        bw_write_bits(w, 0, 1);
    }
    bw_write_bits(w, 1, 1);
}

fn bw_align_zero(w: TestBitWriter&) {
    if w.cur_bit > 0 {
        bw_write_bits(w, 0, 8 - w.cur_bit);
    }
}

fn bw_write_utf8_num(w: TestBitWriter&, num: u64) {
    assert(w.cur_bit == 0);
    if num < 0x80 {
        bw_push_byte(w, num as! u8);
    } else if num < 0x800 {
        bw_push_byte(w, (0xC0 | ((num >> 6) & 0x1F)) as! u8);
        bw_push_byte(w, (0x80 | (num & 0x3F)) as! u8);
    } else {
        bw_push_byte(w, (0xE0 | ((num >> 12) & 0x0F)) as! u8);
        bw_push_byte(w, (0x80 | ((num >> 6) & 0x3F)) as! u8);
        bw_push_byte(w, (0x80 | (num & 0x3F)) as! u8);
    }
}

// Writes an RFC 9639 frame header using 8-bit block size (`bs_code = 6`, up to 256 samples)
// and appends the exact CRC-8 byte.
fn bw_write_frame_header(
    w:          TestBitWriter&,
    block_size: i64,
    sr_code:    u8,
    ch_assign:  u8,
    ss_code:    u8,
    frame_num:  u64,
) {
    assert(w.cur_bit == 0 && block_size >= 1 && block_size <= 256);
    let start = w.len;
    bw_push_byte(w, 0xFF);
    bw_push_byte(w, 0xF8); // fixed block size, reserved bit = 0
    bw_push_byte(w, (6 << 4) | (sr_code & 0x0F));
    bw_push_byte(w, ((ch_assign & 0x0F) << 4) | ((ss_code & 0x07) << 1));
    bw_write_utf8_num(w, frame_num);
    bw_push_byte(w, (block_size - 1) as! u8);
    let crc8 = kometa_codec::flac_crc8(w.buf[start..w.len]);
    bw_push_byte(w, crc8);
}

// Zero-pads to a byte boundary and appends the exact big-endian frame CRC-16.
fn bw_finish_frame(w: TestBitWriter&, frame_start: i64) {
    bw_align_zero(w);
    let crc16 = kometa_codec::flac_crc16(w.buf[frame_start..w.len]);
    bw_push_byte(w, (crc16 >> 8) as! u8);
    bw_push_byte(w, (crc16 & 0xFF) as! u8);
}

// Writes Rice residuals (single or multi partition) for `residuals[order..block_size]`.
fn bw_write_rice_residuals(
    w:          TestBitWriter&,
    residuals:  const i32[:],
    block_size: i64,
    order:      i64,
    method:     u32,
    p_order:    u32,
    rice_param: u32,
) {
    bw_write_bits(w, method, 2);
    bw_write_bits(w, p_order, 4);
    let param_bits: i32 = if method == 0 { 4 } else { 5 };
    let num_parts:  i64 = 1 << p_order;
    let part_len:   i64 = block_size >> p_order;
    var idx: i64 = order;
    for p in 0..num_parts {
        let count: i64 = if p == 0 { part_len - order } else { part_len };
        bw_write_bits(w, rice_param, param_bits);
        let k:       i32 = rice_param as! i32;
        let k_shift: u64 = rice_param;
        let mask:    u64 = ((1 as u64) << k_shift) - 1;
        for _ in 0..count {
            let r:   i64 = residuals[idx];
            let u:   u64 = if r >= 0 { (r as! u64) << 1 } else { (((-r - 1) as! u64) << 1) | 1 };
            let q:   u32 = (u >> k_shift) as! u32;
            let rem: u64 = u & mask;
            bw_write_unary(w, q);
            if k > 0 {
                bw_write_bits(w, rem, k);
            }
            idx += 1;
        }
    }
}

fn approx_f32(a: f32, b: f32, tol: f32) -> bool {
    let d = a - b;
    let mag = if d < 0.0 { -d } else { d };
    return mag <= tol;
}

// ---- tests -----------------------------------------------------------------

fn test_crc_vectors() {
    let empty: const u8[:] = "";
    assert(kometa_codec::flac_crc8(empty) == 0x00);
    assert(kometa_codec::flac_crc16(empty) == 0x0000);

    let vec: const u8[:] = "123456789";
    assert(kometa_codec::flac_crc8(vec) == 0xF4);
    assert(kometa_codec::flac_crc16(vec) == 0xFEE8);
}

fn test_stream_header_metadata() {
    var w = TestBitWriter { .. };
    // Magic "fLaC"
    bw_push_byte(w, 'f');
    bw_push_byte(w, 'L');
    bw_push_byte(w, 'a');
    bw_push_byte(w, 'C');

    // Block 0: STREAMINFO (type 0, last=0, len=34)
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 34);
    // min_block_size = 1152, max_block_size = 4608
    bw_write_bits(w, 1152, 16);
    bw_write_bits(w, 4608, 16);
    // min_frame_size = 64, max_frame_size = 8192
    bw_write_bits(w, 64, 24);
    bw_write_bits(w, 8192, 24);
    // sample_rate = 48000 (20 bits), channels - 1 = 1 (3 bits), bps - 1 = 23 (5 bits), total = 123456 (36 bits)
    bw_write_bits(w, 48000, 20);
    bw_write_bits(w, 1, 3);
    bw_write_bits(w, 23, 5);
    bw_write_bits(w, 123456, 36);
    // 16-byte MD5 signature
    for _ in 0..16 {
        bw_push_byte(w, 0xA5);
    }

    // Block 1: PADDING (type 1, last=0, len=12)
    bw_push_byte(w, 0x01);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 12);
    for _ in 0..12 {
        bw_push_byte(w, 0x00);
    }

    // Block 2: VORBIS_COMMENT (type 4, last=1, len=16)
    bw_push_byte(w, 0x84);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 16);
    for i in 0..16 {
        bw_push_byte(w, i as! u8);
    }

    var dec = kometa_codec::FlacDecoder { .. };
    let off, err = dec.parse_stream_header(w.buf[0..w.len]);
    assert(err.ok());
    assert(off == w.len);
    assert(dec.has_stream_info);
    assert(dec.stream_info.min_block_size == 1152);
    assert(dec.stream_info.max_block_size == 4608);
    assert(dec.stream_info.min_frame_size == 64);
    assert(dec.stream_info.max_frame_size == 8192);
    assert(dec.stream_info.sample_rate == 48000);
    assert(dec.stream_info.channels == 2);
    assert(dec.stream_info.bits_per_sample == 24);
    assert(dec.stream_info.total_samples == 123456);

    let info = dec.stream_info.to_audio_info();
    assert(info.format == kometa_codec::AudioFormat.Flac);
    assert(info.sample_rate == 48000);
    assert(info.channels == 2);
    assert(info.bits_per_sample == 24);
    assert(info.total_frames == 123456);

    // Invalid magic
    var bad_magic: u8[8] = ['W', 'A', 'V', 'E', 0, 0, 0, 0];
    let _, err_m = dec.parse_stream_header(bad_magic);
    assert(err_m == kometa_codec::CodecError.InvalidMagic);

    // Reserved metadata block type 127
    var bad_type: u8[8] = ['f', 'L', 'a', 'C', 0xFF, 0, 0, 0];
    let _, err_t = dec.parse_stream_header(bad_type);
    assert(err_t == kometa_codec::CodecError.ReservedField);

    // Truncated metadata
    let _, err_trunc = dec.parse_stream_header(w.buf[0..20]);
    assert(err_trunc == kometa_codec::CodecError.NeedMoreInput);
}

fn test_constant_mono_16bit() {
    var w = TestBitWriter { .. };
    let block_size: i64 = 16;
    // sr_code=10 (48000), ch_assign=0 (mono), ss_code=4 (16-bit)
    bw_write_frame_header(w, block_size, 10, 0, 4, 0);
    // Subframe header: zero=0, type=0 (CONSTANT), wasted=0
    bw_write_bits(w, 0x00, 8);
    bw_write_signed(w, -16384, 16);
    bw_finish_frame(w, 0);

    var dec = kometa_codec::FlacDecoder { .. };
    var out_i32: i32[16] = [0; 16];
    let res_i = dec.decode_frame_i32(w.buf[0..w.len], out_i32);
    assert(res_i.err.ok());
    assert(res_i.bytes_consumed == w.len);
    assert(res_i.frames_written == block_size);
    for i in 0..block_size {
        assert(out_i32[i] == -16384);
    }

    var out_f32: f32[16] = [0.0; 16];
    let res_f = dec.decode_frame_f32(w.buf[0..w.len], out_f32);
    assert(res_f.err.ok());
    assert(res_f.bytes_consumed == w.len);
    assert(res_f.frames_written == block_size);
    for i in 0..block_size {
        assert(approx_f32(out_f32[i], -0.5, 1e-6));
    }
}

fn test_verbatim_stereo_24bit() {
    let block_size: i64    = 8;
    let left:       i32[8] = [-8388608, -4194304, -1, 0, 1, 4194304, 8388607, -123456];
    let right:      i32[8] = [8388607, 4194304, 1, 0, -1, -4194304, -8388608, 654321];

    var w = TestBitWriter { .. };
    // sr_code=9 (44100), ch_assign=1 (independent stereo), ss_code=6 (24-bit)
    bw_write_frame_header(w, block_size, 9, 1, 6, 1);

    // Channel 0: VERBATIM (type=1 -> 0x02)
    bw_write_bits(w, 0x02, 8);
    for i in 0..block_size {
        bw_write_signed(w, left[i], 24);
    }
    // Channel 1: VERBATIM
    bw_write_bits(w, 0x02, 8);
    for i in 0..block_size {
        bw_write_signed(w, right[i], 24);
    }
    bw_finish_frame(w, 0);

    var dec = kometa_codec::FlacDecoder { .. };
    var out_i32: i32[16] = [0; 16];
    let res_i = dec.decode_frame_i32(w.buf[0..w.len], out_i32);
    assert(res_i.err.ok());
    assert(res_i.bytes_consumed == w.len);
    assert(res_i.frames_written == block_size);
    for i in 0..block_size {
        assert(out_i32[i * 2] == left[i]);
        assert(out_i32[i * 2 + 1] == right[i]);
    }

    var out_f32: f32[16] = [0.0; 16];
    let res_f = dec.decode_frame_f32(w.buf[0..w.len], out_f32);
    assert(res_f.err.ok());
    assert(approx_f32(out_f32[0], -1.0, 1e-6));
    assert(approx_f32(out_f32[1], 8388607.0 / 8388608.0, 1e-6));
    assert(approx_f32(out_f32[2], -0.5, 1e-6));
    assert(approx_f32(out_f32[3], 0.5, 1e-6));
    assert(approx_f32(out_f32[6], 0.0, 1e-6));
    assert(approx_f32(out_f32[7], 0.0, 1e-6));
}

fn test_fixed_predictors_and_rice() {
    let block_size: i64 = 16;
    let samples: i32[16] = [
        100, 112, 128, 150, 175, 198, 210, 205,
        180, 140, 85, 20, -45, -110, -160, -195,
    ];

    // Test all FIXED orders 0..4 with both Rice method 0 and Rice method 1 + p_order 0 and 1.
    for order in 0..5 {
        var residuals: i32[16] = [0; 16];
        for i in order..block_size {
            let s: i64 = samples[i];
            var pred: i64 = 0;
            if order == 1 {
                pred = samples[i - 1];
            } else if order == 2 {
                pred = 2 * (samples[i - 1] as i64) - samples[i - 2];
            } else if order == 3 {
                pred = 3 * (samples[i - 1] as i64) - 3 * (samples[i - 2] as i64) + samples[i - 3];
            } else if order == 4 {
                pred = 4 * (samples[i - 1] as i64) - 6 * (samples[i - 2] as i64)
                    + 4 * (samples[i - 3] as i64) - samples[i - 4];
            }
            residuals[i] = (s - pred) as! i32;
        }

        let method:     u32 = if (order & 1) == 0 { 0 } else { 1 };
        let p_order:    u32 = if order <= 2 { 1 } else { 0 };
        let rice_param: u32 = if method == 0 { 3 } else { 5 };

        var w = TestBitWriter { .. };
        bw_write_frame_header(w, block_size, 10, 0, 4, order as! u64);
        let sub_type: u64 = (8 + order) as! u64;
        bw_write_bits(w, sub_type << 1, 8);
        for i in 0..order {
            bw_write_signed(w, samples[i], 16);
        }
        bw_write_rice_residuals(w, residuals, block_size, order, method, p_order, rice_param);
        bw_finish_frame(w, 0);

        var dec = kometa_codec::FlacDecoder { .. };
        var out_i32: i32[16] = [0; 16];
        let res = dec.decode_frame_i32(w.buf[0..w.len], out_i32);
        assert(res.err.ok());
        assert(res.bytes_consumed == w.len);
        assert(res.frames_written == block_size);
        for i in 0..block_size {
            assert(out_i32[i] == samples[i]);
        }
    }

    // Test Rice escape partition (`param == 15` in method 0) with 2 partitions:
    // partition 0 uses raw 9-bit signed residuals, partition 1 uses raw_bps == 0 (all zero residuals).
    var w_esc = TestBitWriter { .. };
    bw_write_frame_header(w_esc, 16, 10, 0, 4, 7);
    // FIXED order 1 (sub_type = 9 -> 0x12)
    bw_write_bits(w_esc, 9 << 1, 8);
    bw_write_signed(w_esc, 50, 16); // warmup s[0] = 50
    // Residual header: method 0, p_order 1 (2 partitions of 8 samples each)
    bw_write_bits(w_esc, 0, 2);
    bw_write_bits(w_esc, 1, 4);
    // Partition 0 (7 residuals): escape param 15, raw_bps = 9
    bw_write_bits(w_esc, 15, 4);
    bw_write_bits(w_esc, 9, 5);
    let esc_res: i32[7] = [10, -20, 35, -15, 0, 40, -10];
    for i in 0..7 {
        bw_write_signed(w_esc, esc_res[i], 9);
    }
    // Partition 1 (8 residuals): escape param 15, raw_bps = 0 (all zeros -> flat hold!)
    bw_write_bits(w_esc, 15, 4);
    bw_write_bits(w_esc, 0, 5);
    bw_finish_frame(w_esc, 0);

    var dec_esc = kometa_codec::FlacDecoder { .. };
    var out_esc: i32[16] = [0; 16];
    let res_esc = dec_esc.decode_frame_i32(w_esc.buf[0..w_esc.len], out_esc);
    assert(res_esc.err.ok());
    assert(res_esc.bytes_consumed == w_esc.len);

    let expected_esc: i32[16] = [
        50, 60, 40, 75, 60, 60, 100, 90,
        90, 90, 90, 90, 90, 90, 90, 90,
    ];
    for i in 0..16 {
        assert(out_esc[i] == expected_esc[i]);
    }
}

fn test_lpc_and_wasted_bits() {
    let block_size: i64 = 16;
    // All samples are exact multiples of 4 (wasted = 2 bits).
    let expected: i32[16] = [
        40, 84, 120, 144, 152, 136, 96, 36,
        -32, -100, -156, -188, -184, -148, -84, -12,
    ];

    // Subcase A: LPC order 2, wasted = 2, positive + negative coefficients, qlp_shift = 4.
    {
        let order:     i64    = 2;
        let wasted:    i32    = 2;
        let qlp_prec:  i32    = 8;
        let qlp_shift: i32    = 4;
        let coefs:     i32[2] = [24, -10]; // 1.5 * s[i-1] - 0.625 * s[i-2]

        var shifted: i32[16] = [0; 16];
        for i in 0..block_size {
            shifted[i] = expected[i] >> wasted;
        }
        var residuals: i32[16] = [0; 16];
        for i in order..block_size {
            let sum: i64 = (coefs[0] as i64) * shifted[i - 1]
                + (coefs[1] as i64) * shifted[i - 2];
            let pred: i64 = sum >> qlp_shift;
            residuals[i] = (shifted[i] - pred) as! i32;
        }

        var w = TestBitWriter { .. };
        bw_write_frame_header(w, block_size, 10, 0, 4, 10);
        // Subframe header: type = 31 + 2 = 33, wasted_flag = 1
        bw_write_bits(w, ((33 as u64) << 1) | 1, 8);
        // wasted = 2 -> unary zeros = 1 ("01")
        bw_write_unary(w, 1);
        // eff_bps = 16 - 2 = 14
        for i in 0..order {
            bw_write_signed(w, shifted[i], 14);
        }
        bw_write_bits(w, (qlp_prec - 1) as! u64, 4);
        bw_write_signed(w, qlp_shift, 5);
        for j in 0..order {
            bw_write_signed(w, coefs[j], qlp_prec);
        }
        bw_write_rice_residuals(w, residuals, block_size, order, 0, 0, 3);
        bw_finish_frame(w, 0);

        var dec = kometa_codec::FlacDecoder { .. };
        var out_i32: i32[16] = [0; 16];
        let res = dec.decode_frame_i32(w.buf[0..w.len], out_i32);
        assert(res.err.ok());
        assert(res.bytes_consumed == w.len);
        for i in 0..block_size {
            assert(out_i32[i] == expected[i]);
        }
    }

    // Subcase B: LPC order 4, wasted = 2, mixed-sign QLP coefficients, qlp_shift = 6.
    {
        let order:     i64    = 4;
        let wasted:    i32    = 2;
        let qlp_prec:  i32    = 10;
        let qlp_shift: i32    = 6;
        let coefs:     i32[4] = [96, -48, 20, -4];

        var shifted: i32[16] = [0; 16];
        for i in 0..block_size {
            shifted[i] = expected[i] >> wasted;
        }
        var residuals: i32[16] = [0; 16];
        for i in order..block_size {
            var sum: i64 = 0;
            for j in 0..order {
                sum += (coefs[j] as i64) * shifted[i - 1 - j];
            }
            let pred: i64 = sum >> qlp_shift;
            residuals[i] = (shifted[i] - pred) as! i32;
        }

        var w = TestBitWriter { .. };
        bw_write_frame_header(w, block_size, 10, 0, 4, 11);
        // Subframe header: type = 31 + 4 = 35, wasted_flag = 1
        bw_write_bits(w, ((35 as u64) << 1) | 1, 8);
        bw_write_unary(w, 1); // wasted = 2
        for i in 0..order {
            bw_write_signed(w, shifted[i], 14);
        }
        bw_write_bits(w, (qlp_prec - 1) as! u64, 4);
        bw_write_signed(w, qlp_shift, 5);
        for j in 0..order {
            bw_write_signed(w, coefs[j], qlp_prec);
        }
        bw_write_rice_residuals(w, residuals, block_size, order, 1, 0, 4);
        bw_finish_frame(w, 0);

        var dec = kometa_codec::FlacDecoder { .. };
        var out_i32: i32[16] = [0; 16];
        let res = dec.decode_frame_i32(w.buf[0..w.len], out_i32);
        assert(res.err.ok());
        assert(res.bytes_consumed == w.len);
        for i in 0..block_size {
            assert(out_i32[i] == expected[i]);
        }

        var out_f32: f32[16] = [0.0; 16];
        let res_f = dec.decode_frame_f32(w.buf[0..w.len], out_f32);
        assert(res_f.err.ok());
        assert(approx_f32(out_f32[0], expected[0] / 32768.0, 1e-6));
        assert(approx_f32(out_f32[11], expected[11] / 32768.0, 1e-6));
    }
}

fn test_stereo_decorrelation_modes() {
    let block_size: i64 = 8;
    // Deliberately include odd and even differences, positive, negative, and extreme 16-bit edges
    // where `side = left - right` requires 17 bits (`bps + 1`).
    let left:  i32[8] = [32767, -32768, 5, -5, -3, 4, 1001, -2047];
    let right: i32[8] = [-32768, 32767, 2, -2, 4, -2, -1000, -2048];

    let modes: u8[4] = [1, 8, 9, 10]; // Independent, LeftSide, RightSide, MidSide
    for m_idx in 0..4 {
        let mode = modes[m_idx];
        var ch0:  i32[8] = [0; 8];
        var ch1:  i32[8] = [0; 8];
        var bps0: i32    = 16;
        var bps1: i32    = 16;

        for i in 0..block_size {
            let l: i64 = left[i];
            let r: i64 = right[i];
            if mode == 1 {
                ch0[i] = left[i];
                ch1[i] = right[i];
            } else if mode == 8 {
                ch0[i] = left[i];
                ch1[i] = (l - r) as! i32;
                bps1 = 17;
            } else if mode == 9 {
                ch0[i] = (l - r) as! i32;
                ch1[i] = right[i];
                bps0 = 17;
            } else {
                ch0[i] = ((l + r) >> 1) as! i32;
                ch1[i] = (l - r) as! i32;
                bps1 = 17;
            }
        }

        var w = TestBitWriter { .. };
        bw_write_frame_header(w, block_size, 10, mode, 4, m_idx as! u64);
        // Channel 0: VERBATIM
        bw_write_bits(w, 0x02, 8);
        for i in 0..block_size {
            bw_write_signed(w, ch0[i], bps0);
        }
        // Channel 1: VERBATIM
        bw_write_bits(w, 0x02, 8);
        for i in 0..block_size {
            bw_write_signed(w, ch1[i], bps1);
        }
        bw_finish_frame(w, 0);

        var dec = kometa_codec::FlacDecoder { .. };
        var out_i32: i32[16] = [0; 16];
        let res = dec.decode_frame_i32(w.buf[0..w.len], out_i32);
        assert(res.err.ok());
        assert(res.bytes_consumed == w.len);
        assert(res.frames_written == block_size);
        for i in 0..block_size {
            assert(out_i32[i * 2] == left[i]);
            assert(out_i32[i * 2 + 1] == right[i]);
        }

        var out_f32: f32[16] = [0.0; 16];
        let res_f = dec.decode_frame_f32(w.buf[0..w.len], out_f32);
        assert(res_f.err.ok());
        assert(approx_f32(out_f32[1], -1.0, 1e-6));
        assert(approx_f32(out_f32[2], -1.0, 1e-6));
    }
}

fn test_fail_closed_errors() {
    // Build one valid mono 16-bit CONSTANT frame to mutate for negative tests.
    var w = TestBitWriter { .. };
    bw_write_frame_header(w, 8, 10, 0, 4, 0);
    bw_write_bits(w, 0x00, 8);
    bw_write_signed(w, 1234, 16);
    bw_finish_frame(w, 0);

    var dec = kometa_codec::FlacDecoder { .. };
    var out_i32: i32[8] = [0; 8];
    var out_f32: f32[8] = [0.0; 8];

    // 1. Corrupted CRC-8 (header byte 6 in our 7-byte header)
    var bad_crc8: u8[32] = [0; 32];
    for i in 0..w.len {
        bad_crc8[i] = w.buf[i];
    }
    bad_crc8[6] ^= 0xFF;
    let r1 = dec.decode_frame_i32(bad_crc8[0..w.len], out_i32);
    assert(r1.err == kometa_codec::CodecError.ChecksumMismatch);
    assert(r1.bytes_consumed == 0 && r1.frames_written == 0);

    // 2. Corrupted CRC-16 (last byte of frame)
    var bad_crc16: u8[32] = [0; 32];
    for i in 0..w.len {
        bad_crc16[i] = w.buf[i];
    }
    bad_crc16[w.len - 1] ^= 0x01;
    let r2 = dec.decode_frame_i32(bad_crc16[0..w.len], out_i32);
    assert(r2.err == kometa_codec::CodecError.ChecksumMismatch);

    // 3. Invalid sync code
    var bad_sync: u8[32] = [0; 32];
    for i in 0..w.len {
        bad_sync[i] = w.buf[i];
    }
    bad_sync[0] = 0x00;
    let r3 = dec.decode_frame_i32(bad_sync[0..w.len], out_i32);
    assert(r3.err == kometa_codec::CodecError.InvalidMagic);

    // 4. Reserved sample size code (ss_code = 3 and 7)
    var bad_ss = TestBitWriter { .. };
    bw_write_frame_header(bad_ss, 8, 10, 0, 3, 0);
    let r4 = dec.decode_frame_i32(bad_ss.buf[0..bad_ss.len], out_i32);
    assert(r4.err == kometa_codec::CodecError.ReservedField);

    var bad_ss7 = TestBitWriter { .. };
    bw_write_frame_header(bad_ss7, 8, 10, 0, 7, 0);
    let r4b = dec.decode_frame_i32(bad_ss7.buf[0..bad_ss7.len], out_i32);
    assert(r4b.err == kometa_codec::CodecError.ReservedField);

    // 5. Unsupported channel layout (7 channels -> ch_assign = 6; reserved -> ch_assign = 11)
    var bad_ch = TestBitWriter { .. };
    bw_write_frame_header(bad_ch, 8, 10, 6, 4, 0);
    let r5 = dec.decode_frame_i32(bad_ch.buf[0..bad_ch.len], out_i32);
    assert(r5.err == kometa_codec::CodecError.UnsupportedChannelLayout);

    var bad_ch_res = TestBitWriter { .. };
    bw_write_frame_header(bad_ch_res, 8, 10, 11, 4, 0);
    let r5b = dec.decode_frame_i32(bad_ch_res.buf[0..bad_ch_res.len], out_i32);
    assert(r5b.err == kometa_codec::CodecError.UnsupportedChannelLayout);

    // 6. Truncated frame (both header and body/CRC-16)
    let r6a = dec.decode_frame_i32(w.buf[0..4], out_i32);
    assert(r6a.err == kometa_codec::CodecError.NeedMoreInput);
    let r6b = dec.decode_frame_i32(w.buf[0..w.len - 1], out_i32);
    assert(r6b.err == kometa_codec::CodecError.NeedMoreInput);

    // 7. OutputBufferTooSmall for both i32 and f32 decoders
    var small_i32: i32[4] = [0; 4];
    let r7a = dec.decode_frame_i32(w.buf[0..w.len], small_i32);
    assert(r7a.err == kometa_codec::CodecError.OutputBufferTooSmall);

    var small_f32: f32[4] = [0.0; 4];
    let r7b = dec.decode_frame_f32(w.buf[0..w.len], small_f32);
    assert(r7b.err == kometa_codec::CodecError.OutputBufferTooSmall);

    // Sanity check valid frame still decodes into full f32 buffer
    let r_ok = dec.decode_frame_f32(w.buf[0..w.len], out_f32);
    assert(r_ok.err.ok());
}

fn test_high_rate_8192_block_size() {
    // RFC 9639 >48 kHz subset: 96 kHz stereo 24-bit with 8192-sample blocks (`bs_code = 13`).
    var w = TestBitWriter { .. };
    bw_push_byte(w, 'f');
    bw_push_byte(w, 'L');
    bw_push_byte(w, 'a');
    bw_push_byte(w, 'C');
    bw_push_byte(w, 0x80);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 34);
    bw_write_bits(w, 8192, 16);
    bw_write_bits(w, 8192, 16);
    bw_write_bits(w, 16, 24);
    bw_write_bits(w, 64, 24);
    bw_write_bits(w, 96000, 20);
    bw_write_bits(w, 1, 3);  // 2 ch
    bw_write_bits(w, 23, 5); // 24-bit
    bw_write_bits(w, 8192, 36);
    for _ in 0..16 {
        bw_push_byte(w, 0x00);
    }

    var dec = kometa_codec::FlacDecoder { .. };
    let frame_off, herr = dec.parse_stream_header(w.buf[0..w.len]);
    assert(herr.ok());
    assert(dec.stream_info.max_block_size == 8192);
    assert(dec.stream_info.sample_rate == 96000);
    assert(dec.stream_info.bits_per_sample == 24);

    // Build one 8192-sample frame (`bs_code = 13`, `sr_code = 11` = 96 kHz, stereo, 24-bit) with CONSTANT subframes.
    let f_start = w.len;
    bw_push_byte(w, 0xFF);
    bw_push_byte(w, 0xF8);
    bw_push_byte(w, (13 << 4) | 11);
    bw_push_byte(w, (1 << 4) | (6 << 1));
    bw_write_utf8_num(w, 0);
    let crc8 = kometa_codec::flac_crc8(w.buf[f_start..w.len]);
    bw_push_byte(w, crc8);

    // Ch 0 CONSTANT = +4194304 (+0.5); Ch 1 CONSTANT = -4194304 (-0.5)
    bw_write_bits(w, 0x00, 8);
    bw_write_signed(w, 4194304, 24);
    bw_write_bits(w, 0x00, 8);
    bw_write_signed(w, -4194304, 24);
    bw_finish_frame(w, f_start);

    var out_f32: f32[16384] = [0.0; 16384];
    let res = dec.decode_frame_f32(w.buf[frame_off..w.len], out_f32[..]);
    assert(res.err.ok());
    assert(res.frames_written == 8192);
    assert(approx_f32(out_f32[0], 0.5, 1e-6));
    assert(approx_f32(out_f32[1], -0.5, 1e-6));
    assert(approx_f32(out_f32[16382], 0.5, 1e-6));
    assert(approx_f32(out_f32[16383], -0.5, 1e-6));

    // 6-ch @ 8192 exceeds `FLAC_CH_BUF_CAP` (34560) and fails closed with `UnsupportedBlockSize`.
    var too_big = TestBitWriter { .. };
    bw_push_byte(too_big, 'f');
    bw_push_byte(too_big, 'L');
    bw_push_byte(too_big, 'a');
    bw_push_byte(too_big, 'C');
    bw_push_byte(too_big, 0x80);
    bw_push_byte(too_big, 0x00);
    bw_push_byte(too_big, 0x00);
    bw_push_byte(too_big, 34);
    bw_write_bits(too_big, 8192, 16);
    bw_write_bits(too_big, 8192, 16);
    bw_write_bits(too_big, 16, 24);
    bw_write_bits(too_big, 64, 24);
    bw_write_bits(too_big, 96000, 20);
    bw_write_bits(too_big, 5, 3); // 6 ch
    bw_write_bits(too_big, 23, 5);
    bw_write_bits(too_big, 8192, 36);
    for _ in 0..16 {
        bw_push_byte(too_big, 0x00);
    }
    let _, err_big = dec.parse_stream_header(too_big.buf[0..too_big.len]);
    assert(err_big == kometa_codec::CodecError.UnsupportedBlockSize);
}

fn test_fixed_order2_extreme_wrap() {
    var buf: i32[4] = [0, -1097351993, 0, 0];
    kometa_codec::flac_restore_fixed(buf[..], 4, 2);
    let v: i64 = -1097351993;
    assert(buf[2] == ((2 * v) as! i32));
}

fn test_streaminfo_md5() {
    // 1. RFC 1321 MD5("abc") == 900150983cd24fb0d6963f7d28e17f72.
    var md5_st = kometa_codec::FlacMd5State { .. };
    kometa_codec::flac_md5_update(md5_st, "abc");
    let abc_dig = kometa_codec::flac_md5_finalize(md5_st);
    let abc_exp: u8[16] = [
        0x90, 0x01, 0x50, 0x98, 0x3C, 0xD2, 0x4F, 0xB0,
        0xD6, 0x96, 0x3F, 0x7D, 0x28, 0xE1, 0x7F, 0x72,
    ];
    for i in 16 {
        assert(abc_dig[i] == abc_exp[i]);
    }

    // 2. Real 16-sample mono 16-bit CONSTANT(+1000) FLAC stream with exact non-zero STREAMINFO MD5.
    var w = TestBitWriter { .. };
    bw_push_byte(w, 'f');
    bw_push_byte(w, 'L');
    bw_push_byte(w, 'a');
    bw_push_byte(w, 'C');
    bw_push_byte(w, 0x80);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 0x00);
    bw_push_byte(w, 34);
    bw_write_bits(w, 16, 16);
    bw_write_bits(w, 16, 16);
    bw_write_bits(w, 0, 24);
    bw_write_bits(w, 0, 24);
    bw_write_bits(w, 44100, 20);
    bw_write_bits(w, 0, 3);  // 1 ch
    bw_write_bits(w, 15, 5); // 16-bit
    bw_write_bits(w, 16, 36);
    let expected_pcm_md5: u8[16] = [
        0xFC, 0xEE, 0x6C, 0xB8, 0xA9, 0xBC, 0xC1, 0x70,
        0x6A, 0x67, 0x12, 0x8D, 0x1C, 0x4F, 0x59, 0xB4,
    ];
    for i in 16 {
        bw_push_byte(w, expected_pcm_md5[i]);
    }
    let f_start = w.len;
    bw_write_frame_header(w, 16, 9, 0, 4, 0);
    bw_write_bits(w, 0x00, 8); // CONSTANT subframe
    bw_write_signed(w, 1000, 16);
    bw_finish_frame(w, f_start);

    var dec = kometa_codec::FlacDecoder { .. };
    let off, herr = dec.parse_stream_header(w.buf[0..w.len]);
    assert(herr.ok());
    dec.enable_md5();
    var out_i32: i32[16] = [0; 16];
    let res = dec.decode_frame_i32(w.buf[off..w.len], out_i32[..]);
    assert(res.err.ok() && res.frames_written == 16);
    assert(dec.verify_md5());

    // 3. Corrupt STREAMINFO MD5 -> verify_md5 fails; all-zero unset MD5 -> verify_md5 passes.
    dec.stream_info.md5[0] ^= 1;
    assert(!dec.verify_md5());
    for i in 16 {
        dec.stream_info.md5[i] = 0;
    }
    assert(dec.verify_md5());
}

fn main() {
    test_crc_vectors();
    test_stream_header_metadata();
    test_constant_mono_16bit();
    test_verbatim_stereo_24bit();
    test_fixed_predictors_and_rice();
    test_lpc_and_wasted_bits();
    test_stereo_decorrelation_modes();
    test_fail_closed_errors();
    test_high_rate_8192_block_size();
    test_fixed_order2_extreme_wrap();
    test_streaminfo_md5();
    print("codec flac tests ok\n");
}

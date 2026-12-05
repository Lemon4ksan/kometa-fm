// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 6716 / RFC 7845 Ogg Opus decoder (SILK, Hybrid, and CELT, 48 kHz mono/stereo).
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, UFCS method API.
namespace kometa_codec;

import std;
import .types;
import .ogg_packet;
import .opus_ec;
import .opus_tables;
import .opus_celt;
import .opus_silk;

const OPUS_SAMPLE_RATE:       u32 = 48000;
const OPUS_MAX_PACKET_FRAMES: i64 = 48;
const OPUS_MAX_PCM_FRAMES:    i64 = 5760; // 120 ms at 48 kHz
const OPUS_HYBRID_DELAY_48K:  i64 = 120;  // 2.5 ms alignment buffer for Hybrid SILK+CELT

// Parsed RFC 7845 `OpusHead` BOS identification header.
struct OpusHead {
    version:           u8  = 0,
    channels:          u8  = 0,
    pre_skip:          u16 = 0,
    input_sample_rate: u32 = 0,
    output_gain_q8:    i16 = 0,
    mapping_family:    u8  = 0,
}

// Decoded RFC 6716 Section 3.1 TOC configuration.
struct OpusTocInfo {
    mode:       i32 = 0, // 0 = SILK, 1 = Hybrid, 2 = CELT
    fs_khz:     i64 = 16,
    frame_ms:   i64 = 20,
    frame_size: i64 = 960,
    celt_end:   i64 = 21,
    coded_ch:   i64 = 1,
    count_code: u8  = 0,
}

// Stateful zero-allocation RFC 7845 Ogg Opus streaming decoder (pass by `OggOpusDecoder&`).
struct OggOpusDecoder {
    ogg:            OggPacketReader = OggPacketReader { .. },
    head:           OpusHead        = OpusHead { .. },
    celt:           OpusCeltState   = OpusCeltState { .. },
    silk:           OpusSilkState   = OpusSilkState { .. },
    skip_remaining: i64             = 0,
    gain_linear:    f32             = 1.0,
    headers_parsed: bool            = false,
    hybrid_delay:   f32[240]        = [0.0; 240], // 120 samples x 2 ch
}

// Resets Ogg packet reader, CELT, SILK, `pre_skip`, and Hybrid delay buffers.
fn reset(dec: OggOpusDecoder&) {
    dec.ogg.reset();
    dec.celt.reset();
    dec.silk.reset();
    dec.skip_remaining = 0;
    dec.gain_linear = 1.0;
    dec.headers_parsed = false;
    for i in 240 {
        dec.hybrid_delay[i] = 0.0;
    }
}

// Returns unified `AudioStreamInfo` (always 48000 Hz per RFC 7845).
fn to_audio_info(dec: const OggOpusDecoder&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.OggOpus,
        sample_rate:     OPUS_SAMPLE_RATE,
        channels:        dec.head.channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Decodes RFC 6716 Table 2 TOC byte (`config` 0..31, stereo bit, frame count code 0..3).
fn opus_parse_toc(toc: u8) -> OpusTocInfo {
    let cfg: i32 = ((toc >> 3) & 0x1F);
    var info = OpusTocInfo {
        coded_ch:   if (toc & 0x04) != 0 { 2 } else { 1 },
        count_code: toc & 0x03,
        ..
    };

    if cfg < 12 {
        // SILK-only: NB (0..3), MB (4..7), WB (8..11).
        info.mode = 0;
        let bw = cfg >> 2;
        info.fs_khz = if bw == 0 { 8 } else if bw == 1 { 12 } else { 16 };
        let f_code = cfg & 3;
        info.frame_ms = if f_code == 0 { 10 } else if f_code == 1 { 20 } else if f_code == 2 { 40 } else { 60 };
        info.frame_size = info.frame_ms * 48;
        info.celt_end = 0;
    } else if cfg < 16 {
        // Hybrid: SWB (12..13), FB (14..15); 10 ms or 20 ms.
        info.mode = 1;
        info.fs_khz = 16;
        info.frame_ms = if (cfg & 1) == 0 { 10 } else { 20 };
        info.frame_size = info.frame_ms * 48;
        info.celt_end = if cfg < 14 { 19 } else { 21 };
    } else {
        // CELT-only: NB (16..19), WB (20..23), SWB (24..27), FB (28..31); 2.5/5/10/20 ms.
        info.mode = 2;
        let bw = (cfg - 16) >> 2;
        info.celt_end = if bw == 0 { 13 } else if bw == 1 { 17 } else if bw == 2 { 19 } else { 21 };
        let f_code = cfg & 3;
        info.frame_size = if f_code == 0 { 120 } else if f_code == 1 { 240 } else if f_code == 2 { 480 } else { 960 };
        info.frame_ms = info.frame_size / 48;
    }
    return info;
}

// Parses RFC 7845 `OpusHead` and `OpusTags` packets from `src`.
//
// Example:
//   var dec = OggOpusDecoder { .. };
//   let err = dec.parse_headers(ogg_bytes);
fn parse_headers(dec: OggOpusDecoder&, src: const u8[:]) -> CodecError {
    dec.reset();

    // Packet 1: `OpusHead` (>= 19 bytes).
    let pkt1, e1 = dec.ogg.next_packet(src);
    if !e1.ok() {
        return e1;
    }
    guard pkt1.len >= 19 else { return CodecError.InvalidHeader; }
    let p1 = dec.ogg.pkt_buf[..pkt1.len];
    guard p1[0] == 'O' && p1[1] == 'p' && p1[2] == 'u' && p1[3] == 's' &&
          p1[4] == 'H' && p1[5] == 'e' && p1[6] == 'a' && p1[7] == 'd' else {
        return CodecError.InvalidMagic;
    }
    let ver = p1[8];
    guard (ver & 0xF0) == 0 else { return CodecError.UnsupportedFormat; }
    let ch = p1[9];
    guard ch == 1 || ch == 2 else { return CodecError.UnsupportedChannelLayout; }
    let pre_skip = codec_read_le_u16(p1, 10);
    let in_sr = codec_read_le_u32(p1, 12);
    let gain_raw = codec_read_le_u16(p1, 16) as! i16;
    let map_fam = p1[18];
    guard map_fam == 0 else { return CodecError.UnsupportedChannelLayout; }

    dec.head = OpusHead {
        version:           ver,
        channels:          ch,
        pre_skip:          pre_skip,
        input_sample_rate: in_sr,
        output_gain_q8:    gain_raw,
        mapping_family:    map_fam,
    };
    dec.skip_remaining = pre_skip;
    // 10^(gain_q8 / (256 * 20)) = 2^(log2(10) * gain_q8 / 5120).
    let log2_gain: f32 = (gain_raw * 3.321928094887362) / 5120.0;
    dec.gain_linear = if gain_raw == 0 { 1.0 } else { opus_exp2_f32(log2_gain) };

    // Packet 2: `OpusTags`.
    let pkt2, e2 = dec.ogg.next_packet(src);
    if !e2.ok() {
        return e2;
    }
    guard pkt2.len >= 8 else { return CodecError.InvalidHeader; }
    let p2 = dec.ogg.pkt_buf[..pkt2.len];
    guard p2[0] == 'O' && p2[1] == 'p' && p2[2] == 'u' && p2[3] == 's' &&
          p2[4] == 'T' && p2[5] == 'a' && p2[6] == 'g' && p2[7] == 's' else {
        return CodecError.InvalidHeader;
    }

    dec.headers_parsed = true;
    return CodecError.None;
}

// Parses RFC 6716 Section 3.2 frame-length coding (1 or 2 bytes) at `pos`.
fn opus_parse_frame_len(pkt: const u8[:], pos: i64&) -> i64, bool {
    guard pos < pkt.len else { return 0, false; }
    let b0: i64 = pkt[pos];
    pos += 1;
    if b0 < 252 {
        return b0, true;
    }
    guard pos < pkt.len else { return 0, false; }
    let b1: i64 = pkt[pos];
    pos += 1;
    return b1 * 4 + b0, true;
}

// Decodes one individual Opus frame payload (SILK, Hybrid, or CELT) into `out_pcm`.
fn opus_decode_single_frame(
    dec:     OggOpusDecoder&,
    toc:     const OpusTocInfo&,
    frame:   const u8[:],
    out_pcm: f32[:],
) -> CodecError {
    let ch: i64 = dec.head.channels;
    let nsamp = toc.frame_size * ch;
    guard out_pcm.len >= nsamp else { return CodecError.OutputBufferTooSmall; }

    if frame.len == 0 {
        for i in nsamp {
            out_pcm[i] = 0.0;
        }
        return CodecError.None;
    }

    var ec = OpusRangeDec {};
    ec.ec_init(frame);

    if toc.mode == 0 {
        // SILK-only.
        return silk_decode_frame(dec.silk, ec, frame, toc.fs_khz, toc.frame_ms, ch, toc.coded_ch, out_pcm);
    }

    if toc.mode == 2 {
        // CELT-only.
        return celt_decode_frame(dec.celt, ec, frame, toc.frame_size, ch, toc.coded_ch, 0, toc.celt_end, out_pcm);
    }

    // Hybrid mode: SILK (bands 0..16, 16 kHz -> 48 kHz) + CELT (bands 17..end, 48 kHz) summed.
    var silk_pcm: f32[1920] = [0.0; 1920];
    var celt_pcm: f32[1920] = [0.0; 1920];

    let serr = silk_decode_frame(dec.silk, ec, frame, 16, toc.frame_ms, ch, toc.coded_ch, silk_pcm[..]);
    if !serr.ok() {
        return serr;
    }

    // RFC 6716 Section 4.2.6 / libopus `opus_decoder.c`: Hybrid frames carry an optional CELT redundancy flag.
    let total_bits: i32 = (ec.buf_len as! i32) * 8;
    var redundancy: i32 = 0;
    if ec.ec_tell() + 37 <= total_bits {
        redundancy = ec.ec_dec_bit_logp(frame, 12);
    }
    if redundancy != 0 {
        let celt_to_silk = ec.ec_dec_bit_logp(frame, 1);
        let _ = celt_to_silk;
        let _ = ec.ec_dec_uint(frame, 256);
    }

    let cerr = celt_decode_frame(dec.celt, ec, frame, toc.frame_size, ch, toc.coded_ch, 17, toc.celt_end, celt_pcm[..]);
    if !cerr.ok() {
        return cerr;
    }

    for i in nsamp {
        out_pcm[i] = silk_pcm[i] + celt_pcm[i];
    }
    return CodecError.None;
}

// Decodes one raw RFC 6716 Opus packet (1..48 packed frames) into interleaved 48 kHz `out_pcm`.
fn decode_raw_packet(dec: OggOpusDecoder&, pkt: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard pkt.len >= 1 else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }
    let ch: i64 = if dec.head.channels > 0 { dec.head.channels } else { 2 };
    let toc = opus_parse_toc(pkt[0]);

    // Fast path for single-frame packets (RFC 6716 count code 0, >99% of streams):
    // avoids zero-initializing 768 bytes of `frame_offs`/`frame_lens` arrays on stack.
    if toc.count_code == 0 {
        let ferr = opus_decode_single_frame(dec, toc, pkt[1..pkt.len], out_pcm);
        if !ferr.ok() {
            return DecodeResult { err: ferr };
        }
        return DecodeResult {
            bytes_consumed: pkt.len,
            frames_written: toc.frame_size,
            err:            CodecError.None,
        };
    }

    var frame_offs: i64[48] = [0; 48];
    var frame_lens: i64[48] = [0; 48];
    var n_frames:   i64     = 0;

    if toc.count_code == 1 {
        let body = pkt.len - 1;
        guard (body & 1) == 0 else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        let half = body >> 1;
        n_frames = 2;
        frame_offs[0] = 1;
        frame_lens[0] = half;
        frame_offs[1] = 1 + half;
        frame_lens[1] = half;
    } else if toc.count_code == 2 {
        var pos: i64 = 1;
        let l0, ok0 = opus_parse_frame_len(pkt, pos);
        guard ok0 && pos + l0 <= pkt.len else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        n_frames = 2;
        frame_offs[0] = pos;
        frame_lens[0] = l0;
        frame_offs[1] = pos + l0;
        frame_lens[1] = pkt.len - (pos + l0);
    } else {
        // Code 3: arbitrary frame count (1..48), CBR or VBR, optional padding.
        guard pkt.len >= 2 else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        let fb = pkt[1];
        let is_vbr = (fb & 0x80) != 0;
        let has_pad = (fb & 0x40) != 0;
        let cnt: i64 = (fb & 0x3F);
        guard cnt >= 1 && cnt <= OPUS_MAX_PACKET_FRAMES else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        var pos:       i64 = 2;
        var pad_bytes: i64 = 0;
        if has_pad {
            loop {
                guard pos < pkt.len else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
                let pb: i64 = pkt[pos];
                pos += 1;
                if pb == 255 {
                    pad_bytes += 254;
                } else {
                    pad_bytes += pb;
                    break;
                }
            }
        }
        let end_pos = pkt.len - pad_bytes;
        guard end_pos >= pos else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
        n_frames = cnt;
        if !is_vbr {
            let body = end_pos - pos;
            guard body % cnt == 0 else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
            let fl = body / cnt;
            for i in cnt {
                frame_offs[i] = pos + i * fl;
                frame_lens[i] = fl;
            }
        } else {
            var used: i64 = 0;
            for i in (cnt - 1) {
                let fl, ok = opus_parse_frame_len(pkt, pos);
                guard ok else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
                frame_lens[i] = fl;
                used += fl;
            }
            guard pos + used <= end_pos else { return DecodeResult { err: CodecError.CorruptedBitstream }; }
            frame_lens[cnt - 1] = end_pos - (pos + used);
            var cur = pos;
            for i in cnt {
                frame_offs[i] = cur;
                cur += frame_lens[i];
            }
        }
    }

    let total_frames = n_frames * toc.frame_size;
    guard out_pcm.len >= total_frames * ch else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    for i in n_frames {
        let f_off = frame_offs[i];
        let f_len = frame_lens[i];
        let dst_off = i * toc.frame_size * ch;
        let ferr = opus_decode_single_frame(dec, toc, pkt[f_off..f_off + f_len], out_pcm[dst_off..dst_off + toc.frame_size * ch]);
        if !ferr.ok() {
            return DecodeResult { err: ferr };
        }
    }

    if dec.gain_linear != 1.0 {
        for i in (total_frames * ch) {
            out_pcm[i] *= dec.gain_linear;
        }
    }

    return DecodeResult {
        bytes_consumed: pkt.len,
        frames_written: total_frames,
        err:            CodecError.None,
    };
}

// Reads and decodes the next Ogg Opus audio packet, automatically trimming `pre_skip` samples.
//
// Example:
//   let res = dec.decode_packet(ogg_bytes, pcm_buf);
fn decode_packet(dec: OggOpusDecoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard dec.headers_parsed else { return DecodeResult { err: CodecError.InvalidHeader }; }
    let pkt, perr = dec.ogg.next_packet(src);
    if !perr.ok() {
        return DecodeResult { err: perr };
    }
    let res = dec.decode_raw_packet(dec.ogg.pkt_buf[..pkt.len], out_pcm);
    if !res.err.ok() {
        return res;
    }

    if dec.skip_remaining > 0 && res.frames_written > 0 {
        let ch: i64 = dec.head.channels;
        let drop = min(dec.skip_remaining, res.frames_written);
        let keep = res.frames_written - drop;
        if keep > 0 {
            let drop_s = drop * ch;
            let keep_s = keep * ch;
            for i in keep_s {
                out_pcm[i] = out_pcm[drop_s + i];
            }
        }
        dec.skip_remaining -= drop;
        return DecodeResult {
            bytes_consumed: res.bytes_consumed,
            frames_written: keep,
            err:            CodecError.None,
        };
    }

    return res;
}

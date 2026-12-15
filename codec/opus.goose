// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 6716 / RFC 7845 Ogg Opus decoder (SILK, Hybrid, and CELT, 48 kHz, 1..6 ch).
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
const OPUS_MAX_CHANNELS:      i64 = 6;
const OPUS_MAX_STREAMS:       i64 = 6;
const OPUS_MAX_PACKET_FRAMES: i64 = 48;
const OPUS_MAX_PCM_FRAMES:    i64 = 5760; // 120 ms at 48 kHz
const OPUS_HYBRID_DELAY_48K:  i64 = 120;  // 2.5 ms alignment buffer for Hybrid SILK+CELT

// Parsed RFC 7845 `OpusHead` BOS identification header.
struct OpusHead {
    version:           u8    = 0,
    channels:          u8    = 0,
    pre_skip:          u16   = 0,
    input_sample_rate: u32   = 0,
    output_gain_q8:    i16   = 0,
    mapping_family:    u8    = 0,
    stream_count:      u8    = 1,
    coupled_count:     u8    = 0,
    channel_map:       u8[6] = [0, 1, 2, 3, 4, 5],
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
    ogg:             OggPacketReader  = OggPacketReader { .. },
    head:            OpusHead         = OpusHead { .. },
    celt:            OpusCeltState    = OpusCeltState { .. },
    silk:            OpusSilkState    = OpusSilkState { .. },
    extra_celt:      OpusCeltState[5] = [OpusCeltState { .. }; 5],
    extra_silk:      OpusSilkState[5] = [OpusSilkState { .. }; 5],
    streams_used:    i64              = 1,
    skip_remaining:  i64              = 0,
    gain_linear:     f32              = 1.0,
    headers_parsed:  bool             = false,
    frame_scratch:   f32[7536]        = [0.0; 7536], // silk(1920) + celt(1920) + red(480) + resamp(3216)
    stream_pcm:      f32[11520]       = [0.0; 11520],
    frame_offs:      i64[48]          = [0; 48],
    frame_lens:      i64[48]          = [0; 48],
    plc_tail:        f32[2880]        = [0.0; 2880],
    plc_tail_frames: i64              = 0,
    plc_loss_count:  i64              = 0,
}

fn opus_reset_streams(dec: OggOpusDecoder&) {
    dec.celt.reset();
    dec.silk.reset();
    let extra = if dec.streams_used > 1 { dec.streams_used - 1 } else { 0 };
    let lim = if extra < 5 { extra } else { 5 };
    for i in lim {
        dec.extra_celt[i].reset();
        dec.extra_silk[i].reset();
    }
    dec.plc_tail_frames = 0;
    dec.plc_loss_count = 0;
}

// Resets Ogg packet reader, CELT, SILK, and `pre_skip` state.
fn reset(dec: OggOpusDecoder&) {
    dec.ogg.reset();
    opus_reset_streams(dec);
    dec.head = OpusHead { .. };
    dec.streams_used = 1;
    dec.skip_remaining = 0;
    dec.gain_linear = 1.0;
    dec.headers_parsed = false;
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

inline fn opus_q8_gain_linear(gain_raw: i16) -> f32 {
    if gain_raw == 0 {
        return 1.0;
    }
    // 10^(gain_q8 / (256 * 20)) = 2^(log2(10) * gain_q8 / 5120).
    let log2_gain: f32 = (gain_raw * 3.321928094887362) / 5120.0;
    return opus_exp2_f32(log2_gain);
}

// Validates and installs an RFC 7845 `OpusHead` packet without modifying `dec.ogg`.
fn opus_install_head(dec: OggOpusDecoder&, p1: const u8[:]) -> CodecError {
    guard p1.len >= 19 else { return CodecError.InvalidHeader; }
    guard p1[0] == 'O' && p1[1] == 'p' && p1[2] == 'u' && p1[3] == 's' &&
          p1[4] == 'H' && p1[5] == 'e' && p1[6] == 'a' && p1[7] == 'd' else {
        return CodecError.InvalidMagic;
    }
    let ver = p1[8];
    guard (ver & 0xF0) == 0 else { return CodecError.UnsupportedFormat; }
    let ch = p1[9];
    let pre_skip = codec_read_le_u16(p1, 10);
    let in_sr = codec_read_le_u32(p1, 12);
    let gain_raw = codec_read_le_u16(p1, 16) as! i16;
    let map_fam = p1[18];

    var head = OpusHead {
        version:           ver,
        channels:          ch,
        pre_skip:          pre_skip,
        input_sample_rate: in_sr,
        output_gain_q8:    gain_raw,
        mapping_family:    map_fam,
        ..
    };

    if map_fam == 0 {
        guard ch == 1 || ch == 2 else { return CodecError.UnsupportedChannelLayout; }
        head.stream_count = 1;
        head.coupled_count = if ch == 2 { 1 } else { 0 };
        head.channel_map[0] = 0;
        head.channel_map[1] = 1;
    } else if map_fam == 1 {
        guard ch >= 1 && ch <= OPUS_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
        guard p1.len >= 21 + (ch as i64) else { return CodecError.InvalidHeader; }
        let n_streams = p1[19];
        let n_coupled = p1[20];
        guard n_streams >= 1 && n_streams <= OPUS_MAX_STREAMS && n_coupled <= n_streams else {
            return CodecError.UnsupportedChannelLayout;
        }
        let total_dec_ch: i64 = (n_streams as i64) + n_coupled;
        for c in (ch as i64) {
            let m = p1[21 + c];
            guard m == 255 || m < total_dec_ch else { return CodecError.InvalidHeader; }
            head.channel_map[c] = m;
        }
        head.stream_count = n_streams;
        head.coupled_count = n_coupled;
    } else {
        return CodecError.UnsupportedChannelLayout;
    }

    dec.head = head;
    dec.streams_used = head.stream_count;
    opus_reset_streams(dec);
    dec.skip_remaining = pre_skip;
    dec.gain_linear = opus_q8_gain_linear(gain_raw);
    return CodecError.None;
}

// Initializes `OggOpusDecoder` directly from raw WebRTC/RTP/container parameters
// without requiring a 19-byte RFC 7845 `OpusHead` header (`channels`: 1 or 2).
//
// Example:
//   let err = dec.init_raw_params(2, 48000, 312, 0);
fn init_raw_params(
    dec:               OggOpusDecoder&,
    channels:          u8,
    input_sample_rate: u32 = 48000,
    pre_skip:          u16 = 0,
    output_gain_q8:    i16 = 0,
) -> CodecError {
    guard channels == 1 || channels == 2 else {
        return CodecError.UnsupportedChannelLayout;
    }
    dec.reset();
    dec.head = OpusHead {
        version:           1,
        channels:          channels,
        pre_skip:          pre_skip,
        input_sample_rate: input_sample_rate,
        output_gain_q8:    output_gain_q8,
        mapping_family:    0,
        stream_count:      1,
        coupled_count:     if channels == 2 { 1 } else { 0 },
        channel_map:       [0, 1, 2, 3, 4, 5],
    };
    dec.streams_used = 1;
    opus_reset_streams(dec);
    dec.skip_remaining = pre_skip;
    dec.gain_linear = opus_q8_gain_linear(output_gain_q8);
    dec.headers_parsed = true;
    return CodecError.None;
}

// Initializes `OggOpusDecoder` directly from a raw `OpusHead` block (WebM `CodecPrivate` or MP4 `dOps`).
//
// Example:
//   let err = dec.init_raw_head(opus_head_bytes);
fn init_raw_head(dec: OggOpusDecoder&, head_bytes: const u8[:]) -> CodecError {
    dec.reset();
    let err = opus_install_head(dec, head_bytes);
    if !err.ok() {
        dec.reset();
        return err;
    }
    dec.headers_parsed = true;
    return CodecError.None;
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
    let herr = opus_install_head(dec, dec.ogg.pkt_buf[..pkt1.len]);
    if !herr.ok() {
        dec.reset();
        return herr;
    }

    // Packet 2: `OpusTags`.
    let pkt2, e2 = dec.ogg.next_packet(src);
    if !e2.ok() {
        dec.reset();
        return e2;
    }
    guard pkt2.len >= 8 else { return CodecError.InvalidHeader; }
    let p2 = dec.ogg.pkt_buf[..pkt2.len];
    guard p2[0] == 'O' && p2[1] == 'p' && p2[2] == 'u' && p2[3] == 's' &&
          p2[4] == 'T' && p2[5] == 'a' && p2[6] == 'g' && p2[7] == 's' else {
        dec.reset();
        return CodecError.InvalidHeader;
    }

    dec.ogg.data_start_pos = dec.ogg.safe_discard_pos();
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

// Maps Vorbis/Opus mapping-family-1 channel order `[FL, C, FR, BL, BR, LFE]` to SMPTE `[FL, FR, C, LFE, BL, BR]`.
inline fn opus_smpte_slot(out_ch: i64, vorbis_idx: i64) -> i64 {
    if out_ch == 3 || out_ch == 5 {
        if vorbis_idx == 1 { return 2; }
        if vorbis_idx == 2 { return 1; }
    } else if out_ch == 6 {
        if vorbis_idx == 1 { return 2; }
        if vorbis_idx == 2 { return 1; }
        if vorbis_idx == 3 { return 4; }
        if vorbis_idx == 4 { return 5; }
        if vorbis_idx == 5 { return 3; }
    }
    return vorbis_idx;
}

// Crossfades overlap tail/head (`in1` -> `in2`) with squared `CELT_WINDOW120` per `opus_decoder.c:smooth_fade`.
checkfree fn opus_smooth_fade(in1: const f32[:], in2: const f32[:], out: f32[:], overlap: i64, channels: i64) {
    guard overlap >= 0 && overlap <= 120 && channels >= 1 && channels <= 2 else { return; }
    if channels == 1 {
        guard in1.len >= overlap && in2.len >= overlap && out.len >= overlap else { return; }
        for i in overlap {
            let w0 = CELT_WINDOW120[i];
            let w = w0 * w0;
            out[i] = w * in2[i] + (1.0 - w) * in1[i];
        }
        return;
    }
    let need = overlap * 2;
    guard in1.len >= need && in2.len >= need && out.len >= need else { return; }
    for i in overlap {
        let w0 = CELT_WINDOW120[i];
        let w = w0 * w0;
        let i0 = i * 2;
        let i1 = i0 + 1;
        out[i0] = w * in2[i0] + (1.0 - w) * in1[i0];
        out[i1] = w * in2[i1] + (1.0 - w) * in1[i1];
    }
}

// Decodes one individual Opus frame payload (SILK, Hybrid, or CELT) into `out_pcm`.
fn opus_decode_single_frame(
    celt:       OpusCeltState&,
    silk:       OpusSilkState&,
    out_ch:     i64,
    toc:        const OpusTocInfo&,
    frame:      const u8[:],
    out_pcm:    f32[:],
    scratch:    f32[:],
    out_stride: i64 = 0,
    slot0:      i64 = 0,
    slot1:      i64 = 1,
) -> CodecError {
    guard out_ch == 1 || out_ch == 2 else { return CodecError.UnsupportedChannelLayout; }
    let eff_ch = if out_stride > 0 { out_stride } else { out_ch };
    let nsamp = toc.frame_size * eff_ch;
    guard eff_ch >= out_ch && out_pcm.len >= nsamp && scratch.len >= 7536 else {
        return CodecError.OutputBufferTooSmall;
    }

    let prev_mode = silk.prev_mode;
    let prev_red = silk.prev_redundancy;

    if frame.len == 0 {
        if out_stride > 0 {
            guard slot0 >= 0 && slot0 < out_stride && (out_ch == 1 || (slot1 >= 0 && slot1 < out_stride)) else {
                return CodecError.OutputBufferTooSmall;
            }
            for i in toc.frame_size {
                let b = i * out_stride;
                out_pcm[b + slot0] = 0.0;
                if out_ch == 2 {
                    out_pcm[b + slot1] = 0.0;
                }
            }
        } else {
            for i in nsamp {
                out_pcm[i] = 0.0;
            }
        }
        silk.prev_mode = toc.mode;
        silk.prev_redundancy = false;
        return CodecError.None;
    }

    var ec = OpusRangeDec {};
    ec.ec_init(frame);

    if toc.mode == 2 {
        // CELT-only: reset stale CELT state on non-redundant transitions from SILK/Hybrid.
        if prev_mode >= 0 && prev_mode != 2 && !prev_red {
            celt.reset();
        }
        let cerr = celt_decode_frame(
            celt, ec, frame, toc.frame_size, out_ch, toc.coded_ch, 0, toc.celt_end, out_pcm,
            out_stride, slot0, slot1,
        );
        silk.prev_mode = 2;
        silk.prev_redundancy = false;
        return cerr;
    }

    if prev_mode == 2 {
        silk.reset();
    }

    let silk_pcm = scratch[0..1920];
    let celt_pcm = scratch[1920..3840];
    let red_pcm = scratch[3840..4320];
    let resamp_scratch = scratch[4320..7536];
    let silk_fs: i64 = if toc.mode == 1 { 16 } else { toc.fs_khz };
    let serr = if toc.mode == 1 {
        guard nsamp <= 1920 else { return CodecError.UnsupportedBlockSize; }
        silk_decode_frame(silk, ec, frame, silk_fs, toc.frame_ms, out_ch, toc.coded_ch, silk_pcm, resamp_scratch)
    } else {
        silk_decode_frame(silk, ec, frame, silk_fs, toc.frame_ms, out_ch, toc.coded_ch, out_pcm, resamp_scratch)
    };
    if !serr.ok() {
        return serr;
    }

    // RFC 6716 Section 4.2.6 / libopus `opus_decoder.c`: optional trailing 5 ms CELT redundancy frame.
    var main_len:         i64 = frame.len;
    var redundancy:       i32 = 0;
    var redundancy_bytes: i64 = 0;
    var celt_to_silk:     i32 = 0;
    let total_bits: i32 = (ec.buf_len as! i32) * 8;
    if ec.ec_tell() + 17 + (if toc.mode == 1 { 20 } else { 0 }) <= total_bits {
        redundancy = if toc.mode == 1 { ec.ec_dec_bit_logp(frame, 12) } else { 1 };
        if redundancy != 0 {
            celt_to_silk = ec.ec_dec_bit_logp(frame, 1);
            if toc.mode == 1 {
                redundancy_bytes = (ec.ec_dec_uint(frame, 256) as i64) + 2;
            } else {
                redundancy_bytes = main_len - ((ec.ec_tell() + 7) >> 3);
            }
            main_len -= redundancy_bytes;
            if main_len < 0 || main_len * 8 < ec.ec_tell() || redundancy_bytes < 2 {
                main_len = frame.len;
                redundancy_bytes = 0;
                redundancy = 0;
            } else {
                ec.buf_len = main_len;
            }
        }
    }

    let red_end: i64 = if toc.mode == 0 {
        if toc.fs_khz == 8 { 13 } else { 17 }
    } else {
        toc.celt_end
    };

    var red_ok = false;
    if redundancy != 0 && celt_to_silk != 0 && main_len >= 0 && main_len + redundancy_bytes <= frame.len {
        var red_ec = OpusRangeDec {};
        let red_slice = frame[main_len..main_len + redundancy_bytes];
        red_ec.ec_init(red_slice);
        let rerr = celt_decode_frame(celt, red_ec, red_slice, 240, out_ch, toc.coded_ch, 0, red_end, red_pcm);
        red_ok = rerr.ok();
    }

    if toc.mode == 1 {
        if prev_mode >= 0 && toc.mode != prev_mode && !prev_red {
            celt.reset();
        }
        guard main_len >= 0 && main_len <= frame.len else {
            return CodecError.CorruptedBitstream;
        }
        let main_slice = frame[..main_len];
        let cerr = celt_decode_frame(
            celt, ec, main_slice, toc.frame_size, out_ch, toc.coded_ch, 17, toc.celt_end, celt_pcm,
        );
        if !cerr.ok() {
            return cerr;
        }
        for i in nsamp {
            out_pcm[i] = silk_pcm[i] + celt_pcm[i];
        }
    }

    if redundancy != 0 && celt_to_silk == 0 && toc.frame_size >= 240 && main_len >= 0 && main_len + redundancy_bytes <= frame.len {
        celt.reset();
        var red_ec = OpusRangeDec {};
        let red_slice = frame[main_len..main_len + redundancy_bytes];
        red_ec.ec_init(red_slice);
        let rerr = celt_decode_frame(celt, red_ec, red_slice, 240, out_ch, toc.coded_ch, 0, red_end, red_pcm);
        if rerr.ok() {
            let tail = (toc.frame_size - 120) * out_ch;
            let pre = 120 * out_ch;
            if tail >= 0 && tail <= out_pcm.len && pre >= 0 && pre <= red_pcm.len {
                opus_smooth_fade(out_pcm[tail..], red_pcm[pre..], out_pcm[tail..], 120, out_ch);
            }
        }
    }
    if redundancy != 0 && celt_to_silk != 0 && red_ok && toc.frame_size >= 240 && (prev_mode != 0 || prev_red) {
        let pre = 120 * out_ch;
        if pre >= 0 && pre <= red_pcm.len && pre <= out_pcm.len {
            for i in pre {
                out_pcm[i] = red_pcm[i];
            }
            opus_smooth_fade(red_pcm[pre..], out_pcm[pre..], out_pcm[pre..], 120, out_ch);
        }
    }

    silk.prev_mode = toc.mode;
    silk.prev_redundancy = (redundancy != 0) && (celt_to_silk == 0);
    return CodecError.None;
}

// Parses standard (RFC 6716 Sec 3.2) or self-delimited (Appendix B) Opus packet frame offsets/lengths.
// Returns `(toc, n_frames, bytes_consumed, err)`.
fn opus_parse_packet_frames(
    pkt:            const u8[:],
    self_delimited: bool,
    frame_offs:     i64[:],
    frame_lens:     i64[:],
) -> OpusTocInfo, i64, i64, CodecError {
    guard pkt.len >= 1 else {
        return OpusTocInfo { .. }, 0, 0, CodecError.CorruptedBitstream;
    }
    guard frame_offs.len >= OPUS_MAX_PACKET_FRAMES && frame_lens.len >= OPUS_MAX_PACKET_FRAMES else {
        return OpusTocInfo { .. }, 0, 0, CodecError.CorruptedBitstream;
    }

    let toc = opus_parse_toc(pkt[0]);
    if toc.count_code == 0 {
        if !self_delimited {
            frame_offs[0] = 1;
            frame_lens[0] = pkt.len - 1;
            return toc, 1, pkt.len, CodecError.None;
        }
        var pos: i64 = 1;
        let fl, ok = opus_parse_frame_len(pkt, pos);
        guard ok && pos + fl <= pkt.len else {
            return toc, 0, 0, CodecError.CorruptedBitstream;
        }
        frame_offs[0] = pos;
        frame_lens[0] = fl;
        return toc, 1, pos + fl, CodecError.None;
    }

    if toc.count_code == 1 {
        if !self_delimited {
            let body = pkt.len - 1;
            guard (body & 1) == 0 else {
                return toc, 0, 0, CodecError.CorruptedBitstream;
            }
            let half = body >> 1;
            frame_offs[0] = 1;
            frame_lens[0] = half;
            frame_offs[1] = 1 + half;
            frame_lens[1] = half;
            return toc, 2, pkt.len, CodecError.None;
        }
        var pos: i64 = 1;
        let fl, ok = opus_parse_frame_len(pkt, pos);
        guard ok && pos + fl * 2 <= pkt.len else {
            return toc, 0, 0, CodecError.CorruptedBitstream;
        }
        frame_offs[0] = pos;
        frame_lens[0] = fl;
        frame_offs[1] = pos + fl;
        frame_lens[1] = fl;
        return toc, 2, pos + fl * 2, CodecError.None;
    }

    if toc.count_code == 2 {
        var pos: i64 = 1;
        let l0, ok0 = opus_parse_frame_len(pkt, pos);
        guard ok0 else { return toc, 0, 0, CodecError.CorruptedBitstream; }
        if !self_delimited {
            guard pos + l0 <= pkt.len else { return toc, 0, 0, CodecError.CorruptedBitstream; }
            frame_offs[0] = pos;
            frame_lens[0] = l0;
            frame_offs[1] = pos + l0;
            frame_lens[1] = pkt.len - (pos + l0);
            return toc, 2, pkt.len, CodecError.None;
        }
        let l1, ok1 = opus_parse_frame_len(pkt, pos);
        guard ok1 && pos + l0 + l1 <= pkt.len else {
            return toc, 0, 0, CodecError.CorruptedBitstream;
        }
        frame_offs[0] = pos;
        frame_lens[0] = l0;
        frame_offs[1] = pos + l0;
        frame_lens[1] = l1;
        return toc, 2, pos + l0 + l1, CodecError.None;
    }

    // Code 3: arbitrary frame count (1..48), CBR or VBR, optional padding.
    guard pkt.len >= 2 else { return toc, 0, 0, CodecError.CorruptedBitstream; }
    let fb = pkt[1];
    let is_vbr = (fb & 0x80) != 0;
    let has_pad = (fb & 0x40) != 0;
    let cnt: i64 = (fb & 0x3F);
    guard cnt >= 1 && cnt <= OPUS_MAX_PACKET_FRAMES else {
        return toc, 0, 0, CodecError.CorruptedBitstream;
    }
    var pos:       i64 = 2;
    var pad_bytes: i64 = 0;
    if has_pad {
        loop {
            guard pos < pkt.len else { return toc, 0, 0, CodecError.CorruptedBitstream; }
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

    if !is_vbr {
        if !self_delimited {
            let end_pos = pkt.len - pad_bytes;
            guard end_pos >= pos else { return toc, 0, 0, CodecError.CorruptedBitstream; }
            let body = end_pos - pos;
            guard body % cnt == 0 else { return toc, 0, 0, CodecError.CorruptedBitstream; }
            let fl = body / cnt;
            for i in cnt {
                frame_offs[i] = pos + i * fl;
                frame_lens[i] = fl;
            }
            return toc, cnt, pkt.len, CodecError.None;
        }
        let fl, ok = opus_parse_frame_len(pkt, pos);
        guard ok && pos + cnt * fl + pad_bytes <= pkt.len else {
            return toc, 0, 0, CodecError.CorruptedBitstream;
        }
        for i in cnt {
            frame_offs[i] = pos + i * fl;
            frame_lens[i] = fl;
        }
        return toc, cnt, pos + cnt * fl + pad_bytes, CodecError.None;
    }

    var used: i64 = 0;
    if !self_delimited {
        let end_pos = pkt.len - pad_bytes;
        guard end_pos >= pos else { return toc, 0, 0, CodecError.CorruptedBitstream; }
        for i in (cnt - 1) {
            let fl, ok = opus_parse_frame_len(pkt, pos);
            guard ok else { return toc, 0, 0, CodecError.CorruptedBitstream; }
            frame_lens[i] = fl;
            used += fl;
        }
        guard pos + used <= end_pos else { return toc, 0, 0, CodecError.CorruptedBitstream; }
        frame_lens[cnt - 1] = end_pos - (pos + used);
        var cur = pos;
        for i in cnt {
            frame_offs[i] = cur;
            cur += frame_lens[i];
        }
        return toc, cnt, pkt.len, CodecError.None;
    }

    for i in cnt {
        let fl, ok = opus_parse_frame_len(pkt, pos);
        guard ok else { return toc, 0, 0, CodecError.CorruptedBitstream; }
        frame_lens[i] = fl;
        used += fl;
    }
    guard pos + used + pad_bytes <= pkt.len else {
        return toc, 0, 0, CodecError.CorruptedBitstream;
    }
    var cur = pos;
    for i in cnt {
        frame_offs[i] = cur;
        cur += frame_lens[i];
    }
    return toc, cnt, pos + used + pad_bytes, CodecError.None;
}

// Saves trailing `min(kept, 480)` frames into `dec.plc_tail` for pitch-period PLC concealment.
fn opus_save_plc_tail(dec: OggOpusDecoder&, out_pcm: const f32[:], kept: i64, out_ch: i64) {
    if kept <= 0 || out_ch < 1 || out_ch > OPUS_MAX_CHANNELS {
        return;
    }
    let tail_n = min(kept, 480);
    let src_start = (kept - tail_n) * out_ch;
    let copy_s = tail_n * out_ch;
    guard src_start >= 0 && src_start + copy_s <= out_pcm.len && copy_s <= dec.plc_tail.len else {
        return;
    }
    dec.plc_tail[..copy_s].copy_from(out_pcm[src_start..src_start + copy_s]);
    dec.plc_tail_frames = tail_n;
    dec.plc_loss_count = 0;
}

// Applies output gain and `skip_remaining` trimming in-place on decoded interleaved PCM.
fn opus_finalize_pcm(dec: OggOpusDecoder&, out_pcm: f32[:], total_frames: i64, out_ch: i64) -> i64 {
    if dec.gain_linear != 1.0 {
        for i in (total_frames * out_ch) {
            out_pcm[i] *= dec.gain_linear;
        }
    }
    var kept = total_frames;
    if dec.skip_remaining > 0 && total_frames > 0 {
        let drop = if dec.skip_remaining < total_frames { dec.skip_remaining } else { total_frames };
        kept = total_frames - drop;
        if kept > 0 {
            let drop_s = drop * out_ch;
            let keep_s = kept * out_ch;
            for i in keep_s {
                out_pcm[i] = out_pcm[drop_s + i];
            }
        }
        dec.skip_remaining -= drop;
    }
    opus_save_plc_tail(dec, out_pcm, kept, out_ch);
    return kept;
}

// Decodes multi-frame (`toc.count_code != 0`) single-stream Opus packets.
fn opus_decode_single_multiframe(
    dec:     OggOpusDecoder&,
    ch:      i64,
    pkt:     const u8[:],
    out_pcm: f32[:],
) -> DecodeResult {
    var frame_offs: i64[48] = [0; 48];
    var frame_lens: i64[48] = [0; 48];
    let ptoc, n_frames, _, perr = opus_parse_packet_frames(pkt, false, frame_offs[..], frame_lens[..]);
    if !perr.ok() {
        return DecodeResult { err: perr };
    }
    let total_frames = n_frames * ptoc.frame_size;
    guard n_frames >= 0 && n_frames <= 48 && ptoc.frame_size >= 0 && total_frames >= 0 && out_pcm.len >= total_frames * ch else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }
    let step_s = ptoc.frame_size * ch;
    for i in n_frames {
        let f_off = frame_offs[i];
        let f_len = frame_lens[i];
        let dst_off = i * step_s;
        guard f_off >= 0 && f_len >= 0 && f_off + f_len <= pkt.len && dst_off >= 0 && dst_off + step_s <= out_pcm.len else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        let ferr = opus_decode_single_frame(
            dec.celt, dec.silk, ch, ptoc, pkt[f_off..f_off + f_len],
            out_pcm[dst_off..dst_off + step_s], dec.frame_scratch[..],
        );
        if !ferr.ok() {
            return DecodeResult { err: ferr };
        }
    }
    let kept = opus_finalize_pcm(dec, out_pcm, total_frames, ch);
    return DecodeResult {
        bytes_consumed: pkt.len,
        frames_written: kept,
        err:            CodecError.None,
    };
}

// Checkfree fast scatter of 1ch or 2ch Opus stream PCM into interleaved multi-channel output.
checkfree fn opus_scatter_stream_pcm(
    src:    const f32[:],
    dst:    f32[:],
    frames: i64,
    s_ch:   i64,
    out_ch: i64,
    slot0:  i64,
    slot1:  i64,
) {
    guard frames > 0 && out_ch >= 1 && (s_ch == 1 || s_ch == 2) else { return; }
    guard src.len >= frames * s_ch && dst.len >= frames * out_ch else { return; }
    if s_ch == 2 && slot0 >= 0 && slot0 < out_ch && slot1 >= 0 && slot1 < out_ch {
        for f in frames {
            let b = f * out_ch;
            let s = f * 2;
            let d0 = b + slot0;
            let d1 = b + slot1;
            guard d0 >= 0 && d0 < dst.len && d1 >= 0 && d1 < dst.len && s >= 0 && s + 1 < src.len else { break; }
            dst[d0] = src[s];
            dst[d1] = src[s + 1];
        }
        return;
    }
    if s_ch == 1 && slot0 >= 0 && slot0 < out_ch {
        for f in frames {
            let d0 = f * out_ch + slot0;
            guard d0 >= 0 && d0 < dst.len else { break; }
            dst[d0] = src[f];
        }
    }
}

// Decodes mapping-family-1 multistream Opus packets into SMPTE-ordered `out_pcm`.
fn opus_decode_multistream_packet(
    dec:     OggOpusDecoder&,
    ch:      i64,
    pkt:     const u8[:],
    out_pcm: f32[:],
) -> DecodeResult {
    let n_streams: i64 = dec.head.stream_count;
    let n_coupled: i64 = dec.head.coupled_count;
    guard n_streams >= 1 && n_streams <= OPUS_MAX_STREAMS && n_coupled <= n_streams && ch >= 1 && ch <= OPUS_MAX_CHANNELS else {
        return DecodeResult { err: CodecError.UnsupportedChannelLayout };
    }

    let frame_offs = dec.frame_offs[..];
    let frame_lens = dec.frame_lens[..];
    let stream_pcm = dec.stream_pcm[..];
    var pkt_pos:    i64 = 0;
    var expected_f: i64 = 0;

    for s in n_streams {
        let self_delim = (s + 1) < n_streams;
        guard pkt_pos >= 0 && pkt_pos <= pkt.len else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        let sub = pkt[pkt_pos..pkt.len];
        let stoc, n_frames, used, serr = opus_parse_packet_frames(sub, self_delim, frame_offs, frame_lens);
        if !serr.ok() {
            return DecodeResult { err: serr };
        }
        let s_total_frames = n_frames * stoc.frame_size;
        guard n_frames >= 0 && n_frames <= 48 && stoc.frame_size >= 0 && s_total_frames > 0 && s_total_frames <= OPUS_MAX_PCM_FRAMES else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        if s == 0 {
            expected_f = s_total_frames;
            guard out_pcm.len >= expected_f * ch else {
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            for c in ch {
                if dec.head.channel_map[c] == 255 {
                    let dst_slot = opus_smpte_slot(ch, c);
                    guard dst_slot >= 0 && dst_slot < ch else { continue; }
                    for f in expected_f {
                        out_pcm[f * ch + dst_slot] = 0.0;
                    }
                }
            }
        } else if s_total_frames != expected_f {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }

        let s_ch:   i64 = if s < n_coupled { 2 } else { 1 };
        let s_base: i64 = if s < n_coupled { s * 2 } else { n_coupled + s };
        var slot0: i64 = -1;
        var slot1: i64 = -1;
        var cnt0:  i64 = 0;
        var cnt1:  i64 = 0;
        for c in ch {
            let m = dec.head.channel_map[c];
            if m != 255 {
                let m_i: i64 = m;
                let in_s = m_i - s_base;
                if in_s == 0 {
                    slot0 = opus_smpte_slot(ch, c);
                    cnt0 += 1;
                } else if in_s == 1 && s_ch == 2 {
                    slot1 = opus_smpte_slot(ch, c);
                    cnt1 += 1;
                }
            }
        }

        let single_mapped = (s_ch == 2 && cnt0 == 1 && cnt1 == 1 && slot0 >= 0 && slot0 < ch && slot1 >= 0 && slot1 < ch) ||
            (s_ch == 1 && cnt0 == 1 && slot0 >= 0 && slot0 < ch);
        let direct_celt = stoc.mode == 2 && single_mapped;
        if direct_celt {
            let out_f_step = stoc.frame_size * ch;
            for i in n_frames {
                let f_off = frame_offs[i];
                let f_len = frame_lens[i];
                let dst_off = i * out_f_step;
                guard f_off >= 0 && f_len >= 0 && f_off + f_len <= sub.len && dst_off >= 0 && dst_off + out_f_step <= out_pcm.len else {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                let fslice = sub[f_off..f_off + f_len];
                let dslice = out_pcm[dst_off..dst_off + out_f_step];
                var derr = CodecError.None;
                if s == 0 {
                    derr = opus_decode_single_frame(
                        dec.celt, dec.silk, s_ch, stoc, fslice, dslice, dec.frame_scratch[..], ch, slot0, slot1,
                    );
                } else {
                    guard s - 1 >= 0 && s - 1 < dec.extra_celt.len && s - 1 < dec.extra_silk.len else {
                        return DecodeResult { err: CodecError.CorruptedBitstream };
                    }
                    derr = opus_decode_single_frame(
                        dec.extra_celt[s - 1], dec.extra_silk[s - 1], s_ch, stoc, fslice, dslice, dec.frame_scratch[..], ch, slot0, slot1,
                    );
                }
                if !derr.ok() {
                    return DecodeResult { err: derr };
                }
            }
        } else {
            let s_step = stoc.frame_size * s_ch;
            guard expected_f * s_ch <= stream_pcm.len else {
                return DecodeResult { err: CodecError.CorruptedBitstream };
            }

            for i in n_frames {
                let f_off = frame_offs[i];
                let f_len = frame_lens[i];
                let dst_off = i * s_step;
                guard f_off >= 0 && f_len >= 0 && f_off + f_len <= sub.len && dst_off >= 0 && dst_off + s_step <= stream_pcm.len else {
                    return DecodeResult { err: CodecError.CorruptedBitstream };
                }
                let fslice = sub[f_off..f_off + f_len];
                let dslice = stream_pcm[dst_off..dst_off + s_step];
                var derr = CodecError.None;
                if s == 0 {
                    derr = opus_decode_single_frame(
                        dec.celt, dec.silk, s_ch, stoc, fslice, dslice, dec.frame_scratch[..],
                    );
                } else {
                    guard s - 1 >= 0 && s - 1 < dec.extra_celt.len && s - 1 < dec.extra_silk.len else {
                        return DecodeResult { err: CodecError.CorruptedBitstream };
                    }
                    derr = opus_decode_single_frame(
                        dec.extra_celt[s - 1], dec.extra_silk[s - 1], s_ch, stoc, fslice, dslice, dec.frame_scratch[..],
                    );
                }
                if !derr.ok() {
                    return DecodeResult { err: derr };
                }
            }

            if s_ch == 2 && cnt0 == 1 && cnt1 == 1 && slot0 >= 0 && slot0 < ch && slot1 >= 0 && slot1 < ch {
                opus_scatter_stream_pcm(stream_pcm, out_pcm, expected_f, 2, ch, slot0, slot1);
            } else if s_ch == 1 && cnt0 == 1 && slot0 >= 0 && slot0 < ch {
                opus_scatter_stream_pcm(stream_pcm, out_pcm, expected_f, 1, ch, slot0, -1);
            } else {
                for c in ch {
                    let m = dec.head.channel_map[c];
                    if m != 255 {
                        let m_i: i64 = m;
                        let in_s = m_i - s_base;
                        if in_s >= 0 && in_s < s_ch {
                            let dst_slot = opus_smpte_slot(ch, c);
                            guard dst_slot >= 0 && dst_slot < ch else { continue; }
                            for f in expected_f {
                                out_pcm[f * ch + dst_slot] = stream_pcm[f * s_ch + in_s];
                            }
                        }
                    }
                }
            }
        }

        guard used >= 0 && used <= sub.len else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        pkt_pos += used;
    }

    let kept = opus_finalize_pcm(dec, out_pcm, expected_f, ch);
    return DecodeResult {
        bytes_consumed: pkt.len,
        frames_written: kept,
        err:            CodecError.None,
    };
}

// Decodes one raw RFC 6716 Opus packet (single-stream or mapping-family-1 multistream)
// into interleaved 48 kHz SMPTE-ordered `out_pcm`, applying `output_gain` and `pre_skip`.
fn decode_raw_packet(dec: OggOpusDecoder&, pkt: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard pkt.len >= 1 else {
        return DecodeResult { err: CodecError.CorruptedBitstream };
    }
    let ch: i64 = if dec.head.channels > 0 { dec.head.channels } else { 2 };

    if dec.head.mapping_family == 0 {
        let toc = opus_parse_toc(pkt[0]);
        if toc.count_code == 0 {
            let ferr = opus_decode_single_frame(
                dec.celt, dec.silk, ch, toc, pkt[1..pkt.len], out_pcm, dec.frame_scratch[..],
            );
            if !ferr.ok() {
                return DecodeResult { err: ferr };
            }
            let kept = opus_finalize_pcm(dec, out_pcm, toc.frame_size, ch);
            return DecodeResult {
                bytes_consumed: pkt.len,
                frames_written: kept,
                err:            CodecError.None,
            };
        }
        return opus_decode_single_multiframe(dec, ch, pkt, out_pcm);
    }

    return opus_decode_multistream_packet(dec, ch, pkt, out_pcm);
}

// Synthesizes Packet Loss Concealment (PLC) audio when an Opus packet is lost.
// Repeats the estimated pitch period from `dec.plc_tail` with exponential attenuation across
// consecutive losses and fades to silence after 25 lost frames.
fn decode_plc(dec: OggOpusDecoder&, frame_size: i64, out_pcm: f32[:]) -> DecodeResult {
    let ch: i64 = if dec.head.channels > 0 { dec.head.channels } else { 2 };
    guard ch >= 1 && ch <= OPUS_MAX_CHANNELS && frame_size >= 120 && frame_size <= 2880 else {
        return DecodeResult { err: CodecError.UnsupportedBlockSize };
    }
    let total_s = frame_size * ch;
    guard out_pcm.len >= total_s else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    dec.plc_loss_count += 1;
    let tail_f = dec.plc_tail_frames;
    if tail_f < 64 || dec.plc_loss_count > 25 {
        for i in total_s {
            out_pcm[i] = 0.0;
        }
        return DecodeResult { frames_written: frame_size, err: CodecError.None, .. };
    }

    // Estimate fundamental pitch lag in [48..min(240, tail_f - 16)] via normalized correlation on ch 0.
    let win: i64 = min(96, tail_f / 2);
    let ref_off = tail_f - win;
    let max_lag = min(240, tail_f - 16);
    var best_lag:  i64 = min(160, max_lag);
    var best_corr: f32 = -1.0e30;
    for lag in 48..(max_lag + 1) {
        let base_off = tail_f - lag - win;
        if base_off < 0 { continue; }
        var dot: f32 = 0.0;
        var e:   f32 = 1.0e-9;
        var k:   i64 = 0;
        while k < win {
            let a = dec.plc_tail[(ref_off + k) * ch];
            let b = dec.plc_tail[(base_off + k) * ch];
            dot += a * b;
            e += b * b;
            k += 2;
        }
        let score = (dot * dot) / e;
        if score > best_corr {
            best_corr = score;
            best_lag = lag;
        }
    }

    let p_start = tail_f - best_lag;
    var base_gain: f32 = 0.92;
    for _ in 1..dec.plc_loss_count {
        base_gain *= 0.82;
    }
    let inv_f: f32 = 1.0 / frame_size;
    for f in frame_size {
        let src_f = p_start + (f % best_lag);
        let g = base_gain * (1.0 - 0.18 * (f * inv_f));
        let d_off = f * ch;
        let s_off = src_f * ch;
        for c in ch {
            out_pcm[d_off + c] = dec.plc_tail[s_off + c] * g;
        }
    }

    // Keep rolling tail buffer updated with the concealed audio for smooth consecutive losses.
    let new_tail = min(frame_size, 480);
    let tail_src = (frame_size - new_tail) * ch;
    let tail_s = new_tail * ch;
    if tail_src >= 0 && tail_src + tail_s <= out_pcm.len && tail_s <= dec.plc_tail.len {
        dec.plc_tail[..tail_s].copy_from(out_pcm[tail_src..tail_src + tail_s]);
        dec.plc_tail_frames = new_tail;
    }
    return DecodeResult { frames_written: frame_size, err: CodecError.None, .. };
}

// Decodes embedded SILK LBRR FEC data from `next_pkt` when present (`bytes_consumed == 0`),
// falling back to `decode_plc` for CELT packets or packets without LBRR redundancy.
fn decode_fec(dec: OggOpusDecoder&, next_pkt: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    let fallback_fs = if next_pkt.len >= 1 { opus_parse_toc(next_pkt[0]).frame_size } else { 960 };
    guard dec.head.mapping_family == 0 && next_pkt.len >= 1 else {
        return dec.decode_plc(fallback_fs, out_pcm);
    }

    let toc = opus_parse_toc(next_pkt[0]);
    if toc.mode <= 1 && toc.count_code == 0 && next_pkt.len > 1 {
        let ch: i64 = if dec.head.channels > 0 { dec.head.channels } else { 2 };
        guard ch >= 1 && ch <= OPUS_MAX_CHANNELS && out_pcm.len >= toc.frame_size * ch else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let silk_fs: i64 = if toc.mode == 1 { 16 } else { toc.fs_khz };
        let payload = next_pkt[1..next_pkt.len];
        var ec = OpusRangeDec {};
        ec.ec_init(payload);
        let has_lbrr, serr = silk_decode_lbrr_frame(
            dec.silk, ec, payload, silk_fs, toc.frame_ms, ch, toc.coded_ch,
            out_pcm, dec.frame_scratch[4320..7536],
        );
        if serr.ok() && has_lbrr {
            let kept = opus_finalize_pcm(dec, out_pcm, toc.frame_size, ch);
            return DecodeResult {
                bytes_consumed: 0,
                frames_written: kept,
                err:            CodecError.None,
            };
        }
    }

    return dec.decode_plc(toc.frame_size, out_pcm);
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
    return dec.decode_raw_packet(dec.ogg.pkt_buf[..pkt.len], out_pcm);
}

// Seeks Ogg Opus stream `src` to or just before `target_frame` (0-based PCM frame post-`pre_skip`).
// Resets codec state cleanly and returns `(landed_frame, CodecError.None)`.
//
// Example:
//   let start_frame, err = dec.seek_to_frame(ogg_bytes, 48000);
fn seek_to_frame(dec: OggOpusDecoder&, src: const u8[:], target_frame: u64) -> u64, CodecError {
    guard dec.headers_parsed else { return 0, CodecError.InvalidHeader; }
    let pre_skip: u64 = dec.head.pre_skip;
    if target_frame == 0 {
        guard dec.ogg.data_start_pos >= 0 else { return 0, CodecError.NeedMoreInput; }
        dec.ogg.byte_pos = dec.ogg.data_start_pos;
        dec.ogg.page_off = 0;
        dec.ogg.page_hdr_len = 0;
        dec.ogg.page_total_len = 0;
        dec.ogg.page_seg_count = 0;
        dec.ogg.page_seg_idx = 0;
        dec.ogg.page_body_pos = 0;
        dec.ogg.page_flags = 0;
        dec.ogg.page_granule = 0;
        dec.ogg.have_page = false;
        opus_reset_streams(dec);
        dec.skip_remaining = dec.head.pre_skip;
        return 0, CodecError.None;
    }

    let target_granule: u64 = if target_frame <= 0xFFFF_FFFF_FFFF_FFFF - pre_skip {
        target_frame + pre_skip
    } else {
        0xFFFF_FFFF_FFFF_FFFF
    };
    let landed_g, err = ogg_seek_granule(dec.ogg, src, target_granule);
    if !err.ok() {
        return 0, err;
    }
    opus_reset_streams(dec);
    if landed_g < pre_skip {
        dec.skip_remaining = (pre_skip - landed_g) as! i64;
        return 0, CodecError.None;
    }
    dec.skip_remaining = 0;
    return landed_g - pre_skip, CodecError.None;
}

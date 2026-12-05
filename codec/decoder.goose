// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Unified zero-allocation streaming audio decoder facade over all pure-Goose `kometa_codec` decoders.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero C shims, zero libm.
namespace kometa_codec;

import std;
import .types;
import .wav;
import .flac;
import .ogg_flac;
import .mp3;
import .vorbis;
import .opus;
import .aac;

// Minimum `f32` capacity guaranteed to fit one decoded frame/packet of any supported codec
// (up to 120 ms 48 kHz stereo Opus = 5760 * 2 = 11520 samples).
const AUDIO_DECODE_CHUNK_MIN_F32: i64 = 11520;

// Unified stateful streaming audio decoder owning inline sub-decoder state for
// WAV, FLAC, Ogg FLAC, MP3, Ogg Vorbis I, Ogg Opus, and ADTS AAC-LC.
// Declare locally (`var dec = AudioDecoder { .. };`) or globally and pass by `AudioDecoder&`.
root struct AudioDecoder {
    format:      AudioFormat      = AudioFormat.Unknown,
    stream_info: AudioStreamInfo  = AudioStreamInfo { .. },
    src_pos:     i64              = 0,
    ready:       bool             = false,
    wav:         WavDecoder       = WavDecoder { .. },
    flac:        FlacDecoder      = FlacDecoder { .. },
    ogg_flac:    OggFlacDecoder   = OggFlacDecoder { .. },
    mp3:         Mp3Decoder       = Mp3Decoder { .. },
    vorbis:      OggVorbisDecoder = OggVorbisDecoder { .. },
    opus:        OggOpusDecoder   = OggOpusDecoder { .. },
    aac:         AacDecoder       = AacDecoder { .. },
}

// Scalar cursor snapshot of `OggPacketReader` (~68 bytes) for zero-copy transactional rollback.
struct OggCursorCheckpoint {
    byte_pos:       i64  = 0,
    page_off:       i64  = 0,
    page_hdr_len:   i64  = 0,
    page_total_len: i64  = 0,
    page_seg_count: i64  = 0,
    page_seg_idx:   i64  = 0,
    page_body_pos:  i64  = 0,
    page_flags:     u8   = 0,
    page_granule:   u64  = 0,
    page_serial:    u32  = 0,
    have_page:      bool = false,
}

inline fn ogg_save_cursor(r: const OggPacketReader&) -> OggCursorCheckpoint {
    return OggCursorCheckpoint {
        byte_pos:       r.byte_pos,
        page_off:       r.page_off,
        page_hdr_len:   r.page_hdr_len,
        page_total_len: r.page_total_len,
        page_seg_count: r.page_seg_count,
        page_seg_idx:   r.page_seg_idx,
        page_body_pos:  r.page_body_pos,
        page_flags:     r.page_flags,
        page_granule:   r.page_granule,
        page_serial:    r.page_serial,
        have_page:      r.have_page,
    };
}

inline fn ogg_restore_cursor(r: OggPacketReader&, ckpt: const OggCursorCheckpoint&) {
    r.byte_pos = ckpt.byte_pos;
    r.page_off = ckpt.page_off;
    r.page_hdr_len = ckpt.page_hdr_len;
    r.page_total_len = ckpt.page_total_len;
    r.page_seg_count = ckpt.page_seg_count;
    r.page_seg_idx = ckpt.page_seg_idx;
    r.page_body_pos = ckpt.page_body_pos;
    r.page_flags = ckpt.page_flags;
    r.page_granule = ckpt.page_granule;
    r.page_serial = ckpt.page_serial;
    r.have_page = ckpt.have_page;
}

inline fn codec_is_id3v1_tail(tail: const u8[:]) -> bool {
    return tail.len <= 128 && tail.len >= 3
        && tail[0] == 'T' && tail[1] == 'A' && tail[2] == 'G';
}

inline fn codec_matches_prefix(s: const u8[:], lit: const u8[:]) -> bool {
    guard s.len > 0 && s.len <= lit.len else { return false; }
    for i in s.len {
        if s[i] != lit[i] {
            return false;
        }
    }
    return true;
}

// Skips any leading ID3v2.2/2.3/2.4 tag(s) at offset 0 without importing `media/`.
fn codec_skip_id3v2(src: const u8[:]) -> i64, CodecError {
    var pos: i64 = 0;
    while pos + 3 <= src.len && src[pos] == 'I' && src[pos + 1] == 'D' && src[pos + 2] == '3' {
        guard pos + 10 <= src.len else { return 0, CodecError.NeedMoreInput; }
        let b6 = src[pos + 6];
        let b7 = src[pos + 7];
        let b8 = src[pos + 8];
        let b9 = src[pos + 9];
        guard src[pos + 3] != 0xFF && src[pos + 4] != 0xFF && ((b6 | b7 | b8 | b9) & 0x80) == 0 else {
            return 0, CodecError.InvalidHeader;
        }
        let s0:       i64 = b6;
        let s1:       i64 = b7;
        let s2:       i64 = b8;
        let s3:       i64 = b9;
        let body_len: i64 = (s0 << 21) | (s1 << 14) | (s2 << 7) | s3;
        let footer:   i64 = if (src[pos + 5] & 0x10) != 0 { 10 } else { 0 };
        let next_pos = pos + 10 + body_len + footer;
        guard next_pos <= src.len else { return 0, CodecError.NeedMoreInput; }
        pos = next_pos;
    }
    if pos < src.len && src.len - pos < 3 && codec_matches_prefix(src[pos..], "ID3") {
        return 0, CodecError.NeedMoreInput;
    }
    return pos, CodecError.None;
}

// Identifies container/bitstream format on `rem` (after ID3v2 removal), distinguishing
// truncated magic headers (`NeedMoreInput`) from unrecognized streams (`InvalidMagic`).
fn codec_probe_stream_format(rem: const u8[:], had_id3: bool, full_src: const u8[:], id3_off: i64) -> AudioFormat, CodecError {
    if rem.len == 0 {
        return AudioFormat.Unknown, CodecError.NeedMoreInput;
    }

    if rem.len >= 4 {
        if rem[0] == 'R' && rem[1] == 'I' && rem[2] == 'F' && rem[3] == 'F' {
            guard rem.len >= 12 else { return AudioFormat.Unknown, CodecError.NeedMoreInput; }
            if rem[8] == 'W' && rem[9] == 'A' && rem[10] == 'V' && rem[11] == 'E' {
                return AudioFormat.Wav, CodecError.None;
            }
            return AudioFormat.Unknown, CodecError.InvalidMagic;
        }
        if rem[0] == 'f' && rem[1] == 'L' && rem[2] == 'a' && rem[3] == 'C' {
            return AudioFormat.Flac, CodecError.None;
        }
        if rem[0] == 'O' && rem[1] == 'g' && rem[2] == 'g' && rem[3] == 'S' {
            guard rem.len >= 28 else { return AudioFormat.Unknown, CodecError.NeedMoreInput; }
            let segs:     i64 = rem[26];
            let body_off: i64 = 27 + segs;
            let det = codec_detect_format(rem);
            if det == AudioFormat.OggOpus || det == AudioFormat.OggVorbis || det == AudioFormat.OggFlac {
                return det, CodecError.None;
            }
            if rem.len < body_off + 8 {
                let seg0: i64 = if segs >= 1 { rem[27] } else { 255 };
                if segs >= 1 && seg0 < 255 && rem.len >= body_off + seg0 {
                    return AudioFormat.Unknown, CodecError.UnsupportedFormat;
                }
                return AudioFormat.Unknown, CodecError.NeedMoreInput;
            }
            return AudioFormat.Unknown, CodecError.UnsupportedFormat;
        }
    } else {
        if had_id3
            || codec_matches_prefix(rem, "RIFF")
            || codec_matches_prefix(rem, "fLaC")
            || codec_matches_prefix(rem, "OggS")
            || (rem[0] == 0xFF && (rem.len == 1 || (rem[1] & 0xE0) == 0xE0)) {
            return AudioFormat.Unknown, CodecError.NeedMoreInput;
        }
        return AudioFormat.Unknown, CodecError.InvalidMagic;
    }

    let det = codec_detect_format(rem);
    if det == AudioFormat.AacAdts || det == AudioFormat.Mp3 {
        return det, CodecError.None;
    }
    if rem[0] == 0xFF && (rem[1] & 0xE0) == 0xE0 {
        if (rem[1] & AAC_ADTS_SYNC_B1_MASK) == AAC_ADTS_SYNC_B1_VAL {
            let _, adts_err = aac_parse_adts_header(rem);
            return AudioFormat.Unknown, adts_err;
        }
        let _, mp3_err = mp3_parse_header(rem);
        return AudioFormat.Unknown, mp3_err;
    }

    if had_id3 {
        let mp3_off, _, found_mp3 = mp3_find_sync(full_src, id3_off);
        let aac_off, _, found_aac = aac_find_adts_sync(full_src, id3_off);
        if found_mp3 && (!found_aac || mp3_off <= aac_off) {
            return AudioFormat.Mp3, CodecError.None;
        }
        if found_aac {
            return AudioFormat.AacAdts, CodecError.None;
        }
        if rem.len < 16 {
            return AudioFormat.Unknown, CodecError.NeedMoreInput;
        }
    }

    return AudioFormat.Unknown, CodecError.InvalidMagic;
}

// Resets only the active sub-decoder state and marks `dec` uninitialized.
fn reset(dec: AudioDecoder&) {
    match dec.format {
        Wav => {
            dec.wav = WavDecoder { .. };
        },
        Flac => {
            dec.flac.has_stream_info = false;
            dec.flac.stream_info = FlacStreamInfo { .. };
        },
        OggFlac => {
            dec.ogg_flac.reset();
        },
        Mp3 => {
            dec.mp3.reset();
        },
        OggVorbis => {
            dec.vorbis.reset();
        },
        OggOpus => {
            dec.opus.reset();
        },
        AacAdts => {
            dec.aac.reset();
        },
        Unknown => {},
    }
    dec.format = AudioFormat.Unknown;
    dec.stream_info = AudioStreamInfo { .. };
    dec.src_pos = 0;
    dec.ready = false;
}

// Returns the parsed `AudioStreamInfo` descriptor (`format == Unknown` if not initialized).
inline fn info(dec: const AudioDecoder&) -> AudioStreamInfo {
    return dec.stream_info;
}

// Returns `true` when `dec.init(src)` succeeded and the decoder is ready for `decode_chunk`.
inline fn is_ready(dec: const AudioDecoder&) -> bool {
    return dec.ready;
}

// Returns the current stream read cursor in bytes from the start of `src`.
inline fn cursor_offset(dec: const AudioDecoder&) -> i64 {
    if !dec.ready {
        return 0;
    }
    match dec.format {
        OggFlac => { return dec.src_pos + dec.ogg_flac.ogg.byte_pos; },
        OggVorbis => { return dec.src_pos + dec.vorbis.ogg.byte_pos; },
        OggOpus => { return dec.src_pos + dec.opus.ogg.byte_pos; },
        Wav => { return dec.src_pos; },
        Flac => { return dec.src_pos; },
        Mp3 => { return dec.src_pos; },
        AacAdts => { return dec.src_pos; },
        Unknown => { return dec.src_pos; },
    }
}

// Auto-detects audio format (skipping leading ID3v2 tags) and parses container/stream headers.
// Rolls `dec` back cleanly on any error.
//
// Example:
//   var dec = kometa_codec::AudioDecoder { .. };
//   let err = dec.init(audio_bytes);
//   assert(err.ok() && dec.is_ready());
fn init(dec: AudioDecoder&, src: const u8[:]) -> CodecError {
    dec.reset();
    var committed = false;
    defer if !committed {
        dec.reset();
    }

    let id3_off, id3_err = codec_skip_id3v2(src);
    if !id3_err.ok() {
        return id3_err;
    }

    let rem = src[id3_off..];
    let fmt, probe_err = codec_probe_stream_format(rem, id3_off > 0, src, id3_off);
    if !probe_err.ok() {
        return probe_err;
    }

    match fmt {
        Wav => {
            let wav_dec, err = wav_init(rem);
            if !err.ok() {
                return err;
            }
            dec.wav = wav_dec;
            dec.format = AudioFormat.Wav;
            dec.stream_info = wav_dec.header.info;
            dec.src_pos = id3_off + wav_dec.header.data_offset;
        },
        Flac => {
            dec.flac.has_stream_info = false;
            dec.flac.stream_info = FlacStreamInfo { .. };
            let frame_off, err = dec.flac.parse_stream_header(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.Flac;
            dec.stream_info = dec.flac.stream_info.to_audio_info();
            dec.src_pos = id3_off + frame_off;
        },
        OggFlac => {
            let err = dec.ogg_flac.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggFlac;
            dec.stream_info = dec.ogg_flac.to_audio_info();
            dec.src_pos = id3_off;
        },
        OggVorbis => {
            let err = dec.vorbis.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggVorbis;
            dec.stream_info = dec.vorbis.to_audio_info();
            dec.src_pos = id3_off;
        },
        OggOpus => {
            let err = dec.opus.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggOpus;
            dec.stream_info = dec.opus.to_audio_info();
            dec.src_pos = id3_off;
        },
        Mp3 => {
            var sync_off: i64       = 0;
            var hdr:      Mp3Header = Mp3Header { .. };
            var ok:       bool      = false;
            let h0, err0 = mp3_parse_header(rem);
            if err0 == CodecError.NeedMoreInput {
                return CodecError.NeedMoreInput;
            }
            if err0.ok() {
                if rem.len < h0.frame_bytes {
                    return CodecError.NeedMoreInput;
                }
                let after = h0.frame_bytes;
                if rem.len == after || rem.len - after < 4 || codec_is_id3v1_tail(rem[after..]) {
                    sync_off = id3_off;
                    hdr = h0;
                    ok = true;
                } else {
                    let h1, err1 = mp3_parse_header(rem[after..]);
                    if err1.ok() && h1.sample_rate == h0.sample_rate && h1.version == h0.version {
                        sync_off = id3_off;
                        hdr = h0;
                        ok = true;
                    }
                }
            }
            if !ok {
                sync_off, hdr, ok = mp3_find_sync(src, id3_off);
            }
            if !ok {
                return if !err0.ok() { err0 } else { CodecError.InvalidHeader };
            }
            dec.mp3.reset();
            dec.mp3.last_header = hdr;
            dec.format = AudioFormat.Mp3;
            dec.stream_info = hdr.to_audio_info();
            dec.src_pos = sync_off;
        },
        AacAdts => {
            var sync_off: i64           = 0;
            var hdr:      AacAdtsHeader = AacAdtsHeader { .. };
            var ok:       bool          = false;
            let h0, err0 = aac_parse_adts_header(rem);
            if err0 == CodecError.NeedMoreInput {
                return CodecError.NeedMoreInput;
            }
            if err0.ok() {
                if rem.len < h0.frame_bytes {
                    return CodecError.NeedMoreInput;
                }
                let after = h0.frame_bytes;
                if rem.len == after || rem.len - after < AAC_ADTS_MIN_HDR || codec_is_id3v1_tail(rem[after..]) {
                    sync_off = id3_off;
                    hdr = h0;
                    ok = true;
                } else {
                    let h1, err1 = aac_parse_adts_header(rem[after..]);
                    if err1.ok() && h1.sample_rate == h0.sample_rate && h1.profile == h0.profile {
                        sync_off = id3_off;
                        hdr = h0;
                        ok = true;
                    }
                }
            }
            if !ok {
                sync_off, hdr, ok = aac_find_adts_sync(src, id3_off);
            }
            if !ok {
                return if !err0.ok() { err0 } else { CodecError.InvalidHeader };
            }
            dec.aac.reset();
            dec.aac.last_header = hdr;
            dec.aac.sample_rate = hdr.sample_rate;
            dec.aac.sr_idx = hdr.sr_idx;
            dec.aac.channels = hdr.channels;
            dec.aac.is_adts = true;
            dec.aac.initialized = true;
            dec.format = AudioFormat.AacAdts;
            dec.stream_info = hdr.to_audio_info();
            dec.src_pos = sync_off;
        },
        Unknown => {
            return CodecError.UnsupportedFormat;
        },
    }

    dec.ready = true;
    committed = true;
    return CodecError.None;
}

// Decodes the next audio chunk/frame/packet from `src` (the same full or growing buffer passed
// to `init`) into interleaved normalized `f32` samples in `out_interleaved_f32`.
// Automatically skips 0-frame priming packets (MP3 Xing/Info, Vorbis packet 0, Opus pre-skip).
// Rolls back cursor/parser state transactionally on `OutputBufferTooSmall` so callers can retry with a larger buffer.
// Stream ends when `res.err == CodecError.NeedMoreInput` or `(res.err.ok() && res.frames_written == 0 && res.bytes_consumed == 0)`.
//
// Example:
//   var out: f32[11520] = [0.0; 11520];
//   loop {
//       let res = dec.decode_chunk(audio_bytes, out[..]);
//       if res.err == kometa_codec::CodecError.NeedMoreInput { break; }
//       if !res.err.ok() || (res.frames_written == 0 && res.bytes_consumed == 0) { break; }
//       // consume out[..res.frames_written * dec.info().channels]
//   }
fn decode_chunk(dec: AudioDecoder&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    guard dec.ready else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    if dec.format != AudioFormat.AacAdts {
        guard dec.stream_info.channels > 0 else {
            return DecodeResult { err: CodecError.InvalidHeader };
        }
    }
    guard dec.src_pos >= 0 && dec.src_pos <= src.len else {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }

    let entry_src_pos = dec.src_pos;
    let entry_mp3_hdr = dec.mp3.last_header;
    let entry_mp3_seen = dec.mp3.frames_seen;
    let entry_vorbis_ogg = ogg_save_cursor(dec.vorbis.ogg);
    let entry_vorbis_has_prev = dec.vorbis.has_prev;

    var total_consumed: i64 = 0;
    loop {
        match dec.format {
            Wav => {
                let res = dec.wav.decode_chunk(src[dec.src_pos..], out_interleaved_f32);
                if !res.err.ok() {
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                dec.src_pos += res.bytes_consumed;
                return DecodeResult {
                    bytes_consumed: total_consumed + res.bytes_consumed,
                    frames_written: res.frames_written,
                    err:            CodecError.None,
                };
            },
            Flac => {
                if dec.src_pos >= src.len {
                    return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
                }
                let res = dec.flac.decode_frame_f32(src[dec.src_pos..], out_interleaved_f32);
                if !res.err.ok() {
                    if res.err == CodecError.OutputBufferTooSmall {
                        dec.src_pos = entry_src_pos;
                        return DecodeResult { err: CodecError.OutputBufferTooSmall };
                    }
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                dec.src_pos += res.bytes_consumed;
                total_consumed += res.bytes_consumed;
                if res.frames_written > 0 || res.bytes_consumed == 0 {
                    return DecodeResult {
                        bytes_consumed: total_consumed,
                        frames_written: res.frames_written,
                        err:            CodecError.None,
                    };
                }
            },
            Mp3 => {
                if dec.src_pos >= src.len {
                    return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
                }
                let rem = src[dec.src_pos..];
                // Skip trailing 128-byte ID3v1 tag cleanly at end of MP3 stream.
                if codec_is_id3v1_tail(rem) {
                    dec.src_pos = src.len;
                    return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
                }
                let iter_hdr = dec.mp3.last_header;
                let iter_seen = dec.mp3.frames_seen;
                let res = dec.mp3.decode_frame(rem, out_interleaved_f32);
                if !res.err.ok() {
                    if res.err == CodecError.OutputBufferTooSmall {
                        dec.src_pos = entry_src_pos;
                        dec.mp3.last_header = entry_mp3_hdr;
                        dec.mp3.frames_seen = entry_mp3_seen;
                        return DecodeResult { err: CodecError.OutputBufferTooSmall };
                    }
                    dec.mp3.last_header = iter_hdr;
                    dec.mp3.frames_seen = iter_seen;
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                dec.src_pos += res.bytes_consumed;
                total_consumed += res.bytes_consumed;
                if res.frames_written > 0 || res.bytes_consumed == 0 {
                    return DecodeResult {
                        bytes_consumed: total_consumed,
                        frames_written: res.frames_written,
                        err:            CodecError.None,
                    };
                }
            },
            AacAdts => {
                if dec.src_pos >= src.len {
                    return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
                }
                let rem = src[dec.src_pos..];
                if codec_is_id3v1_tail(rem) {
                    dec.src_pos = src.len;
                    return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
                }
                let res = dec.aac.decode_adts_frame(rem, out_interleaved_f32);
                if !res.err.ok() {
                    if res.err == CodecError.OutputBufferTooSmall {
                        dec.src_pos = entry_src_pos;
                        return DecodeResult { err: CodecError.OutputBufferTooSmall };
                    }
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                dec.src_pos += res.bytes_consumed;
                total_consumed += res.bytes_consumed;
                if dec.aac.channels > 0
                    && (dec.stream_info.channels != dec.aac.channels
                        || dec.stream_info.sample_rate != dec.aac.sample_rate) {
                        dec.stream_info = dec.aac.to_audio_info();
                    }
                if res.frames_written > 0 || res.bytes_consumed == 0 {
                    return DecodeResult {
                        bytes_consumed: total_consumed,
                        frames_written: res.frames_written,
                        err:            CodecError.None,
                    };
                }
            },
            OggFlac => {
                let iter_ogg = ogg_save_cursor(dec.ogg_flac.ogg);
                let res = dec.ogg_flac.decode_packet_f32(src[dec.src_pos..], out_interleaved_f32);
                if !res.err.ok() {
                    ogg_restore_cursor(dec.ogg_flac.ogg, iter_ogg);
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                total_consumed += res.bytes_consumed;
                if res.frames_written > 0 || res.bytes_consumed == 0 {
                    return DecodeResult {
                        bytes_consumed: total_consumed,
                        frames_written: res.frames_written,
                        err:            CodecError.None,
                    };
                }
            },
            OggVorbis => {
                let iter_ogg = ogg_save_cursor(dec.vorbis.ogg);
                let res = dec.vorbis.decode_packet(src[dec.src_pos..], out_interleaved_f32);
                if !res.err.ok() {
                    if res.err == CodecError.OutputBufferTooSmall && !entry_vorbis_has_prev {
                        ogg_restore_cursor(dec.vorbis.ogg, entry_vorbis_ogg);
                        dec.vorbis.has_prev = false;
                        dec.vorbis.prev_n = 0;
                        return DecodeResult { err: CodecError.OutputBufferTooSmall };
                    }
                    ogg_restore_cursor(dec.vorbis.ogg, iter_ogg);
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                total_consumed += res.bytes_consumed;
                if res.frames_written > 0 || res.bytes_consumed == 0 {
                    return DecodeResult {
                        bytes_consumed: total_consumed,
                        frames_written: res.frames_written,
                        err:            CodecError.None,
                    };
                }
            },
            OggOpus => {
                let iter_ogg = ogg_save_cursor(dec.opus.ogg);
                let res = dec.opus.decode_packet(src[dec.src_pos..], out_interleaved_f32);
                if !res.err.ok() {
                    ogg_restore_cursor(dec.opus.ogg, iter_ogg);
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                total_consumed += res.bytes_consumed;
                if res.frames_written > 0 || res.bytes_consumed == 0 {
                    return DecodeResult {
                        bytes_consumed: total_consumed,
                        frames_written: res.frames_written,
                        err:            CodecError.None,
                    };
                }
            },
            Unknown => {
                return DecodeResult { err: CodecError.UnsupportedFormat };
            },
        }
    }
}

// Counts total decodable PCM frames in an in-memory `src` buffer and returns `(info, total_frames, err)`.
// Ideal first pass before sizing an exact `AudioBuffer` allocation for Web Audio `decodeAudioData`.
//
// Example:
//   let info, frames, err = dec.count_decoded_frames(audio_bytes);
fn count_decoded_frames(dec: AudioDecoder&, src: const u8[:]) -> AudioStreamInfo, i64, CodecError {
    let init_err = dec.init(src);
    if !init_err.ok() {
        return AudioStreamInfo { .. }, 0, init_err;
    }
    var st_info = dec.info();
    var scratch:      f32[11520] = [0.0; 11520];
    var total_frames: i64        = 0;

    loop {
        let res = dec.decode_chunk(src, scratch[..]);
        if res.err == CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() {
            return st_info, total_frames, res.err;
        }
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            break;
        }
        if st_info.channels == 0 && dec.stream_info.channels > 0 {
            st_info = dec.info();
        }
        total_frames += res.frames_written;
    }
    return st_info, total_frames, CodecError.None;
}

// One-shot full-stream decode of `src` into pre-sized interleaved `out_interleaved_f32`.
// Returns `DecodeResult` with total `frames_written` and `bytes_consumed`.
//
// Example:
//   let res = dec.decode_audio_f32(audio_bytes, out_pcm);
//   assert(res.err.ok());
fn decode_audio_f32(dec: AudioDecoder&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    let init_err = dec.init(src);
    if !init_err.ok() {
        return DecodeResult { err: init_err };
    }

    var total_frames: i64 = 0;
    var out_pos:      i64 = 0;
    loop {
        let res = dec.decode_chunk(src, out_interleaved_f32[out_pos..]);
        if res.err == CodecError.NeedMoreInput {
            break;
        }
        if !res.err.ok() {
            return DecodeResult {
                bytes_consumed: dec.cursor_offset(),
                frames_written: total_frames,
                err:            res.err,
            };
        }
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            break;
        }
        let ch: i64 = dec.stream_info.channels;
        guard ch > 0 else {
            return DecodeResult {
                bytes_consumed: dec.cursor_offset(),
                frames_written: total_frames,
                err:            CodecError.InvalidHeader,
            };
        }
        total_frames += res.frames_written;
        out_pos += res.frames_written * ch;
    }

    return DecodeResult {
        bytes_consumed: dec.cursor_offset(),
        frames_written: total_frames,
        err:            CodecError.None,
    };
}

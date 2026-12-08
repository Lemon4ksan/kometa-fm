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
import .mpc;

// Minimum `f32` capacity guaranteed to fit one decoded frame/packet of any supported codec
// (up to 120 ms 48 kHz 6-ch Opus = 5760 * 6 = 34560 samples; covers 6-ch FLAC 27648 & 6-ch HE-AAC SBR 12288).
const AUDIO_DECODE_CHUNK_MIN_F32: i64 = 34560;
const AUDIO_DOWNMIX_INV_SQRT2:    f32 = 0.70710678;

// Unified stateful streaming audio decoder owning inline sub-decoder state for
// WAV, FLAC, Ogg FLAC, MP3, Ogg Vorbis I, Ogg Opus, and ADTS/raw AAC.
// Declare locally (`var dec = AudioDecoder { .. };`) or globally and pass by `AudioDecoder&`.
root struct AudioDecoder {
    format:           AudioFormat      = AudioFormat.Unknown,
    stream_info:      AudioStreamInfo  = AudioStreamInfo { .. },
    src_pos:          i64              = 0,
    data_start_pos:   i64              = 0,
    rebased_bytes:    i64              = 0,
    raw_channels:     u8               = 0,
    downmix_stereo:   bool             = false,
    raw_mode:         bool             = false,
    ready:            bool             = false,
    current_frame:    u64              = 0,
    seek_skip_frames: i64              = 0,
    wav:              WavDecoder       = WavDecoder { .. },
    flac:             FlacDecoder      = FlacDecoder { .. },
    ogg_flac:         OggFlacDecoder   = OggFlacDecoder { .. },
    mp3:              Mp3Decoder       = Mp3Decoder { .. },
    vorbis:           OggVorbisDecoder = OggVorbisDecoder { .. },
    opus:             OggOpusDecoder   = OggOpusDecoder { .. },
    aac:              AacDecoder       = AacDecoder { .. },
    mpc:              MpcDecoder       = MpcDecoder { .. },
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
            || codec_matches_prefix(rem, "MPCK")
            || codec_matches_prefix(rem, "MP+")
            || (rem[0] == 0xFF && (rem.len == 1 || (rem[1] & 0xE0) == 0xE0)) {
            return AudioFormat.Unknown, CodecError.NeedMoreInput;
        }
        return AudioFormat.Unknown, CodecError.InvalidMagic;
    }

    let det = codec_detect_format(rem);
    if det == AudioFormat.AacAdts || det == AudioFormat.Mp3 || det == AudioFormat.Mpc {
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

// Clears active sub-decoder state while preserving `downmix_stereo` preference.
fn audio_decoder_clear_stream(dec: AudioDecoder&) {
    match dec.format {
        Wav => {
            dec.wav = WavDecoder { .. };
        },
        Flac => {
            dec.flac.reset();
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
        Mpc => {
            dec.mpc.reset();
        },
        Unknown => {},
    }
    dec.format = AudioFormat.Unknown;
    dec.stream_info = AudioStreamInfo { .. };
    dec.src_pos = 0;
    dec.data_start_pos = 0;
    dec.rebased_bytes = 0;
    dec.raw_channels = 0;
    dec.raw_mode = false;
    dec.ready = false;
    dec.current_frame = 0;
    dec.seek_skip_frames = 0;
}

// Resets all sub-decoder state, `downmix_stereo`, and cursor fields to uninitialized defaults.
fn reset(dec: AudioDecoder&) {
    audio_decoder_clear_stream(dec);
    dec.downmix_stereo = false;
    dec.aac.downmix_stereo = false;
}

// Returns the parsed `AudioStreamInfo` descriptor (`format == Unknown` if not initialized).
inline fn info(dec: const AudioDecoder&) -> AudioStreamInfo {
    return dec.stream_info;
}

// Returns `true` when `dec.init` or `dec.init_raw_*` succeeded and the decoder is ready.
inline fn is_ready(dec: const AudioDecoder&) -> bool {
    return dec.ready;
}

// Returns the current 0-based output frame index (equal to the next emitted PCM frame).
inline fn position_frames(dec: const AudioDecoder&) -> u64 {
    return dec.current_frame + (dec.seek_skip_frames as! u64);
}

// Returns the current playhead position in milliseconds (`0` if sample rate unknown).
inline fn position_ms(dec: const AudioDecoder&) -> u64 {
    guard dec.ready && dec.stream_info.sample_rate > 0 else { return 0; }
    let sr_u64: u64 = dec.stream_info.sample_rate;
    return (dec.position_frames() * 1000) / sr_u64;
}

// Returns safe discard cursor in bytes from the start of `src`.
// Preserves active Ogg page headers so callers can discard `src[..cursor]` and call `rebase_input`.
inline fn cursor_offset(dec: const AudioDecoder&) -> i64 {
    if !dec.ready || dec.raw_mode {
        return 0;
    }
    match dec.format {
        OggFlac => { return dec.src_pos + dec.ogg_flac.ogg.safe_discard_pos(); },
        OggVorbis => { return dec.src_pos + dec.vorbis.ogg.safe_discard_pos(); },
        OggOpus => { return dec.src_pos + dec.opus.ogg.safe_discard_pos(); },
        Mpc => { return dec.src_pos + dec.mpc.safe_discard_pos(); },
        Wav => { return dec.src_pos; },
        Flac => { return dec.src_pos; },
        Mp3 => { return dec.src_pos; },
        AacAdts => { return dec.src_pos; },
        Unknown => { return dec.src_pos; },
    }
}

// Shifts `dec` internal cursors cleanly after caller discards `consumed` prefix bytes from the
// streaming input buffer (enables O(1)-memory sliding-window decoding for live radio / MSE).
//
// Example:
//   let drop = dec.cursor_offset();
//   if drop > 0 { buf_shift(buf, drop); dec.rebase_input(drop); }
fn rebase_input(dec: AudioDecoder&, consumed: i64) -> bool {
    guard consumed >= 0 else { return false; }
    if consumed == 0 {
        return true;
    }
    guard dec.ready && !dec.raw_mode else { return false; }

    match dec.format {
        OggFlac => {
            if consumed > dec.src_pos {
                guard dec.ogg_flac.ogg.rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        OggVorbis => {
            if consumed > dec.src_pos {
                guard dec.vorbis.ogg.rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        OggOpus => {
            if consumed > dec.src_pos {
                guard dec.opus.ogg.rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        Mpc => {
            if consumed > dec.src_pos {
                guard dec.mpc.rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        Wav => {
            guard consumed <= dec.src_pos else { return false; }
            dec.src_pos -= consumed;
        },
        Flac => {
            guard consumed <= dec.src_pos else { return false; }
            dec.src_pos -= consumed;
        },
        Mp3 => {
            guard consumed <= dec.src_pos else { return false; }
            dec.src_pos -= consumed;
        },
        AacAdts => {
            guard consumed <= dec.src_pos else { return false; }
            dec.src_pos -= consumed;
        },
        Unknown => {
            return false;
        },
    }

    dec.data_start_pos -= consumed;
    dec.rebased_bytes += consumed;
    return true;
}

// Downmixes `frames` interleaved SMPTE PCM frames (`1..8` ch) into interleaved stereo `out_stereo`
// (`frames * 2` floats) using ITU-R BS.775 coefficients. Returns stereo frames written (`0` if invalid).
//
// Example:
//   let n = kometa_codec::downmix_to_stereo(pcm_51[..], stereo[..], frames, 6);
fn downmix_to_stereo(in_pcm: const f32[:], out_stereo: f32[:], frames: i64, channels: i64) -> i64 {
    guard frames > 0 && channels >= 1 && channels <= 8 else { return 0; }
    guard in_pcm.len >= frames * channels && out_stereo.len >= frames * 2 else { return 0; }

    let c = AUDIO_DOWNMIX_INV_SQRT2;
    if channels == 1 {
        for f in frames {
            let m = in_pcm[f];
            out_stereo[f * 2] = m;
            out_stereo[f * 2 + 1] = m;
        }
        return frames;
    }
    if channels == 2 {
        for f in frames {
            out_stereo[f * 2] = in_pcm[f * 2];
            out_stereo[f * 2 + 1] = in_pcm[f * 2 + 1];
        }
        return frames;
    }
    if channels == 3 {
        // [FL, FR, C]
        for f in frames {
            let b = f * 3;
            let cv = c * in_pcm[b + 2];
            out_stereo[f * 2] = in_pcm[b] + cv;
            out_stereo[f * 2 + 1] = in_pcm[b + 1] + cv;
        }
        return frames;
    }
    if channels == 4 {
        // [FL, FR, BL, BR]
        for f in frames {
            let b = f * 4;
            out_stereo[f * 2] = in_pcm[b] + c * in_pcm[b + 2];
            out_stereo[f * 2 + 1] = in_pcm[b + 1] + c * in_pcm[b + 3];
        }
        return frames;
    }
    if channels == 5 {
        // [FL, FR, C, BL, BR]
        for f in frames {
            let b = f * 5;
            let cv = c * in_pcm[b + 2];
            out_stereo[f * 2] = in_pcm[b] + cv + c * in_pcm[b + 3];
            out_stereo[f * 2 + 1] = in_pcm[b + 1] + cv + c * in_pcm[b + 4];
        }
        return frames;
    }
    if channels == 6 {
        // [FL, FR, C, LFE, BL, BR] (LFE omitted per ITU-R BS.775)
        for f in frames {
            let b = f * 6;
            let cv = c * in_pcm[b + 2];
            out_stereo[f * 2] = in_pcm[b] + cv + c * in_pcm[b + 4];
            out_stereo[f * 2 + 1] = in_pcm[b + 1] + cv + c * in_pcm[b + 5];
        }
        return frames;
    }

    // 7 or 8 channels: fold [FL, FR, C, (LFE), BL, BR, SL, SR]
    for f in frames {
        let b = f * channels;
        let cv = c * in_pcm[b + 2];
        let l = in_pcm[b] + cv + c * in_pcm[b + 4] + c * in_pcm[b + 6];
        var r = in_pcm[b + 1] + cv + c * in_pcm[b + 5];
        if channels == 8 {
            r += c * in_pcm[b + 7];
        }
        out_stereo[f * 2] = l;
        out_stereo[f * 2 + 1] = r;
    }
    return frames;
}

// Downmixes `frames` interleaved SMPTE PCM frames (`2..8` ch) in-place into stereo (`frames * 2`).
// Returns stereo frames written (`0` if invalid or mono).
fn downmix_to_stereo_inplace(pcm: f32[:], frames: i64, channels: i64) -> i64 {
    guard frames > 0 && channels >= 2 && channels <= 8 else { return 0; }
    guard pcm.len >= frames * channels else { return 0; }
    if channels == 2 {
        return frames;
    }
    let c = AUDIO_DOWNMIX_INV_SQRT2;
    for f in frames {
        let b = f * channels;
        let fl = pcm[b];
        let fr = pcm[b + 1];
        let ch2 = pcm[b + 2];
        let cv = c * ch2;
        var l: f32 = fl + cv;
        var r: f32 = fr + cv;
        if channels == 3 {
            // already FL + c*C, FR + c*C
        } else if channels == 4 {
            l = fl + c * ch2;
            r = fr + c * pcm[b + 3];
        } else if channels == 5 {
            l += c * pcm[b + 3];
            r += c * pcm[b + 4];
        } else if channels == 6 {
            l += c * pcm[b + 4];
            r += c * pcm[b + 5];
        } else {
            l += c * pcm[b + 4] + c * pcm[b + 6];
            r += c * pcm[b + 5];
            if channels == 8 {
                r += c * pcm[b + 7];
            }
        }
        pcm[f * 2] = l;
        pcm[f * 2 + 1] = r;
    }
    return frames;
}

// Enables or disables automatic ITU-R BS.775 stereo downmix for multichannel (>2 ch) streams.
fn set_downmix_stereo(dec: AudioDecoder&, enabled: bool) {
    dec.downmix_stereo = enabled;
    dec.aac.set_downmix_stereo(enabled);
    if dec.ready && dec.raw_channels > 2 {
        dec.stream_info.channels = if enabled { 2 } else { dec.raw_channels };
    }
}

inline fn audio_sync_stream_channels(dec: AudioDecoder&, raw_ch: u8) {
    dec.raw_channels = raw_ch;
    if dec.downmix_stereo && raw_ch > 2 {
        dec.stream_info.channels = 2;
    } else if raw_ch > 0 {
        dec.stream_info.channels = raw_ch;
    }
}

// Auto-detects audio format (skipping leading ID3v2 tags) and parses container/stream headers.
// Preserves `dec.downmix_stereo` and rolls `dec` back cleanly on any error.
//
// Example:
//   var dec = kometa_codec::AudioDecoder { .. };
//   let err = dec.init(audio_bytes);
//   assert(err.ok() && dec.is_ready());
fn init(dec: AudioDecoder&, src: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    dec.downmix_stereo = keep_dm;
    dec.aac.downmix_stereo = keep_dm;

    var committed = false;
    defer if !committed {
        audio_decoder_clear_stream(dec);
        dec.downmix_stereo = keep_dm;
        dec.aac.downmix_stereo = keep_dm;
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
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off + wav_dec.header.data_offset;
            dec.data_start_pos = dec.src_pos;
        },
        Flac => {
            dec.flac.reset();
            let frame_off, err = dec.flac.parse_stream_header(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.Flac;
            dec.stream_info = dec.flac.stream_info.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off + frame_off;
            dec.data_start_pos = dec.src_pos;
        },
        OggFlac => {
            let err = dec.ogg_flac.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggFlac;
            dec.stream_info = dec.ogg_flac.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        OggVorbis => {
            let err = dec.vorbis.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggVorbis;
            dec.stream_info = dec.vorbis.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        OggOpus => {
            let err = dec.opus.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggOpus;
            dec.stream_info = dec.opus.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        Mpc => {
            let err = dec.mpc.init(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.Mpc;
            dec.stream_info = dec.mpc.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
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
            if sync_off + hdr.frame_bytes <= src.len {
                let xing, xok = mp3_parse_xing_header(src[sync_off..sync_off + hdr.frame_bytes], hdr);
                if xok {
                    dec.mp3.xing = xing;
                    if xing.has_frames {
                        dec.stream_info.total_frames = xing.total_frames * (hdr.samples_per_frame as! u64);
                    }
                }
            }
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = sync_off;
            dec.data_start_pos = sync_off;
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
            dec.aac.core_sample_rate = hdr.sample_rate;
            dec.aac.sr_idx = hdr.sr_idx;
            dec.aac.raw_channels = hdr.channels;
            dec.aac.channels = if dec.aac.downmix_stereo && hdr.channels > 2 { 2 } else { hdr.channels };
            dec.aac.is_adts = true;
            dec.aac.initialized = true;
            dec.format = AudioFormat.AacAdts;
            dec.stream_info = dec.aac.to_audio_info();
            dec.raw_channels = dec.aac.raw_channels;
            dec.src_pos = sync_off;
            dec.data_start_pos = sync_off;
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
// Prepares a raw-initialized `AudioDecoder` for a container seek (clears overlap, MDCT, synthesis,
// and bit-reservoir buffers while retaining container header/table/ASC state).
fn flush_raw_state(dec: AudioDecoder&) -> bool {
    guard dec.ready else { return false; }
    dec.seek_skip_frames = 0;
    dec.current_frame = 0;
    match dec.format {
        Wav => { return true; },
        Flac => {
            dec.flac.ch_buf[0] = 0;
            return true;
        },
        OggFlac => {
            return true;
        },
        Mp3 => {
            let hdr = dec.mp3.last_header;
            let xing = dec.mp3.xing;
            dec.mp3.reset();
            dec.mp3.last_header = hdr;
            dec.mp3.xing = xing;
            return true;
        },
        OggVorbis => {
            dec.vorbis.has_prev = false;
            dec.vorbis.prev_n = 0;
            return true;
        },
        OggOpus => {
            opus_reset_streams(dec.opus);
            dec.opus.skip_remaining = 0;
            return true;
        },
        AacAdts => {
            dec.aac.flush_for_seek();
            return true;
        },
        Mpc => {
            dec.mpc.flush();
            return true;
        },
        Unknown => {
            return false;
        },
    }
}

// Initializes `dec` in raw container-packet mode from an RFC 7845 `OpusHead` payload
// (e.g., WebM `CodecPrivate` or MP4 `dOps` synthesized `OpusHead`). Feed frames via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_opus(opus_head_bytes);
fn init_raw_opus(dec: AudioDecoder&, head_bytes: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    dec.downmix_stereo = keep_dm;
    dec.aac.downmix_stereo = keep_dm;

    let err = dec.opus.init_raw_head(head_bytes);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        dec.downmix_stereo = keep_dm;
        dec.aac.downmix_stereo = keep_dm;
        return err;
    }

    dec.format = AudioFormat.OggOpus;
    dec.raw_mode = true;
    dec.stream_info = dec.opus.to_audio_info();
    audio_sync_stream_channels(dec, dec.stream_info.channels);
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw container-packet mode from the three Vorbis setup header packets
// (`ident`, `comment`, `setup` — e.g., WebM Xiph-laced `CodecPrivate`). Feed frames via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_vorbis(p0, p1, p2);
fn init_raw_vorbis(dec: AudioDecoder&, p0: const u8[:], p1: const u8[:], p2: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    dec.downmix_stereo = keep_dm;
    dec.aac.downmix_stereo = keep_dm;

    let err = dec.vorbis.parse_header_packets(p0, p1, p2);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        dec.downmix_stereo = keep_dm;
        dec.aac.downmix_stereo = keep_dm;
        return err;
    }

    dec.format = AudioFormat.OggVorbis;
    dec.raw_mode = true;
    dec.stream_info = dec.vorbis.to_audio_info();
    audio_sync_stream_channels(dec, dec.stream_info.channels);
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw container-frame mode from FLAC extradata (34-byte `STREAMINFO`,
// metadata block, `"fLaC..."` header, or `dfLa` payload). Feed raw FLAC frames via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_flac(streaminfo_bytes);
fn init_raw_flac(dec: AudioDecoder&, streaminfo: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    dec.downmix_stereo = keep_dm;
    dec.aac.downmix_stereo = keep_dm;

    let err = dec.flac.init_raw_streaminfo(streaminfo);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        dec.downmix_stereo = keep_dm;
        dec.aac.downmix_stereo = keep_dm;
        return err;
    }

    dec.format = AudioFormat.Flac;
    dec.raw_mode = true;
    dec.stream_info = dec.flac.stream_info.to_audio_info();
    audio_sync_stream_channels(dec, dec.stream_info.channels);
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw container-packet mode from MPEG-4 `AudioSpecificConfig` bytes (`MP4 esds`).
// Feed raw access units via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_aac(asc_bytes);
fn init_raw_aac(dec: AudioDecoder&, asc: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    dec.downmix_stereo = keep_dm;
    dec.aac.downmix_stereo = keep_dm;

    let err = dec.aac.init_raw_asc(asc);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        dec.downmix_stereo = keep_dm;
        dec.aac.downmix_stereo = keep_dm;
        return err;
    }

    dec.format = AudioFormat.AacAdts;
    dec.raw_mode = true;
    dec.raw_channels = dec.aac.raw_channels;
    dec.stream_info = dec.aac.to_audio_info();
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw container-packet mode for self-framed MP3 samples (e.g., MP4 `.mp3`/`mp4a`).
// Feed one MP3 frame per `decode_raw_packet` call; `stream_info` populates automatically on frame 0.
fn init_raw_mp3(dec: AudioDecoder&, sample_rate: u32 = 0, channels: u8 = 0) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    dec.downmix_stereo = keep_dm;
    dec.aac.downmix_stereo = keep_dm;

    dec.mp3.reset();
    dec.format = AudioFormat.Mp3;
    dec.raw_mode = true;
    dec.stream_info = AudioStreamInfo {
        format:          AudioFormat.Mp3,
        sample_rate:     sample_rate,
        channels:        channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
    dec.raw_channels = channels;
    dec.ready = true;
    return CodecError.None;
}

// Helper for decoding one raw packet on >2-ch non-AAC streams and downmixing to stereo.
fn audio_decode_raw_downmixed(dec: AudioDecoder&, pkt: const u8[:], out_stereo: f32[:], raw_ch: i64) -> DecodeResult {
    var raw_pcm: f32[AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; AUDIO_DECODE_CHUNK_MIN_F32];
    var res = DecodeResult { .. };
    match dec.format {
        OggOpus => { res = dec.opus.decode_raw_packet(pkt, raw_pcm[..]); },
        OggVorbis => { res = dec.vorbis.decode_raw_packet(pkt, raw_pcm[..]); },
        Flac => { res = dec.flac.decode_frame_f32(pkt, raw_pcm[..]); },
        _ => { return DecodeResult { err: CodecError.UnsupportedFormat }; },
    }
    if !res.err.ok() {
        return res;
    }
    if res.frames_written > 0 {
        guard out_stereo.len >= res.frames_written * 2 else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let n = downmix_to_stereo(raw_pcm[..], out_stereo, res.frames_written, raw_ch);
        guard n == res.frames_written else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
    }
    return res;
}

// Decodes one container-demuxed elementary packet `pkt` after `init_raw_*` (Opus, Vorbis, FLAC, AAC, MP3).
// Automatically honors `dec.downmix_stereo`, updates stream metadata (SBR/MP3), and tracks `position_frames`.
//
// Example:
//   let res = dec.decode_raw_packet(packet_bytes, pcm_buf);
fn decode_raw_packet(dec: AudioDecoder&, pkt: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    guard dec.ready else { return DecodeResult { err: CodecError.InvalidHeader }; }
    guard pkt.len > 0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }

    if dec.downmix_stereo && dec.raw_channels > 2 && dec.format != AudioFormat.AacAdts {
        let res = audio_decode_raw_downmixed(dec, pkt, out_interleaved_f32, dec.raw_channels);
        if res.err.ok() && res.frames_written > 0 {
            dec.current_frame += res.frames_written as! u64;
        }
        return res;
    }

    var res = DecodeResult { .. };
    match dec.format {
        OggOpus => {
            res = dec.opus.decode_raw_packet(pkt, out_interleaved_f32);
        },
        OggVorbis => {
            res = dec.vorbis.decode_raw_packet(pkt, out_interleaved_f32);
        },
        Flac => {
            res = dec.flac.decode_frame_f32(pkt, out_interleaved_f32);
        },
        OggFlac => {
            res = dec.ogg_flac.flac.decode_frame_f32(pkt, out_interleaved_f32);
        },
        AacAdts => {
            res = dec.aac.decode_raw_block(pkt, out_interleaved_f32);
            if res.err.ok() {
                let cur_raw: u8 = if dec.aac.raw_channels > 0 { dec.aac.raw_channels } else { dec.aac.channels };
                if cur_raw > 0 {
                    dec.raw_channels = cur_raw;
                }
                dec.stream_info = dec.aac.to_audio_info();
            }
        },
        Mp3 => {
            let iter_hdr = dec.mp3.last_header;
            let iter_seen = dec.mp3.frames_seen;
            res = dec.mp3.decode_frame(pkt, out_interleaved_f32);
            if !res.err.ok() {
                dec.mp3.last_header = iter_hdr;
                dec.mp3.frames_seen = iter_seen;
                return res;
            }
            if dec.mp3.last_header.sample_rate > 0 {
                let info_now = dec.mp3.last_header.to_audio_info();
                dec.raw_channels = info_now.channels;
                dec.stream_info.sample_rate = info_now.sample_rate;
                dec.stream_info.channels = info_now.channels;
                dec.stream_info.bits_per_sample = info_now.bits_per_sample;
            }
        },
        Wav => {
            return DecodeResult { err: CodecError.UnsupportedFormat };
        },
        Mpc => {
            return DecodeResult { err: CodecError.UnsupportedFormat };
        },
        Unknown => {
            return DecodeResult { err: CodecError.UnsupportedFormat };
        },
    }

    if res.err.ok() && res.frames_written > 0 {
        dec.current_frame += res.frames_written as! u64;
    }
    return res;
}

// Seeks non-raw `src` stream to exact 0-based `target_frame`, resetting sub-decoder state
// cleanly across WAV, FLAC (`SEEKTABLE`/sync), MP3 (Xing TOC/CBR), Ogg (Opus/Vorbis/OggFLAC), and ADTS AAC.
// Sets `seek_skip_frames` so subsequent `decode_chunk` calls begin exactly at `target_frame`.
//
// Example:
//   let err = dec.seek_to_frame(audio_bytes, 48000);
fn seek_to_frame(dec: AudioDecoder&, src: const u8[:], target_frame: u64) -> CodecError {
    guard dec.ready && !dec.raw_mode else { return CodecError.InvalidHeader; }
    guard dec.data_start_pos >= 0 && dec.data_start_pos <= src.len else {
        return CodecError.NeedMoreInput;
    }

    match dec.format {
        Wav => {
            let landed, off, err = dec.wav.seek_to_frame(target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + off;
            dec.current_frame = landed;
            dec.seek_skip_frames = 0;
            return CodecError.None;
        },
        Flac => {
            let byte_off, landed, err = dec.flac.seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + byte_off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        Mp3 => {
            let byte_off, landed, err = dec.mp3.seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + byte_off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        OggFlac => {
            let landed, err = dec.ogg_flac.seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        OggVorbis => {
            let landed, err = dec.vorbis.seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        OggOpus => {
            let landed, err = dec.opus.seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        Mpc => {
            let _, landed, err = dec.mpc.seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        AacAdts => {
            let spf: u64 = if dec.aac.samples_per_frame > 0 { dec.aac.samples_per_frame as! u64 } else { 1024 };
            var pos: i64 = dec.data_start_pos;
            var cur: u64 = 0;
            while target_frame > 0 && pos < src.len {
                let rem = src[pos..];
                if codec_is_id3v1_tail(rem) {
                    break;
                }
                let hdr, herr = aac_parse_adts_header(rem);
                if !herr.ok() {
                    if herr == CodecError.NeedMoreInput {
                        return CodecError.NeedMoreInput;
                    }
                    let sync_off, shdr, sok = aac_find_adts_sync(src, pos);
                    if !sok {
                        break;
                    }
                    pos = sync_off;
                    let blks: u64 = shdr.num_raw_blocks as! u64;
                    let next_f = cur + blks * spf;
                    if next_f > target_frame || pos + shdr.frame_bytes > src.len {
                        break;
                    }
                    cur = next_f;
                    pos += shdr.frame_bytes;
                    continue;
                }
                let blks: u64 = hdr.num_raw_blocks as! u64;
                let next_f = cur + blks * spf;
                if next_f > target_frame || pos + hdr.frame_bytes > src.len {
                    break;
                }
                cur = next_f;
                pos += hdr.frame_bytes;
            }
            let _ = flush_raw_state(dec);
            dec.src_pos = pos;
            dec.current_frame = cur;
            dec.seek_skip_frames = if target_frame > cur { (target_frame - cur) as! i64 } else { 0 };
            return CodecError.None;
        },
        Unknown => {
            return CodecError.UnsupportedFormat;
        },
    }
}

// Seeks non-raw `src` stream to exact `target_ms` milliseconds (`target_frame = target_ms * sample_rate / 1000`).
//
// Example:
//   let err = dec.seek_to_ms(audio_bytes, 1500);
fn seek_to_ms(dec: AudioDecoder&, src: const u8[:], target_ms: u64) -> CodecError {
    guard dec.ready && dec.stream_info.sample_rate > 0 else { return CodecError.InvalidHeader; }
    let sr_u64: u64 = dec.stream_info.sample_rate;
    var target_frame: u64 = 0;
    if target_ms <= 0xFFFF_FFFF_FFFF_FFFF / sr_u64 {
        target_frame = (target_ms * sr_u64) / 1000;
    } else {
        let whole = target_ms / 1000;
        let rem = target_ms % 1000;
        let hi = if whole <= 0xFFFF_FFFF_FFFF_FFFF / sr_u64 { whole * sr_u64 } else { 0xFFFF_FFFF_FFFF_FFFF };
        let tail = (rem * sr_u64) / 1000;
        target_frame = if tail <= 0xFFFF_FFFF_FFFF_FFFF - hi { hi + tail } else { 0xFFFF_FFFF_FFFF_FFFF };
    }
    return dec.seek_to_frame(src, target_frame);
}

// Helper for decoding one stream chunk on >2-ch non-AAC formats and downmixing into `out_stereo`.
fn audio_decode_stream_downmixed(dec: AudioDecoder&, src: const u8[:], out_stereo: f32[:], raw_ch: i64) -> DecodeResult {
    guard out_stereo.len >= 2 else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }
    var raw_pcm: f32[AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; AUDIO_DECODE_CHUNK_MIN_F32];
    var res = DecodeResult { .. };
    match dec.format {
        Wav => {
            let max_frames = out_stereo.len / 2;
            let raw_cap_frames = AUDIO_DECODE_CHUNK_MIN_F32 / raw_ch;
            let take_frames = if max_frames < raw_cap_frames { max_frames } else { raw_cap_frames };
            res = dec.wav.decode_chunk(src[dec.src_pos..], raw_pcm[..take_frames * raw_ch]);
            if res.err.ok() {
                dec.src_pos += res.bytes_consumed;
            }
        },
        Flac => {
            res = dec.flac.decode_frame_f32(src[dec.src_pos..], raw_pcm[..]);
            if res.err.ok() {
                dec.src_pos += res.bytes_consumed;
            }
        },
        OggFlac => {
            res = dec.ogg_flac.decode_packet_f32(src[dec.src_pos..], raw_pcm[..]);
        },
        OggVorbis => {
            res = dec.vorbis.decode_packet(src[dec.src_pos..], raw_pcm[..]);
        },
        OggOpus => {
            res = dec.opus.decode_packet(src[dec.src_pos..], raw_pcm[..]);
        },
        _ => {
            return DecodeResult { err: CodecError.UnsupportedFormat };
        },
    }
    if !res.err.ok() {
        return res;
    }
    if res.frames_written > 0 {
        guard out_stereo.len >= res.frames_written * 2 else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let n = downmix_to_stereo(raw_pcm[..], out_stereo, res.frames_written, raw_ch);
        guard n == res.frames_written else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
    }
    return res;
}

// Decodes the next audio chunk/frame/packet from `src` (the same full or growing/sliding buffer
// used with `init` and optional `rebase_input`) into interleaved normalized `f32` samples in `out_interleaved_f32`.
// Automatically skips 0-frame priming packets, honors `seek_to_*` skip frames and `set_downmix_stereo`,
// and rolls back cursor/parser state transactionally on `OutputBufferTooSmall`.
// Stream ends when `res.err == CodecError.NeedMoreInput` or `(res.err.ok() && res.frames_written == 0 && res.bytes_consumed == 0)`.
//
// Example:
//   var out: f32[34560] = [0.0; 34560];
//   loop {
//       let res = dec.decode_chunk(audio_bytes, out[..]);
//       if res.err == kometa_codec::CodecError.NeedMoreInput { break; }
//       if !res.err.ok() || (res.frames_written == 0 && res.bytes_consumed == 0) { break; }
//       // consume out[..res.frames_written * dec.info().channels]
//   }
fn decode_chunk(dec: AudioDecoder&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    guard dec.ready && !dec.raw_mode else {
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
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    let entry_mp3_hdr = dec.mp3.last_header;
    let entry_mp3_seen = dec.mp3.frames_seen;
    let entry_vorbis_ogg = ogg_save_cursor(dec.vorbis.ogg);
    let entry_vorbis_has_prev = dec.vorbis.has_prev;
    let entry_vorbis_prev_n = dec.vorbis.prev_n;
    let entry_ogg_flac = ogg_save_cursor(dec.ogg_flac.ogg);
    let entry_opus_ogg = ogg_save_cursor(dec.opus.ogg);
    let entry_opus_skip = dec.opus.skip_remaining;
    let entry_mpc = mpc_save_cursor(dec.mpc);

    var total_consumed: i64 = 0;
    loop {
        var res = DecodeResult { .. };
        let use_downmix = dec.downmix_stereo && dec.raw_channels > 2 && dec.format != AudioFormat.AacAdts;
        let iter_src_pos = dec.src_pos;
        let iter_mp3_hdr = dec.mp3.last_header;
        let iter_mp3_seen = dec.mp3.frames_seen;
        let iter_ogg_flac = ogg_save_cursor(dec.ogg_flac.ogg);
        let iter_vorbis_ogg = ogg_save_cursor(dec.vorbis.ogg);
        let iter_vorbis_hp = dec.vorbis.has_prev;
        let iter_vorbis_pn = dec.vorbis.prev_n;
        let iter_opus_ogg = ogg_save_cursor(dec.opus.ogg);
        let iter_opus_skip = dec.opus.skip_remaining;
        let iter_mpc = mpc_save_cursor(dec.mpc);

        var eof_early = false;
        match dec.format {
            Wav => {
                if use_downmix {
                    res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
                } else {
                    res = dec.wav.decode_chunk(src[dec.src_pos..], out_interleaved_f32);
                    if res.err.ok() {
                        dec.src_pos += res.bytes_consumed;
                    }
                }
                if !res.err.ok() {
                    if res.err == CodecError.OutputBufferTooSmall {
                        dec.src_pos = entry_src_pos;
                        dec.seek_skip_frames = entry_seek_skip;
                        dec.current_frame = entry_cur_frame;
                        return DecodeResult { err: CodecError.OutputBufferTooSmall };
                    }
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                if res.frames_written == 0 && res.bytes_consumed == 0 {
                    return DecodeResult { bytes_consumed: total_consumed, frames_written: 0, err: CodecError.None };
                }
            },
            Flac => {
                if dec.src_pos >= src.len {
                    eof_early = true;
                } else if use_downmix {
                    res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
                } else {
                    res = dec.flac.decode_frame_f32(src[dec.src_pos..], out_interleaved_f32);
                    if res.err.ok() {
                        dec.src_pos += res.bytes_consumed;
                    }
                }
            },
            Mp3 => {
                if dec.src_pos >= src.len {
                    eof_early = true;
                } else {
                    let rem = src[dec.src_pos..];
                    if codec_is_id3v1_tail(rem) {
                        dec.src_pos = src.len;
                        eof_early = true;
                    } else {
                        res = dec.mp3.decode_frame(rem, out_interleaved_f32);
                        if res.err.ok() {
                            dec.src_pos += res.bytes_consumed;
                        }
                    }
                }
            },
            AacAdts => {
                if dec.src_pos >= src.len {
                    eof_early = true;
                } else {
                    let rem = src[dec.src_pos..];
                    if codec_is_id3v1_tail(rem) {
                        dec.src_pos = src.len;
                        eof_early = true;
                    } else {
                        res = dec.aac.decode_adts_frame(rem, out_interleaved_f32);
                        if res.err.ok() {
                            dec.src_pos += res.bytes_consumed;
                            if dec.aac.channels > 0 {
                                let cur_raw: u8 = if dec.aac.raw_channels > 0 { dec.aac.raw_channels } else { dec.aac.channels };
                                dec.raw_channels = cur_raw;
                                if dec.stream_info.channels != dec.aac.channels
                                    || dec.stream_info.sample_rate != dec.aac.sample_rate {
                                    dec.stream_info = dec.aac.to_audio_info();
                                }
                            }
                        }
                    }
                }
            },
            OggFlac => {
                if use_downmix {
                    res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
                } else {
                    res = dec.ogg_flac.decode_packet_f32(src[dec.src_pos..], out_interleaved_f32);
                }
            },
            OggVorbis => {
                if use_downmix {
                    res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
                } else {
                    res = dec.vorbis.decode_packet(src[dec.src_pos..], out_interleaved_f32);
                }
            },
            OggOpus => {
                if use_downmix {
                    res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
                } else {
                    res = dec.opus.decode_packet(src[dec.src_pos..], out_interleaved_f32);
                }
            },
            Mpc => {
                res = dec.mpc.decode_chunk(src[dec.src_pos..], out_interleaved_f32);
            },
            Unknown => {
                return DecodeResult { err: CodecError.UnsupportedFormat };
            },
        }

        if eof_early {
            return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
        }

        if !res.err.ok() {
            if res.err == CodecError.OutputBufferTooSmall {
                dec.src_pos = entry_src_pos;
                dec.seek_skip_frames = entry_seek_skip;
                dec.current_frame = entry_cur_frame;
                dec.mp3.last_header = entry_mp3_hdr;
                dec.mp3.frames_seen = entry_mp3_seen;
                ogg_restore_cursor(dec.ogg_flac.ogg, entry_ogg_flac);
                ogg_restore_cursor(dec.vorbis.ogg, entry_vorbis_ogg);
                if !entry_vorbis_has_prev {
                    dec.vorbis.has_prev = false;
                    dec.vorbis.prev_n = 0;
                } else {
                    dec.vorbis.has_prev = true;
                    dec.vorbis.prev_n = entry_vorbis_prev_n;
                }
                ogg_restore_cursor(dec.opus.ogg, entry_opus_ogg);
                dec.opus.skip_remaining = entry_opus_skip;
                if dec.format == AudioFormat.Mpc {
                    mpc_restore_cursor(dec.mpc, entry_mpc);
                }
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            dec.src_pos = iter_src_pos;
            dec.mp3.last_header = iter_mp3_hdr;
            dec.mp3.frames_seen = iter_mp3_seen;
            ogg_restore_cursor(dec.ogg_flac.ogg, iter_ogg_flac);
            ogg_restore_cursor(dec.vorbis.ogg, iter_vorbis_ogg);
            dec.vorbis.has_prev = iter_vorbis_hp;
            dec.vorbis.prev_n = iter_vorbis_pn;
            ogg_restore_cursor(dec.opus.ogg, iter_opus_ogg);
            dec.opus.skip_remaining = iter_opus_skip;
            if dec.format == AudioFormat.Mpc {
                mpc_restore_cursor(dec.mpc, iter_mpc);
            }
            return DecodeResult { bytes_consumed: total_consumed, err: res.err };
        }

        total_consumed += res.bytes_consumed;
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return DecodeResult {
                bytes_consumed: total_consumed,
                frames_written: 0,
                err:            CodecError.None,
            };
        }

        if res.frames_written > 0 {
            dec.current_frame += res.frames_written as! u64;
            if dec.seek_skip_frames > 0 {
                let drop = if dec.seek_skip_frames < res.frames_written { dec.seek_skip_frames } else { res.frames_written };
                let keep = res.frames_written - drop;
                let out_ch: i64 = dec.stream_info.channels;
                dec.seek_skip_frames -= drop;
                if keep > 0 && out_ch > 0 {
                    let drop_s = drop * out_ch;
                    let keep_s = keep * out_ch;
                    for i in keep_s {
                        out_interleaved_f32[i] = out_interleaved_f32[drop_s + i];
                    }
                    return DecodeResult {
                        bytes_consumed: total_consumed,
                        frames_written: keep,
                        err:            CodecError.None,
                    };
                }
                continue;
            }
            return DecodeResult {
                bytes_consumed: total_consumed,
                frames_written: res.frames_written,
                err:            CodecError.None,
            };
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
    var scratch:      f32[AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; AUDIO_DECODE_CHUNK_MIN_F32];
    var total_frames: i64                             = 0;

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
        if (st_info.channels == 0 && dec.stream_info.channels > 0)
            || st_info.sample_rate != dec.stream_info.sample_rate
            || st_info.channels != dec.stream_info.channels {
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

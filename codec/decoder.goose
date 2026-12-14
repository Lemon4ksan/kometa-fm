// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Unified zero-allocation streaming audio decoder facade over all pure-Goose `kometa_codec` decoders.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero C shims, zero libm.
namespace kometa_codec;

import std;
import .types;
import .adpcm;
import .wav;
import .aiff;
import .dsd;
import .flac;
import .alac;
import .ogg_flac;
import .mp3;
import .vorbis;
import .opus;
import .aac;
import .ac3;
import .wavpack;
import .ape;
import .mpc;
import .wma;

// Minimum `f32` capacity guaranteed to fit one decoded frame/packet of any supported codec
// (up to 120 ms 48 kHz 6-ch Opus = 5760 * 6 = 34560 samples; covers 6-ch FLAC 27648 & 6-ch HE-AAC SBR 12288).
const AUDIO_DECODE_CHUNK_MIN_F32: i64 = 34560;
const AUDIO_DOWNMIX_INV_SQRT2:    f32 = 0.70710678;

// Unified stateful streaming audio decoder owning inline sub-decoder state for
// WAV, AIFF, DSD, FLAC, ALAC, Ogg FLAC, MP3, Ogg Vorbis I, Ogg Opus, AAC, AC-3/E-AC-3,
// WavPack, Monkey's Audio (APE), Musepack (MPC), WMA, and raw PCM.
// Declare locally (`var dec = AudioDecoder { .. };`) or globally and pass by `AudioDecoder&`.
root struct AudioDecoder {
    format:           AudioFormat       = AudioFormat.Unknown,
    stream_info:      AudioStreamInfo   = AudioStreamInfo { .. },
    src_pos:          i64               = 0,
    data_start_pos:   i64               = 0,
    rebased_bytes:    i64               = 0,
    raw_channels:     u8                = 0,
    downmix_stereo:   bool              = false,
    raw_mode:         bool              = false,
    ready:            bool              = false,
    current_frame:    u64               = 0,
    seek_skip_frames: i64               = 0,
    raw_pcm_enc:      PcmSampleEncoding = PcmSampleEncoding.Unknown,
    raw_pcm_bps:      i64               = 0,
    wav:              WavDecoder        = WavDecoder { .. },
    aiff:             AiffDecoder       = AiffDecoder { .. },
    dsd:              DsdDecoder        = DsdDecoder { .. },
    flac:             FlacDecoder       = FlacDecoder { .. },
    alac:             AlacDecoder       = AlacDecoder { .. },
    ogg_flac:         OggFlacDecoder    = OggFlacDecoder { .. },
    mp3:              Mp3Decoder        = Mp3Decoder { .. },
    vorbis:           OggVorbisDecoder  = OggVorbisDecoder { .. },
    opus:             OggOpusDecoder    = OggOpusDecoder { .. },
    aac:              AacDecoder        = AacDecoder { .. },
    ac3:              Ac3Decoder        = Ac3Decoder { .. },
    wavpack:          WavPackDecoder    = WavPackDecoder { .. },
    ape:              ApeDecoder        = ApeDecoder { .. },
    mpc:              MpcDecoder        = MpcDecoder { .. },
    wma:              WmaDecoder        = WmaDecoder { .. },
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
    let slen = src.len;
    while pos + 3 <= slen && src[pos] == 'I' && src[pos + 1] == 'D' && src[pos + 2] == '3' {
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
        if (rem[0] == 'R' && rem[1] == 'I' && rem[2] == 'F' && rem[3] == 'F')
            || (rem[0] == 'R' && rem[1] == 'F' && rem[2] == '6' && rem[3] == '4') {
            guard rem.len >= 12 else { return AudioFormat.Unknown, CodecError.NeedMoreInput; }
            if rem[8] == 'W' && rem[9] == 'A' && rem[10] == 'V' && rem[11] == 'E' {
                return AudioFormat.Wav, CodecError.None;
            }
            return AudioFormat.Unknown, CodecError.InvalidMagic;
        }
        if rem[0] == 'F' && rem[1] == 'O' && rem[2] == 'R' && rem[3] == 'M' {
            guard rem.len >= 12 else { return AudioFormat.Unknown, CodecError.NeedMoreInput; }
            if rem[8] == 'A' && rem[9] == 'I' && rem[10] == 'F' && (rem[11] == 'F' || rem[11] == 'C') {
                return AudioFormat.Aiff, CodecError.None;
            }
            return AudioFormat.Unknown, CodecError.InvalidMagic;
        }
        if rem[0] == 'f' && rem[1] == 'L' && rem[2] == 'a' && rem[3] == 'C' {
            return AudioFormat.Flac, CodecError.None;
        }
        if rem[0] == 'D' && rem[1] == 'S' && rem[2] == 'D' && rem[3] == ' ' {
            return AudioFormat.Dsd, CodecError.None;
        }
        if rem[0] == 'F' && rem[1] == 'R' && rem[2] == 'M' && rem[3] == '8' {
            guard rem.len >= 16 else { return AudioFormat.Unknown, CodecError.NeedMoreInput; }
            if rem[12] == 'D' && rem[13] == 'S' && rem[14] == 'D' && rem[15] == ' ' {
                return AudioFormat.Dsd, CodecError.None;
            }
            return AudioFormat.Unknown, CodecError.InvalidMagic;
        }
        if rem[0] == 'w' && rem[1] == 'v' && rem[2] == 'p' && rem[3] == 'k' {
            return AudioFormat.WavPack, CodecError.None;
        }
        if rem[0] == 'M' && rem[1] == 'A' && rem[2] == 'C' && rem[3] == ' ' {
            return AudioFormat.Ape, CodecError.None;
        }
        if rem[0] == 'M' && rem[1] == 'P' && rem[2] == '+' && rem[3] != 0x07 && rem[3] != 0x17 {
            return AudioFormat.Unknown, CodecError.UnsupportedFormat;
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
        if codec_matches_prefix(rem, CODEC_ASF_HEADER_GUID[..]) {
            if rem.len < 16 {
                return AudioFormat.Unknown, CodecError.NeedMoreInput;
            }
            return AudioFormat.Unknown, CodecError.UnsupportedFormat;
        }
    } else {
        if had_id3
            || codec_matches_prefix(rem, "RIFF")
            || codec_matches_prefix(rem, "RF64")
            || codec_matches_prefix(rem, "FORM")
            || codec_matches_prefix(rem, "fLaC")
            || codec_matches_prefix(rem, "OggS")
            || codec_matches_prefix(rem, "DSD ")
            || codec_matches_prefix(rem, "FRM8")
            || codec_matches_prefix(rem, "wvpk")
            || codec_matches_prefix(rem, "MAC ")
            || codec_matches_prefix(rem, "MPCK")
            || codec_matches_prefix(rem, "MP+")
            || codec_matches_prefix(rem, CODEC_ASF_HEADER_GUID[..])
            || (rem[0] == 0x0B && (rem.len == 1 || rem[1] == 0x77))
            || (rem[0] == 0xFF && (rem.len == 1 || (rem[1] & 0xE0) == 0xE0)) {
            return AudioFormat.Unknown, CodecError.NeedMoreInput;
        }
        return AudioFormat.Unknown, CodecError.InvalidMagic;
    }

    if rem[0] == 0x0B && rem[1] == 0x77 {
        guard rem.len >= AC3_MIN_HEADER_BYTES else { return AudioFormat.Unknown, CodecError.NeedMoreInput; }
        let bsid: u8 = rem[5] >> 3;
        if bsid <= 10 {
            return AudioFormat.Ac3, CodecError.None;
        }
        if bsid <= 16 {
            return AudioFormat.Eac3, CodecError.None;
        }
        return AudioFormat.Unknown, CodecError.UnsupportedFormat;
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

inline fn audio_sync_downmix_flags<D>(dec: D&, enabled: bool) {
    dec.downmix_stereo = enabled;
    if dec.has_aac() {
        dec.aac_ref().set_downmix_stereo(enabled);
    }
    if dec.has_alac() {
        dec.alac_ref().set_downmix_stereo(enabled);
    }
    if dec.has_ac3() {
        dec.ac3_ref().set_downmix_stereo(enabled);
    }
    if dec.has_wma() {
        dec.wma_ref().set_downmix_stereo(enabled);
    }
}

// Clears active sub-decoder state while preserving `downmix_stereo` preference.
fn audio_decoder_clear_stream<D>(dec: D&) {
    dec.clear_stream_slots();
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
    dec.raw_pcm_enc = PcmSampleEncoding.Unknown;
    dec.raw_pcm_bps = 0;
}

// Resets all sub-decoder state, `downmix_stereo`, and cursor fields to uninitialized defaults.
fn reset(dec: AudioDecoder&) {
    codec_dec_reset(dec);
}

inline fn codec_dec_info<D>(dec: const D&) -> AudioStreamInfo {
    return dec.stream_info;
}

// Returns the parsed `AudioStreamInfo` descriptor (`format == Unknown` if not initialized).
inline fn info(dec: const AudioDecoder&) -> AudioStreamInfo {
    return codec_dec_info(dec);
}

inline fn codec_dec_is_ready<D>(dec: const D&) -> bool {
    return dec.ready;
}

// Returns `true` when `dec.init` or `dec.init_raw_*` succeeded and the decoder is ready.
inline fn is_ready(dec: const AudioDecoder&) -> bool {
    return codec_dec_is_ready(dec);
}

inline fn codec_dec_position_frames<D>(dec: const D&) -> u64 {
    return dec.current_frame + (dec.seek_skip_frames as! u64);
}

// Returns the current 0-based output frame index (equal to the next emitted PCM frame).
inline fn position_frames(dec: const AudioDecoder&) -> u64 {
    return codec_dec_position_frames(dec);
}

inline fn codec_dec_position_ms<D>(dec: const D&) -> u64 {
    guard dec.ready && dec.stream_info.sample_rate > 0 else { return 0; }
    let sr_u64: u64 = dec.stream_info.sample_rate;
    return (codec_dec_position_frames(dec) * 1000) / sr_u64;
}

// Returns the current playhead position in milliseconds (`0` if sample rate unknown).
inline fn position_ms(dec: const AudioDecoder&) -> u64 {
    return codec_dec_position_ms(dec);
}

inline fn wav_ref(dec: AudioDecoder&) -> WavDecoder& { return dec.wav; }
inline fn aiff_ref(dec: AudioDecoder&) -> AiffDecoder& { return dec.aiff; }
inline fn dsd_ref(dec: AudioDecoder&) -> DsdDecoder& { return dec.dsd; }
inline fn flac_ref(dec: AudioDecoder&) -> FlacDecoder& { return dec.flac; }
inline fn alac_ref(dec: AudioDecoder&) -> AlacDecoder& { return dec.alac; }
inline fn ogg_flac_ref(dec: AudioDecoder&) -> OggFlacDecoder& { return dec.ogg_flac; }
inline fn mp3_ref(dec: AudioDecoder&) -> Mp3Decoder& { return dec.mp3; }
inline fn vorbis_ref(dec: AudioDecoder&) -> OggVorbisDecoder& { return dec.vorbis; }
inline fn opus_ref(dec: AudioDecoder&) -> OggOpusDecoder& { return dec.opus; }
inline fn aac_ref(dec: AudioDecoder&) -> AacDecoder& { return dec.aac; }
inline fn ac3_ref(dec: AudioDecoder&) -> Ac3Decoder& { return dec.ac3; }
inline fn wavpack_ref(dec: AudioDecoder&) -> WavPackDecoder& { return dec.wavpack; }
inline fn ape_ref(dec: AudioDecoder&) -> ApeDecoder& { return dec.ape; }
inline fn mpc_ref(dec: AudioDecoder&) -> MpcDecoder& { return dec.mpc; }
inline fn wma_ref(dec: AudioDecoder&) -> WmaDecoder& { return dec.wma; }

inline fn has_wav(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_aiff(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_dsd(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_flac(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_alac(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_ogg_flac(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_mp3(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_vorbis(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_opus(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_aac(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_ac3(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_wavpack(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_ape(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_mpc(dec: const AudioDecoder&) -> bool { return true; }
inline fn has_wma(dec: const AudioDecoder&) -> bool { return true; }

inline fn ogg_flac_discard_pos(dec: const AudioDecoder&) -> i64 { return dec.ogg_flac.ogg.safe_discard_pos(); }
inline fn vorbis_discard_pos(dec: const AudioDecoder&) -> i64 { return dec.vorbis.ogg.safe_discard_pos(); }
inline fn opus_discard_pos(dec: const AudioDecoder&) -> i64 { return dec.opus.ogg.safe_discard_pos(); }
inline fn mpc_discard_pos(dec: const AudioDecoder&) -> i64 { return dec.mpc.safe_discard_pos(); }

fn clear_stream_slots(dec: AudioDecoder&) {
    match dec.format {
        Wav => { dec.wav = WavDecoder { .. }; },
        Aiff => { dec.aiff = AiffDecoder { .. }; },
        Dsd => { dec.dsd = DsdDecoder { .. }; },
        Flac => { dec.flac.reset(); },
        Alac => { dec.alac.reset(); },
        OggFlac => { dec.ogg_flac.reset(); },
        Mp3 => { dec.mp3.reset(); },
        OggVorbis => { dec.vorbis.reset(); },
        OggOpus => { dec.opus.reset(); },
        AacAdts => { dec.aac.reset(); },
        Ac3 => { dec.ac3.reset(); },
        Eac3 => { dec.ac3.reset(); },
        WavPack => { dec.wavpack.reset(); },
        Ape => { dec.ape.reset(); },
        Mpc => { dec.mpc.reset(); },
        Wma => { dec.wma.reset(); },
        Pcm => {},
        Unknown => {},
    }
}

fn codec_dec_reset<D>(dec: D&) {
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, false);
}

// Generic `cursor_offset` implementation shared across `AudioDecoder` and lazy daemon decoders.
inline fn codec_dec_cursor_offset<D>(dec: const D&) -> i64 {
    if !dec.ready || dec.raw_mode {
        return 0;
    }
    match dec.format {
        OggFlac => { return dec.src_pos + dec.ogg_flac_discard_pos(); },
        OggVorbis => { return dec.src_pos + dec.vorbis_discard_pos(); },
        OggOpus => { return dec.src_pos + dec.opus_discard_pos(); },
        Mpc => { return dec.src_pos + dec.mpc_discard_pos(); },
        Wav, Pcm, Aiff, Dsd, Flac, Alac, Mp3, AacAdts, Ac3, Eac3, WavPack, Ape, Wma, Unknown => {
            return dec.src_pos;
        },
    }
}

// Returns safe discard cursor in bytes from the start of `src`.
// Preserves active Ogg page headers so callers can discard `src[..cursor]` and call `rebase_input`.
inline fn cursor_offset(dec: const AudioDecoder&) -> i64 {
    return codec_dec_cursor_offset(dec);
}

// Generic `rebase_input` implementation shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_rebase_input<D>(dec: D&, consumed: i64) -> bool {
    guard consumed >= 0 else { return false; }
    if consumed == 0 {
        return true;
    }
    guard dec.ready && !dec.raw_mode else { return false; }

    match dec.format {
        OggFlac => {
            if consumed > dec.src_pos {
                guard dec.ogg_flac_ref().ogg.rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        OggVorbis => {
            if consumed > dec.src_pos {
                guard dec.vorbis_ref().ogg.rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        OggOpus => {
            if consumed > dec.src_pos {
                guard dec.opus_ref().ogg.rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        Mpc => {
            if consumed > dec.src_pos {
                guard dec.mpc_ref().rebase(consumed - dec.src_pos) else { return false; }
                dec.src_pos = 0;
            } else {
                dec.src_pos -= consumed;
            }
        },
        Unknown => {
            return false;
        },
        _ => {
            guard consumed <= dec.src_pos else { return false; }
            dec.src_pos -= consumed;
        },
    }

    dec.data_start_pos -= consumed;
    dec.rebased_bytes += consumed;
    return true;
}

// Shifts `dec` internal cursors cleanly after caller discards `consumed` prefix bytes from the
// streaming input buffer (enables O(1)-memory sliding-window decoding for live radio / MSE).
//
// Example:
//   let drop = dec.cursor_offset();
//   if drop > 0 { buf_shift(buf, drop); dec.rebase_input(drop); }
fn rebase_input(dec: AudioDecoder&, consumed: i64) -> bool {
    return codec_dec_rebase_input(dec, consumed);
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

// Generic `set_downmix_stereo` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_set_downmix_stereo<D>(dec: D&, enabled: bool) {
    audio_sync_downmix_flags(dec, enabled);
    if dec.ready && dec.raw_channels > 2 {
        dec.stream_info.channels = if enabled { 2 } else { dec.raw_channels };
    }
}

// Enables or disables automatic ITU-R BS.775 stereo downmix for multichannel (>2 ch) streams.
fn set_downmix_stereo(dec: AudioDecoder&, enabled: bool) {
    codec_dec_set_downmix_stereo(dec, enabled);
}

inline fn audio_sync_stream_channels<D>(dec: D&, raw_ch: u8) {
    dec.raw_channels = raw_ch;
    if dec.downmix_stereo && raw_ch > 2 {
        dec.stream_info.channels = 2;
    } else if raw_ch > 0 {
        dec.stream_info.channels = raw_ch;
    }
}

fn audio_init_ac3_stream<D>(dec: D&, rem: const u8[:], id3_off: i64) -> CodecError {
    let hdr, herr = ac3_parse_header(rem);
    if !herr.ok() {
        return herr;
    }
    if hdr.stream_type == Ac3StreamType.Reserved {
        return CodecError.ReservedField;
    }
    if hdr.stream_type == Ac3StreamType.Dependent {
        return CodecError.InvalidHeader;
    }
    guard hdr.channels >= 1 && hdr.channels <= AC3_MAX_CHANNELS else {
        return CodecError.UnsupportedChannelLayout;
    }
    guard rem.len >= hdr.frame_bytes else {
        return CodecError.NeedMoreInput;
    }

    var au_bytes: i64 = hdr.frame_bytes;
    var total_ch: i64 = hdr.channels;
    if hdr.is_eac3 {
        var n_dep: i64 = 0;
        let rlen = rem.len;
        while n_dep < 3 && au_bytes + AC3_MIN_HEADER_BYTES <= rlen {
            if rem[au_bytes] != AC3_SYNC_HI || rem[au_bytes + 1] != AC3_SYNC_LO {
                break;
            }
            let dhdr, derr = ac3_parse_header(rem[au_bytes..]);
            if !derr.ok() || dhdr.stream_type != Ac3StreamType.Dependent {
                break;
            }
            guard rem.len >= au_bytes + dhdr.frame_bytes else {
                return CodecError.NeedMoreInput;
            }
            guard total_ch + dhdr.channels <= AC3_MAX_CHANNELS else {
                return CodecError.UnsupportedChannelLayout;
            }
            total_ch += dhdr.channels;
            au_bytes += dhdr.frame_bytes;
            n_dep += 1;
        }
    }

    let keep_dm = dec.downmix_stereo;
    let ac3 .= dec.ac3_ref();
    ac3.reset();
    ac3.downmix_stereo = keep_dm;
    ac3.sample_rate = hdr.sample_rate;
    ac3.channels = total_ch as! u8;
    ac3.output_channels = if keep_dm && total_ch > 2 { 2 } else { total_ch as! u8 };
    ac3.acmod = hdr.acmod;
    ac3.lfe_on = hdr.lfe_on;
    ac3.is_eac3 = hdr.is_eac3;
    ac3.channel_mask = ac3_canon_channel_mask(hdr.acmod, hdr.lfe_on, total_ch);
    dec.format = if hdr.is_eac3 { AudioFormat.Eac3 } else { AudioFormat.Ac3 };
    dec.stream_info = ac3.to_audio_info();
    dec.stream_info.format = dec.format;
    dec.raw_channels = total_ch as! u8;
    dec.src_pos = id3_off;
    dec.data_start_pos = id3_off;
    return CodecError.None;
}

// Generic `init` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init<D>(dec: D&, src: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    var committed = false;
    defer if !committed {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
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
            let wav .= dec.wav_ref();
            wav = wav_dec;
            dec.format = AudioFormat.Wav;
            dec.stream_info = wav_dec.header.info;
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off + wav_dec.header.data_offset;
            dec.data_start_pos = dec.src_pos;
        },
        Aiff => {
            let aiff_dec, err = aiff_init(rem);
            if !err.ok() {
                return err;
            }
            let aiff .= dec.aiff_ref();
            aiff = aiff_dec;
            dec.format = AudioFormat.Aiff;
            dec.stream_info = aiff_dec.to_audio_info();
            dec.stream_info.format = AudioFormat.Aiff;
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off + aiff_dec.header.data_offset;
            dec.data_start_pos = dec.src_pos;
        },
        Dsd => {
            let dsd_dec, err = dsd_init(rem);
            if !err.ok() {
                return err;
            }
            let dsd .= dec.dsd_ref();
            dsd = dsd_dec;
            dec.format = AudioFormat.Dsd;
            dec.stream_info = dsd_dec.to_audio_info();
            dec.stream_info.format = AudioFormat.Dsd;
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off + dsd_dec.header.data_offset;
            dec.data_start_pos = dec.src_pos;
        },
        Flac => {
            let flac .= dec.flac_ref();
            flac.reset();
            let frame_off, err = flac.parse_stream_header(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.Flac;
            dec.stream_info = flac.stream_info.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off + frame_off;
            dec.data_start_pos = dec.src_pos;
        },
        OggFlac => {
            let ogg_flac .= dec.ogg_flac_ref();
            let err = ogg_flac.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggFlac;
            dec.stream_info = ogg_flac.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        OggVorbis => {
            let vorbis .= dec.vorbis_ref();
            let err = vorbis.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggVorbis;
            dec.stream_info = vorbis.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        OggOpus => {
            let opus .= dec.opus_ref();
            let err = opus.parse_headers(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.OggOpus;
            dec.stream_info = opus.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        WavPack => {
            let wv .= dec.wavpack_ref();
            let err = wv.init(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.WavPack;
            dec.stream_info = wv.to_audio_info();
            dec.stream_info.format = AudioFormat.WavPack;
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        Ape => {
            let ape .= dec.ape_ref();
            let err = ape.init(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.Ape;
            dec.stream_info = ape.to_audio_info();
            dec.stream_info.format = AudioFormat.Ape;
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        Mpc => {
            let mpc .= dec.mpc_ref();
            let err = mpc.init(rem);
            if !err.ok() {
                return err;
            }
            dec.format = AudioFormat.Mpc;
            dec.stream_info = mpc.to_audio_info();
            audio_sync_stream_channels(dec, dec.stream_info.channels);
            dec.src_pos = id3_off;
            dec.data_start_pos = id3_off;
        },
        Ac3 => {
            let err = audio_init_ac3_stream(dec, rem, id3_off);
            if !err.ok() {
                return err;
            }
        },
        Eac3 => {
            let err = audio_init_ac3_stream(dec, rem, id3_off);
            if !err.ok() {
                return err;
            }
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
            let mp3 .= dec.mp3_ref();
            mp3.reset();
            mp3.last_header = hdr;
            dec.format = AudioFormat.Mp3;
            dec.stream_info = hdr.to_audio_info();
            if sync_off + hdr.frame_bytes <= src.len {
                let xing, xok = mp3_parse_xing_header(src[sync_off..sync_off + hdr.frame_bytes], hdr);
                if xok {
                    mp3.xing = xing;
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
            let aac .= dec.aac_ref();
            aac.reset();
            aac.set_downmix_stereo(keep_dm);
            aac.last_header = hdr;
            aac.sample_rate = hdr.sample_rate;
            aac.core_sample_rate = hdr.sample_rate;
            aac.sr_idx = hdr.sr_idx;
            aac.raw_channels = hdr.channels;
            aac.channels = if aac.downmix_stereo && hdr.channels > 2 { 2 } else { hdr.channels };
            aac.is_adts = true;
            aac.initialized = true;
            dec.format = AudioFormat.AacAdts;
            dec.stream_info = aac.to_audio_info();
            dec.raw_channels = aac.raw_channels;
            dec.src_pos = sync_off;
            dec.data_start_pos = sync_off;
        },
        _ => {
            return CodecError.UnsupportedFormat;
        },
    }

    dec.ready = true;
    committed = true;
    return CodecError.None;
}

// Auto-detects audio format (skipping leading ID3v2 tags) and parses container/stream headers.
// Preserves `dec.downmix_stereo` and rolls `dec` back cleanly on any error.
//
// Example:
//   var dec = kometa_codec::AudioDecoder { .. };
//   let err = dec.init(audio_bytes);
//   assert(err.ok() && dec.is_ready());
fn init(dec: AudioDecoder&, src: const u8[:]) -> CodecError {
    return codec_dec_init(dec, src);
}

// Generic `flush_raw_state` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_flush_raw_state<D>(dec: D&) -> bool {
    guard dec.ready else { return false; }
    dec.seek_skip_frames = 0;
    dec.current_frame = 0;
    match dec.format {
        Wav => {
            dec.wav_ref().flush();
            return true;
        },
        Pcm => { return true; },
        Aiff => {
            dec.aiff_ref().flush();
            return true;
        },
        Dsd => {
            dec.dsd_ref().flush();
            return true;
        },
        Flac => {
            dec.flac_ref().ch_buf[0] = 0;
            return true;
        },
        Alac => {
            dec.alac_ref().flush();
            return true;
        },
        OggFlac => {
            return true;
        },
        Mp3 => {
            let mp3 .= dec.mp3_ref();
            let hdr = mp3.last_header;
            let xing = mp3.xing;
            mp3.reset();
            mp3.last_header = hdr;
            mp3.xing = xing;
            return true;
        },
        OggVorbis => {
            let v .= dec.vorbis_ref();
            v.has_prev = false;
            v.prev_n = 0;
            return true;
        },
        OggOpus => {
            let op .= dec.opus_ref();
            opus_reset_streams(op);
            op.skip_remaining = 0;
            return true;
        },
        AacAdts => {
            dec.aac_ref().flush_for_seek();
            return true;
        },
        Ac3 => {
            dec.ac3_ref().flush();
            return true;
        },
        Eac3 => {
            dec.ac3_ref().flush();
            return true;
        },
        WavPack => {
            dec.wavpack_ref().flush();
            return true;
        },
        Ape => {
            dec.ape_ref().flush_for_seek();
            return true;
        },
        Mpc => {
            dec.mpc_ref().flush();
            return true;
        },
        Wma => {
            dec.wma_ref().flush();
            return true;
        },
        Unknown => {
            return false;
        },
    }
}

// Prepares a raw-initialized `AudioDecoder` for a container seek (clears overlap, MDCT, synthesis,
// and bit-reservoir buffers while retaining container header/table/ASC state).
fn flush_raw_state(dec: AudioDecoder&) -> bool {
    return codec_dec_flush_raw_state(dec);
}

inline fn audio_finish_raw_opus_init<D>(dec: D&) {
    dec.format = AudioFormat.OggOpus;
    dec.raw_mode = true;
    dec.stream_info = dec.opus_ref().to_audio_info();
    audio_sync_stream_channels(dec, dec.stream_info.channels);
    dec.ready = true;
}

// Generic `init_raw_opus` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_opus<D>(dec: D&, head_bytes: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let op .= dec.opus_ref();
    let err = op.init_raw_head(head_bytes);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
        return err;
    }

    audio_finish_raw_opus_init(dec);
    return CodecError.None;
}

// Initializes `dec` in raw container-packet mode from an RFC 7845 `OpusHead` payload
// (e.g., WebM `CodecPrivate` or MP4 `dOps` synthesized `OpusHead`). Feed frames via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_opus(opus_head_bytes);
fn init_raw_opus(dec: AudioDecoder&, head_bytes: const u8[:]) -> CodecError {
    return codec_dec_init_raw_opus(dec, head_bytes);
}

// Generic `init_raw_opus_params` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_opus_params<D>(
    dec:               D&,
    channels:          u8,
    input_sample_rate: u32 = 48000,
    pre_skip:          u16 = 0,
    output_gain_q8:    i16 = 0,
) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let op .= dec.opus_ref();
    let err = op.init_raw_params(channels, input_sample_rate, pre_skip, output_gain_q8);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
        return err;
    }

    audio_finish_raw_opus_init(dec);
    return CodecError.None;
}

// Initializes `dec` in raw WebRTC/RTP packet mode without requiring an RFC 7845 `OpusHead`
// header (`channels`: 1 or 2). Feed frames via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_opus_params(2, 48000, 0, 0);
fn init_raw_opus_params(
    dec:               AudioDecoder&,
    channels:          u8,
    input_sample_rate: u32 = 48000,
    pre_skip:          u16 = 0,
    output_gain_q8:    i16 = 0,
) -> CodecError {
    return codec_dec_init_raw_opus_params(dec, channels, input_sample_rate, pre_skip, output_gain_q8);
}

// Generic `init_raw_vorbis` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_vorbis<D>(dec: D&, p0: const u8[:], p1: const u8[:], p2: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let v .= dec.vorbis_ref();
    let err = v.parse_header_packets(p0, p1, p2);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
        return err;
    }

    dec.format = AudioFormat.OggVorbis;
    dec.raw_mode = true;
    dec.stream_info = v.to_audio_info();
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
    return codec_dec_init_raw_vorbis(dec, p0, p1, p2);
}

// Generic `init_raw_flac` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_flac<D>(dec: D&, streaminfo: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let fl .= dec.flac_ref();
    let err = fl.init_raw_streaminfo(streaminfo);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
        return err;
    }

    dec.format = AudioFormat.Flac;
    dec.raw_mode = true;
    dec.stream_info = fl.stream_info.to_audio_info();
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
    return codec_dec_init_raw_flac(dec, streaminfo);
}

// Generic `init_raw_aac` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_aac<D>(dec: D&, asc: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let aac .= dec.aac_ref();
    let err = aac.init_raw_asc(asc);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
        return err;
    }

    dec.format = AudioFormat.AacAdts;
    dec.raw_mode = true;
    dec.raw_channels = aac.raw_channels;
    dec.stream_info = aac.to_audio_info();
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw container-packet mode from MPEG-4 `AudioSpecificConfig` bytes (`MP4 esds`).
// Feed raw access units via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_aac(asc_bytes);
fn init_raw_aac(dec: AudioDecoder&, asc: const u8[:]) -> CodecError {
    return codec_dec_init_raw_aac(dec, asc);
}

// Generic `init_raw_mp3` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_mp3<D>(dec: D&, sample_rate: u32 = 0, channels: u8 = 0) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    dec.mp3_ref().reset();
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

// Initializes `dec` in raw container-packet mode for self-framed MP3 samples (e.g., MP4 `.mp3`/`mp4a`).
// Feed one MP3 frame per `decode_raw_packet` call; `stream_info` populates automatically on frame 0.
fn init_raw_mp3(dec: AudioDecoder&, sample_rate: u32 = 0, channels: u8 = 0) -> CodecError {
    return codec_dec_init_raw_mp3(dec, sample_rate, channels);
}

// Generic `init_raw_alac` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_alac<D>(dec: D&, cookie: const u8[:]) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let alac .= dec.alac_ref();
    let err = alac_init_magic_cookie(alac, cookie);
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
        return err;
    }

    dec.format = AudioFormat.Alac;
    dec.raw_mode = true;
    dec.stream_info = alac.to_audio_info();
    dec.stream_info.format = AudioFormat.Alac;
    dec.raw_channels = alac.raw_channels;
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw container-packet mode from an ALAC `magic_cookie` (`24..36` bytes or `alac` box).
// Feed raw ALAC packets via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_alac(alac_cookie_bytes);
fn init_raw_alac(dec: AudioDecoder&, cookie: const u8[:]) -> CodecError {
    return codec_dec_init_raw_alac(dec, cookie);
}

// Generic `init_raw_ac3` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_ac3<D>(dec: D&, is_eac3: bool = false, sample_rate: u32 = 0, channels: u8 = 0) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let ac3 .= dec.ac3_ref();
    ac3.reset();
    ac3.downmix_stereo = keep_dm;
    ac3.is_eac3 = is_eac3;
    ac3.sample_rate = sample_rate;
    ac3.channels = channels;
    ac3.output_channels = if keep_dm && channels > 2 { 2 } else { channels };
    dec.format = if is_eac3 { AudioFormat.Eac3 } else { AudioFormat.Ac3 };
    dec.raw_mode = true;
    dec.stream_info = ac3.to_audio_info();
    dec.stream_info.format = dec.format;
    dec.raw_channels = channels;
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw container-packet mode for AC-3 (`is_eac3 = false`) or E-AC-3 (`is_eac3 = true`).
// Feed one access unit per `decode_raw_packet` call; `stream_info` refines automatically from frame 0.
//
// Example:
//   let err = dec.init_raw_ac3(true, 48000, 6);
fn init_raw_ac3(dec: AudioDecoder&, is_eac3: bool = false, sample_rate: u32 = 0, channels: u8 = 0) -> CodecError {
    return codec_dec_init_raw_ac3(dec, is_eac3, sample_rate, channels);
}

// Generic `init_raw_wma` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_wma<D>(
    dec:               D&,
    format_tag:        u16,
    channels:          u16,
    sample_rate:       u32,
    avg_bytes_per_sec: u32,
    block_align:       u16,
    bits_per_sample:   u16,
    codec_data:        const u8[:],
) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let wma .= dec.wma_ref();
    let err = wma_init_waveformat_into(
        wma, format_tag, channels, sample_rate, avg_bytes_per_sec, block_align, bits_per_sample, codec_data,
    );
    if !err.ok() {
        audio_decoder_clear_stream(dec);
        audio_sync_downmix_flags(dec, keep_dm);
        return err;
    }

    wma.set_downmix_stereo(keep_dm);
    dec.format = AudioFormat.Wma;
    dec.raw_mode = true;
    dec.raw_channels = channels as! u8;
    dec.stream_info = wma.to_audio_info();
    dec.stream_info.format = AudioFormat.Wma;
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw ASF packet mode for WMA (`0x0160`..`0x0163`) using `WAVEFORMATEX` parameters.
// Feed ASF packet payloads via `decode_raw_packet` (and an empty slice at EOF to flush OLA delay).
//
// Example:
//   let err = dec.init_raw_wma(0x0161, 2, 44100, 16000, 2973, 16, codec_data);
fn init_raw_wma(
    dec:               AudioDecoder&,
    format_tag:        u16,
    channels:          u16,
    sample_rate:       u32,
    avg_bytes_per_sec: u32,
    block_align:       u16,
    bits_per_sample:   u16,
    codec_data:        const u8[:],
) -> CodecError {
    return codec_dec_init_raw_wma(
        dec, format_tag, channels, sample_rate, avg_bytes_per_sec, block_align, bits_per_sample, codec_data,
    );
}

// Generic `init_raw_pcm` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_pcm<D>(
    dec:             D&,
    encoding:        PcmSampleEncoding,
    sample_rate:     u32,
    channels:        u8,
    bits_per_sample: u8 = 0,
) -> CodecError {
    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let bps = encoding.bytes_per_sample();
    guard bps > 0 else { return CodecError.UnsupportedFormat; }
    guard sample_rate > 0 && sample_rate <= 768000 else { return CodecError.UnsupportedSampleRate; }
    guard channels >= 1 && channels <= 8 else { return CodecError.UnsupportedChannelLayout; }

    let eff_bits: u8 = if bits_per_sample > 0 { bits_per_sample } else { (bps * 8) as! u8 };
    dec.raw_pcm_enc = encoding;
    dec.raw_pcm_bps = bps;
    dec.format = AudioFormat.Pcm;
    dec.raw_mode = true;
    dec.stream_info = AudioStreamInfo {
        format:          AudioFormat.Pcm,
        sample_rate:     sample_rate,
        channels:        channels,
        bits_per_sample: eff_bits,
        total_frames:    0,
    };
    audio_sync_stream_channels(dec, channels);
    dec.ready = true;
    return CodecError.None;
}

// Initializes `dec` in raw PCM / G.711 packet mode (`PcmSampleEncoding` from `codec/aiff.goose`).
// Feed packed interleaved PCM chunks via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_pcm(kometa_codec::PcmSampleEncoding.PcmI16Le, 48000, 2);
fn init_raw_pcm(
    dec:             AudioDecoder&,
    encoding:        PcmSampleEncoding,
    sample_rate:     u32,
    channels:        u8,
    bits_per_sample: u8 = 0,
) -> CodecError {
    return codec_dec_init_raw_pcm(dec, encoding, sample_rate, channels, bits_per_sample);
}

// Generic `init_raw_adpcm` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_init_raw_adpcm<D>(
    dec:               D&,
    encoding:          AdpcmEncoding,
    sample_rate:       u32,
    channels:          u8,
    block_align:       u16,
    samples_per_block: u16         = 0,
    extra_data:        const u8[:] = "",
) -> CodecError {
    guard encoding != AdpcmEncoding.None else { return CodecError.UnsupportedFormat; }
    guard sample_rate > 0 && sample_rate <= 768000 else { return CodecError.UnsupportedSampleRate; }
    guard channels >= 1 && channels <= 8 else { return CodecError.UnsupportedChannelLayout; }

    let keep_dm = dec.downmix_stereo;
    audio_decoder_clear_stream(dec);
    audio_sync_downmix_flags(dec, keep_dm);

    let ch_i64: i64 = channels;
    match encoding {
        MsAdpcm => {
            guard block_align >= 7 * ch_i64 else { return CodecError.InvalidHeader; }
            let max_spb = adpcm_ms_block_frames(block_align, ch_i64, 65535);
            guard max_spb >= 2 else { return CodecError.InvalidHeader; }
            var coeffs = adpcm_ms_default_coeffs();
            var parsed_spb: u16 = 0;
            if extra_data.len >= 4 {
                let c, pspb, perr = adpcm_ms_parse_fmt_extra(extra_data);
                guard perr.ok() else { return perr; }
                coeffs = c;
                parsed_spb = pspb;
            } else if extra_data.len != 0 {
                return CodecError.InvalidHeader;
            }
            let eff_spb: u16 = if samples_per_block > 0 {
                samples_per_block
            } else if parsed_spb > 0 {
                parsed_spb
            } else {
                max_spb as! u16
            };
            guard eff_spb >= 2 && eff_spb <= max_spb else { return CodecError.InvalidHeader; }
            let w .= dec.wav_ref();
            w = WavDecoder {
                header: WavHeader {
                    info: AudioStreamInfo {
                        format:          AudioFormat.Wav,
                        sample_rate:     sample_rate,
                        channels:        channels,
                        bits_per_sample: 4,
                        total_frames:    0xFFFF_FFFF_FFFF_FFFF,
                    },
                    encoding:          WavSampleEncoding.MsAdpcm,
                    block_align:       block_align,
                    samples_per_block: eff_spb,
                    adpcm_coeffs:      coeffs,
                    data_size:         0xFFFF_FFFF_FFFF_FFFF,
                    ..
                },
                initialized: true,
                ..
            };
            dec.format = AudioFormat.Wav;
            dec.raw_mode = true;
            dec.stream_info = AudioStreamInfo {
                format:          AudioFormat.Wav,
                sample_rate:     sample_rate,
                channels:        channels,
                bits_per_sample: 4,
                total_frames:    0,
            };
            audio_sync_stream_channels(dec, channels);
            dec.ready = true;
            return CodecError.None;
        },
        ImaWav => {
            guard block_align >= 4 * ch_i64 else { return CodecError.InvalidHeader; }
            let max_spb = adpcm_ima_wav_block_frames(block_align, ch_i64, 65535);
            guard max_spb >= 1 else { return CodecError.InvalidHeader; }
            var parsed_spb: u16 = 0;
            if extra_data.len >= 2 {
                parsed_spb = codec_read_le_u16(extra_data, 0);
            } else if extra_data.len != 0 {
                return CodecError.InvalidHeader;
            }
            let eff_spb: u16 = if samples_per_block > 0 {
                samples_per_block
            } else if parsed_spb > 0 {
                parsed_spb
            } else {
                max_spb as! u16
            };
            guard eff_spb >= 1 && eff_spb <= max_spb else { return CodecError.InvalidHeader; }
            let w .= dec.wav_ref();
            w = WavDecoder {
                header: WavHeader {
                    info: AudioStreamInfo {
                        format:          AudioFormat.Wav,
                        sample_rate:     sample_rate,
                        channels:        channels,
                        bits_per_sample: 4,
                        total_frames:    0xFFFF_FFFF_FFFF_FFFF,
                    },
                    encoding:          WavSampleEncoding.ImaAdpcm,
                    block_align:       block_align,
                    samples_per_block: eff_spb,
                    data_size:         0xFFFF_FFFF_FFFF_FFFF,
                    ..
                },
                initialized: true,
                ..
            };
            dec.format = AudioFormat.Wav;
            dec.raw_mode = true;
            dec.stream_info = AudioStreamInfo {
                format:          AudioFormat.Wav,
                sample_rate:     sample_rate,
                channels:        channels,
                bits_per_sample: 4,
                total_frames:    0,
            };
            audio_sync_stream_channels(dec, channels);
            dec.ready = true;
            return CodecError.None;
        },
        ImaQt => {
            let exp_ba = ch_i64 * ADPCM_QT_IMA4_PACKET_BYTES_PER_CH;
            let ba_i64: i64 = block_align;
            guard ba_i64 == 0 || ba_i64 == exp_ba else { return CodecError.InvalidHeader; }
            guard samples_per_block == 0 || samples_per_block == ADPCM_QT_IMA4_SAMPLES_PER_PACKET else {
                return CodecError.InvalidHeader;
            }
            let a .= dec.aiff_ref();
            a = AiffDecoder {
                header: AiffHeader {
                    sample_rate:     sample_rate,
                    channels:        channels,
                    bits_per_sample: 4,
                    block_align:     exp_ba as! u16,
                    data_size:       0xFFFF_FFFF_FFFF_FFFF,
                    total_frames:    0xFFFF_FFFF_FFFF_FFFF,
                    encoding:        PcmSampleEncoding.Unknown,
                    is_ima4:         true,
                    ..
                },
                initialized: true,
                ..
            };
            dec.format = AudioFormat.Aiff;
            dec.raw_mode = true;
            dec.stream_info = AudioStreamInfo {
                format:          AudioFormat.Aiff,
                sample_rate:     sample_rate,
                channels:        channels,
                bits_per_sample: 4,
                total_frames:    0,
            };
            audio_sync_stream_channels(dec, channels);
            dec.ready = true;
            return CodecError.None;
        },
        None => {
            return CodecError.UnsupportedFormat;
        },
    }
}

// Initializes `dec` in raw container-packet mode for WAV MS-ADPCM (`0x0002`), WAV IMA-ADPCM (`0x0011`),
// or QuickTime IMA4 (`AdpcmEncoding.ImaQt`), preserving `dec.downmix_stereo`. Feed blocks/packets via `decode_raw_packet`.
//
// Example:
//   let err = dec.init_raw_adpcm(kometa_codec::AdpcmEncoding.ImaQt, 44100, 2, 68);
fn init_raw_adpcm(
    dec:               AudioDecoder&,
    encoding:          AdpcmEncoding,
    sample_rate:       u32,
    channels:          u8,
    block_align:       u16,
    samples_per_block: u16         = 0,
    extra_data:        const u8[:] = "",
) -> CodecError {
    return codec_dec_init_raw_adpcm(dec, encoding, sample_rate, channels, block_align, samples_per_block, extra_data);
}

inline fn audio_sync_ac3_info<D>(dec: D&) {
    let prev_tot = dec.stream_info.total_frames;
    let ac3 .= dec.ac3_ref();
    if ac3.channels > 0 {
        dec.raw_channels = ac3.channels;
    }
    dec.format = if ac3.is_eac3 { AudioFormat.Eac3 } else { AudioFormat.Ac3 };
    dec.stream_info = ac3.to_audio_info();
    dec.stream_info.format = dec.format;
    if dec.stream_info.total_frames == 0 {
        dec.stream_info.total_frames = prev_tot;
    }
}

fn audio_decode_raw_pcm_chunk<D>(
    dec:     D&,
    pkt:     const u8[:],
    out_f32: f32[:],
    ch:      i64,
    cap_ch:  i64,
) -> DecodeResult {
    let frame_bytes = dec.raw_pcm_bps * ch;
    guard frame_bytes > 0 && ch > 0 && cap_ch > 0 else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    let avail_frames = pkt.len / frame_bytes;
    guard avail_frames > 0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
    let cap_frames = out_f32.len / cap_ch;
    guard cap_frames > 0 else { return DecodeResult { err: CodecError.OutputBufferTooSmall }; }
    let max_chunk_frames = AUDIO_DECODE_CHUNK_MIN_F32 / ch;
    let take_frames = min(avail_frames, min(cap_frames, max_chunk_frames));
    let sample_cnt = take_frames * ch;
    let bytes_used = take_frames * frame_bytes;
    let perr = pcm_decode_samples_f32(dec.raw_pcm_enc, pkt[..bytes_used], out_f32[..sample_cnt], sample_cnt);
    guard perr.ok() else { return DecodeResult { err: perr }; }
    return DecodeResult {
        bytes_consumed: bytes_used,
        frames_written: take_frames,
        err:            CodecError.None,
    };
}

// Decodes raw ADPCM blocks (`0x0002` MS-ADPCM / `0x0011` IMA-ADPCM) from `pkt` via `dec.wav_ref()`.
fn audio_decode_raw_wav_adpcm<D>(dec: D&, pkt: const u8[:], out_f32: f32[:]) -> DecodeResult {
    let w .= dec.wav_ref();
    let is_adpcm = w.header.encoding == WavSampleEncoding.MsAdpcm || w.header.encoding == WavSampleEncoding.ImaAdpcm;
    guard w.initialized && is_adpcm else { return DecodeResult { err: CodecError.UnsupportedFormat }; }
    let ch:      i64 = w.header.info.channels;
    let hdr_min: i64 = if w.header.encoding == WavSampleEncoding.MsAdpcm { 7 * ch } else { 4 * ch };
    guard pkt.len >= hdr_min else { return DecodeResult { err: CodecError.NeedMoreInput }; }
    if w.block_frame_off == 0 {
        w.header.data_size = pkt.len as! u64;
        w.bytes_read = 0;
        w.frames_decoded = 0;
    }
    return w.decode_chunk(pkt, out_f32);
}

// Decodes raw QuickTime `ima4` packets from `pkt` via `dec.aiff_ref()` (draining buffered remainder if `pkt` empty).
fn audio_decode_raw_aiff_ima4<D>(dec: D&, pkt: const u8[:], out_f32: f32[:]) -> DecodeResult {
    let a .= dec.aiff_ref();
    guard a.initialized && a.header.is_ima4 else { return DecodeResult { err: CodecError.UnsupportedFormat }; }
    if a.ima4_pkt_pos >= a.ima4_pkt_len {
        guard pkt.len >= a.header.block_align else { return DecodeResult { err: CodecError.NeedMoreInput }; }
        a.header.data_size = pkt.len as! u64;
        a.bytes_read = 0;
    } else if pkt.len == 0 {
        a.header.data_size = 0;
        a.bytes_read = 0;
    } else if a.bytes_read >= a.header.data_size {
        // New packet arrived while draining tail of previous packet; expose new packet cleanly.
        a.header.data_size = pkt.len as! u64;
        a.bytes_read = 0;
    }
    return a.decode_pcm(pkt, out_f32);
}

// Helper for decoding one raw packet on >2-ch externally-downmixed streams and downmixing to stereo.
fn audio_decode_raw_downmixed<D>(dec: D&, pkt: const u8[:], out_stereo: f32[:], raw_ch: i64) -> DecodeResult {
    guard out_stereo.len >= 2 else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }
    var raw_pcm: f32[AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; AUDIO_DECODE_CHUNK_MIN_F32];
    var res = DecodeResult { .. };
    match dec.format {
        OggOpus => { res = dec.opus_ref().decode_raw_packet(pkt, raw_pcm[..]); },
        OggVorbis => { res = dec.vorbis_ref().decode_raw_packet(pkt, raw_pcm[..]); },
        Flac => { res = dec.flac_ref().decode_frame_f32(pkt, raw_pcm[..]); },
        OggFlac => { res = dec.ogg_flac_ref().flac.decode_frame_f32(pkt, raw_pcm[..]); },
        Wav => {
            let max_frames = out_stereo.len / 2;
            let raw_cap_frames = AUDIO_DECODE_CHUNK_MIN_F32 / raw_ch;
            let take_frames = min(max_frames, raw_cap_frames);
            res = audio_decode_raw_wav_adpcm(dec, pkt, raw_pcm[..take_frames * raw_ch]);
        },
        Aiff => {
            let max_frames = out_stereo.len / 2;
            let raw_cap_frames = AUDIO_DECODE_CHUNK_MIN_F32 / raw_ch;
            let take_frames = min(max_frames, raw_cap_frames);
            res = audio_decode_raw_aiff_ima4(dec, pkt, raw_pcm[..take_frames * raw_ch]);
        },
        Pcm => {
            let max_frames = out_stereo.len / 2;
            let raw_cap_frames = AUDIO_DECODE_CHUNK_MIN_F32 / raw_ch;
            let take_frames = min(max_frames, raw_cap_frames);
            res = audio_decode_raw_pcm_chunk(dec, pkt, raw_pcm[..take_frames * raw_ch], raw_ch, raw_ch);
        },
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

// Generic `decode_raw_packet` shared across `AudioDecoder` and lazy daemon decoders.
fn codec_dec_decode_raw_packet<D>(dec: D&, pkt: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    guard dec.ready else { return DecodeResult { err: CodecError.InvalidHeader }; }
    let allow_empty = dec.format == AudioFormat.Wma
        || (dec.format == AudioFormat.Aiff && dec.aiff_ref().ima4_pkt_pos < dec.aiff_ref().ima4_pkt_len);
    if !allow_empty {
        guard pkt.len > 0 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
    }

    let ext_downmix = dec.downmix_stereo
        && dec.raw_channels > 2
        && dec.format != AudioFormat.AacAdts
        && dec.format != AudioFormat.Alac
        && dec.format != AudioFormat.Ac3
        && dec.format != AudioFormat.Eac3
        && dec.format != AudioFormat.Wma;
    if ext_downmix {
        let res = audio_decode_raw_downmixed(dec, pkt, out_interleaved_f32, dec.raw_channels);
        if res.err.ok() && res.frames_written > 0 {
            dec.current_frame += res.frames_written as! u64;
        }
        return res;
    }

    var res = DecodeResult { .. };
    match dec.format {
        OggOpus => {
            res = dec.opus_ref().decode_raw_packet(pkt, out_interleaved_f32);
        },
        OggVorbis => {
            res = dec.vorbis_ref().decode_raw_packet(pkt, out_interleaved_f32);
        },
        Flac => {
            res = dec.flac_ref().decode_frame_f32(pkt, out_interleaved_f32);
        },
        OggFlac => {
            res = dec.ogg_flac_ref().flac.decode_frame_f32(pkt, out_interleaved_f32);
        },
        Alac => {
            res = dec.alac_ref().decode_packet_f32(pkt, out_interleaved_f32);
        },
        AacAdts => {
            let aac .= dec.aac_ref();
            res = aac.decode_raw_block(pkt, out_interleaved_f32);
            if res.err.ok() {
                let cur_raw: u8 = if aac.raw_channels > 0 { aac.raw_channels } else { aac.channels };
                if cur_raw > 0 {
                    dec.raw_channels = cur_raw;
                }
                dec.stream_info = aac.to_audio_info();
            }
        },
        Ac3 => {
            res = dec.ac3_ref().decode_packet_f32(pkt, out_interleaved_f32);
            if res.err.ok() {
                audio_sync_ac3_info(dec);
            }
        },
        Eac3 => {
            res = dec.ac3_ref().decode_packet_f32(pkt, out_interleaved_f32);
            if res.err.ok() {
                audio_sync_ac3_info(dec);
            }
        },
        Wma => {
            res = dec.wma_ref().decode_packet_f32(pkt, out_interleaved_f32);
        },
        Wav => {
            res = audio_decode_raw_wav_adpcm(dec, pkt, out_interleaved_f32);
        },
        Aiff => {
            res = audio_decode_raw_aiff_ima4(dec, pkt, out_interleaved_f32);
        },
        Pcm => {
            let ch: i64 = dec.raw_channels;
            res = audio_decode_raw_pcm_chunk(dec, pkt, out_interleaved_f32, ch, ch);
        },
        Mp3 => {
            let mp3 .= dec.mp3_ref();
            let iter_hdr = mp3.last_header;
            let iter_seen = mp3.frames_seen;
            res = mp3.decode_frame(pkt, out_interleaved_f32);
            if !res.err.ok() {
                mp3.last_header = iter_hdr;
                mp3.frames_seen = iter_seen;
                return res;
            }
            if mp3.last_header.sample_rate > 0 {
                let info_now = mp3.last_header.to_audio_info();
                dec.raw_channels = info_now.channels;
                dec.stream_info.sample_rate = info_now.sample_rate;
                dec.stream_info.channels = info_now.channels;
                dec.stream_info.bits_per_sample = info_now.bits_per_sample;
            }
        },
        _ => {
            return DecodeResult { err: CodecError.UnsupportedFormat };
        },
    }

    if res.err.ok() && res.frames_written > 0 {
        dec.current_frame += res.frames_written as! u64;
    }
    return res;
}

// Decodes one container-demuxed elementary packet `pkt` after `init_raw_*`
// (Opus, Vorbis, FLAC, AAC, MP3, ALAC, AC-3/E-AC-3, WMA, or raw PCM).
// Automatically honors `dec.downmix_stereo`, updates stream metadata, and tracks `position_frames`.
//
// Example:
//   let res = dec.decode_raw_packet(packet_bytes, pcm_buf);
fn decode_raw_packet(dec: AudioDecoder&, pkt: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    return codec_dec_decode_raw_packet(dec, pkt, out_interleaved_f32);
}

// Seeks non-raw `src` stream to exact 0-based `target_frame`, resetting sub-decoder state cleanly
// across WAV, AIFF, DSD, FLAC, MP3, Ogg, ADTS AAC, AC-3/E-AC-3, WavPack, APE, and MPC.
// Sets `seek_skip_frames` so subsequent `decode_chunk` calls begin exactly at `target_frame`.
//
// Example:
//   let err = dec.seek_to_frame(audio_bytes, 48000);
fn codec_dec_seek_to_frame<D>(dec: D&, src: const u8[:], target_frame: u64) -> CodecError {
    guard dec.ready && !dec.raw_mode else { return CodecError.InvalidHeader; }
    guard dec.data_start_pos >= 0 && dec.data_start_pos <= src.len else {
        return CodecError.NeedMoreInput;
    }

    match dec.format {
        Wav => {
            let landed, off, err = dec.wav_ref().seek_to_frame(target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + off;
            dec.current_frame = landed;
            dec.seek_skip_frames = 0;
            return CodecError.None;
        },
        Aiff => {
            let tot = dec.aiff_ref().header.total_frames;
            let clamped = if target_frame > tot { tot } else { target_frame };
            let landed, off, err = dec.aiff_ref().seek_to_frame(clamped);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if clamped > landed { (clamped - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        Dsd => {
            let landed, off, err = dec.dsd_ref().seek_to_frame(target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + off;
            dec.current_frame = landed;
            dec.seek_skip_frames = 0;
            return CodecError.None;
        },
        Flac => {
            let byte_off, landed, err = dec.flac_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + byte_off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        Mp3 => {
            let byte_off, landed, err = dec.mp3_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + byte_off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        OggFlac => {
            let landed, err = dec.ogg_flac_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        OggVorbis => {
            let landed, err = dec.vorbis_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        OggOpus => {
            let landed, err = dec.opus_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        WavPack => {
            let byte_off, landed, err = dec.wavpack_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + byte_off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        Ape => {
            let off, skip, err = dec.ape_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + off;
            let clamped = min(target_frame, dec.stream_info.total_frames);
            dec.current_frame = if clamped > skip { clamped - skip } else { 0 };
            dec.seek_skip_frames = skip as! i64;
            return CodecError.None;
        },
        Mpc => {
            let _, landed, err = dec.mpc_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        Ac3 => {
            let byte_off, landed, err = dec.ac3_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + byte_off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        Eac3 => {
            let byte_off, landed, err = dec.ac3_ref().seek_to_frame(src[dec.data_start_pos..], target_frame);
            if !err.ok() { return err; }
            dec.src_pos = dec.data_start_pos + byte_off;
            dec.current_frame = landed;
            dec.seek_skip_frames = if target_frame > landed { (target_frame - landed) as! i64 } else { 0 };
            return CodecError.None;
        },
        AacAdts => {
            let slen = src.len;
            let target: i64 = if target_frame > 0x7FFF_FFFF_FFFF_FFFF { (0x7FFF_FFFF_FFFF_FFFF as! i64) } else { target_frame as! i64 };
            let spf:    i64 = if dec.aac_ref().samples_per_frame > 0 { dec.aac_ref().samples_per_frame } else { 1024 };
            var pos: i64 = dec.data_start_pos;
            var cur: i64 = 0;
            while target > 0 && pos < slen {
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
                    let next_f = cur + shdr.num_raw_blocks * spf;
                    if next_f > target || pos + shdr.frame_bytes > slen {
                        break;
                    }
                    cur = next_f;
                    pos += shdr.frame_bytes;
                    continue;
                }
                let next_f = cur + hdr.num_raw_blocks * spf;
                if next_f > target || pos + hdr.frame_bytes > slen {
                    break;
                }
                cur = next_f;
                pos += hdr.frame_bytes;
            }
            let _ = codec_dec_flush_raw_state(dec);
            dec.src_pos = pos;
            let cur_u64 = cur as! u64;
            dec.current_frame = cur_u64;
            let rem_skip = if target_frame > cur_u64 { target_frame - cur_u64 } else { 0 };
            dec.seek_skip_frames = if rem_skip > 0x7FFF_FFFF_FFFF_FFFF { (0x7FFF_FFFF_FFFF_FFFF as! i64) } else { rem_skip as! i64 };
            return CodecError.None;
        },
        Alac, Wma, Pcm, Unknown => {
            return CodecError.UnsupportedFormat;
        },
    }
}

fn seek_to_frame(dec: AudioDecoder&, src: const u8[:], target_frame: u64) -> CodecError {
    return codec_dec_seek_to_frame(dec, src, target_frame);
}

// Seeks non-raw `src` stream to exact `target_ms` milliseconds (`target_frame = target_ms * sample_rate / 1000`).
//
// Example:
//   let err = dec.seek_to_ms(audio_bytes, 1500);
fn codec_dec_seek_to_ms<D>(dec: D&, src: const u8[:], target_ms: u64) -> CodecError {
    guard dec.ready && dec.stream_info.sample_rate > 0 else { return CodecError.InvalidHeader; }
    let sr_u64: u64 = dec.stream_info.sample_rate;
    let target_frame: u64 = if target_ms <= 0xFFFF_FFFF_FFFF_FFFF / sr_u64 {
        (target_ms * sr_u64) / 1000
    } else {
        let whole = target_ms / 1000;
        let rem = target_ms % 1000;
        let hi = if whole <= 0xFFFF_FFFF_FFFF_FFFF / sr_u64 { whole * sr_u64 } else { 0xFFFF_FFFF_FFFF_FFFF };
        let tail = (rem * sr_u64) / 1000;
        if tail <= 0xFFFF_FFFF_FFFF_FFFF - hi { hi + tail } else { 0xFFFF_FFFF_FFFF_FFFF }
    };
    return codec_dec_seek_to_frame(dec, src, target_frame);
}

fn seek_to_ms(dec: AudioDecoder&, src: const u8[:], target_ms: u64) -> CodecError {
    return codec_dec_seek_to_ms(dec, src, target_ms);
}

// Helper for decoding one stream chunk on >2-ch non-AAC formats and downmixing into `out_stereo`.
fn audio_decode_stream_downmixed<D>(dec: D&, src: const u8[:], out_stereo: f32[:], raw_ch: i64) -> DecodeResult {
    guard out_stereo.len >= 2 else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }
    var raw_pcm: f32[AUDIO_DECODE_CHUNK_MIN_F32] = [0.0; AUDIO_DECODE_CHUNK_MIN_F32];
    let max_frames = out_stereo.len / 2;
    let raw_cap_frames = AUDIO_DECODE_CHUNK_MIN_F32 / raw_ch;
    let take_frames = if max_frames < raw_cap_frames { max_frames } else { raw_cap_frames };
    let cap_s = take_frames * raw_ch;
    var res = DecodeResult { .. };
    match dec.format {
        Wav => {
            res = dec.wav_ref().decode_chunk(src[dec.src_pos..], raw_pcm[..cap_s]);
            if res.err.ok() { dec.src_pos += res.bytes_consumed; }
        },
        Aiff => {
            res = dec.aiff_ref().decode_pcm(src[dec.src_pos..], raw_pcm[..cap_s]);
            if res.err.ok() { dec.src_pos += res.bytes_consumed; }
        },
        Dsd => {
            res = dec.dsd_ref().decode_chunk(src[dec.src_pos..], raw_pcm[..cap_s]);
            if res.err.ok() { dec.src_pos += res.bytes_consumed; }
        },
        WavPack => {
            res = dec.wavpack_ref().decode_chunk(src[dec.src_pos..], raw_pcm[..cap_s]);
            if res.err.ok() { dec.src_pos += res.bytes_consumed; }
        },
        Flac => {
            res = dec.flac_ref().decode_frame_f32(src[dec.src_pos..], raw_pcm[..]);
            if res.err.ok() { dec.src_pos += res.bytes_consumed; }
        },
        OggFlac => {
            res = dec.ogg_flac_ref().decode_packet_f32(src[dec.src_pos..], raw_pcm[..]);
        },
        OggVorbis => {
            res = dec.vorbis_ref().decode_packet(src[dec.src_pos..], raw_pcm[..]);
        },
        OggOpus => {
            res = dec.opus_ref().decode_packet(src[dec.src_pos..], raw_pcm[..]);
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

// Advances `dec.current_frame` and trims pending `dec.seek_skip_frames` from `out_interleaved_f32`.
// Returns `(done, res)` so callers continue looping when all decoded frames were skipped.
fn audio_finish_decoded_frames<D>(
    dec:                 D&,
    out_interleaved_f32: f32[:],
    total_consumed:      i64,
    frames_written:      i64,
) -> bool, DecodeResult {
    dec.current_frame += frames_written as! u64;
    if dec.seek_skip_frames > 0 {
        let drop = if dec.seek_skip_frames < frames_written { dec.seek_skip_frames } else { frames_written };
        let keep = frames_written - drop;
        let out_ch: i64 = dec.stream_info.channels;
        dec.seek_skip_frames -= drop;
        if keep > 0 && out_ch > 0 {
            let drop_s = drop * out_ch;
            let keep_s = keep * out_ch;
            for i in keep_s {
                out_interleaved_f32[i] = out_interleaved_f32[drop_s + i];
            }
            return true, DecodeResult {
                bytes_consumed: total_consumed,
                frames_written: keep,
                err:            CodecError.None,
            };
        }
        return false, DecodeResult { .. };
    }
    return true, DecodeResult {
        bytes_consumed: total_consumed,
        frames_written: frames_written,
        err:            CodecError.None,
    };
}

// Dedicated DSD chunk helper keeping `DsdDecoder` rollback stack frames off sibling codec paths.
fn audio_decode_dsd_chunk<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    let entry_src_pos = dec.src_pos;
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    var saved_dsd = dec.dsd_ref();
    let use_downmix = dec.downmix_stereo && dec.raw_channels > 2;
    var res = DecodeResult { .. };
    if use_downmix {
        res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
    } else {
        res = dec.dsd_ref().decode_chunk(src[dec.src_pos..], out_interleaved_f32);
        if res.err.ok() {
            dec.src_pos += res.bytes_consumed;
        }
    }
    if !res.err.ok() {
        var dsd_r .= dec.dsd_ref();
        dsd_r = saved_dsd;
        dec.src_pos = entry_src_pos;
        dec.seek_skip_frames = entry_seek_skip;
        dec.current_frame = entry_cur_frame;
        return DecodeResult { err: res.err };
    }
    if res.frames_written > 0 {
        let _, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, res.bytes_consumed, res.frames_written);
        return final_res;
    }
    return DecodeResult {
        bytes_consumed: res.bytes_consumed,
        frames_written: 0,
        err:            CodecError.None,
    };
}

// Slow-path AC-3 / E-AC-3 chunk helper when discarding seek-skip frames (uses compact ~8.2 KiB persistent snapshot).
fn audio_decode_ac3_chunk_skip<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    let entry_src_pos = dec.src_pos;
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    let saved_snap = ac3_save_persistent(dec.ac3_ref());
    var total_consumed: i64 = 0;
    loop {
        if dec.src_pos >= src.len {
            return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
        }
        let iter_src_pos = dec.src_pos;
        let iter_snap = ac3_save_persistent(dec.ac3_ref());
        let res = dec.ac3_ref().decode_frame_f32(src[dec.src_pos..], out_interleaved_f32);
        if !res.err.ok() {
            if res.err == CodecError.OutputBufferTooSmall {
                ac3_restore_persistent(dec.ac3_ref(), saved_snap);
                dec.src_pos = entry_src_pos;
                dec.seek_skip_frames = entry_seek_skip;
                dec.current_frame = entry_cur_frame;
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            ac3_restore_persistent(dec.ac3_ref(), iter_snap);
            dec.src_pos = iter_src_pos;
            return DecodeResult { bytes_consumed: total_consumed, err: res.err };
        }
        dec.src_pos += res.bytes_consumed;
        total_consumed += res.bytes_consumed;
        audio_sync_ac3_info(dec);
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return DecodeResult { bytes_consumed: total_consumed, frames_written: 0, err: CodecError.None };
        }
        if res.frames_written > 0 {
            let done, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, total_consumed, res.frames_written);
            if done {
                return final_res;
            }
        }
    }
}

// Dedicated AC-3 / E-AC-3 chunk helper keeping persistent snapshot stack frames off the hot path.
fn audio_decode_ac3_chunk<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    if dec.seek_skip_frames > 0 {
        return audio_decode_ac3_chunk_skip(dec, src, out_interleaved_f32);
    }
    if dec.src_pos >= src.len {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }
    let res = dec.ac3_ref().decode_frame_f32(src[dec.src_pos..], out_interleaved_f32);
    if !res.err.ok() {
        return DecodeResult { err: res.err };
    }
    dec.src_pos += res.bytes_consumed;
    audio_sync_ac3_info(dec);
    if res.frames_written == 0 && res.bytes_consumed == 0 {
        return DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
    }
    if res.frames_written > 0 {
        let _, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, res.bytes_consumed, res.frames_written);
        return final_res;
    }
    return DecodeResult {
        bytes_consumed: res.bytes_consumed,
        frames_written: 0,
        err:            CodecError.None,
    };
}

// Dedicated WavPack chunk helper keeping `WavPackDecoder` snapshot stack frames off sibling codecs.
fn audio_decode_wavpack_chunk<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    let entry_src_pos = dec.src_pos;
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    var saved_wv = dec.wavpack_ref();
    let use_downmix = dec.downmix_stereo && dec.raw_channels > 2;
    var total_consumed: i64 = 0;
    loop {
        if dec.src_pos >= src.len {
            return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
        }
        let iter_src_pos = dec.src_pos;
        let iter_wv = dec.wavpack_ref();
        var res = DecodeResult { .. };
        if use_downmix {
            res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
        } else {
            res = dec.wavpack_ref().decode_chunk(src[dec.src_pos..], out_interleaved_f32);
            if res.err.ok() {
                dec.src_pos += res.bytes_consumed;
            }
        }
        if !res.err.ok() {
            if res.err == CodecError.OutputBufferTooSmall {
                var wv_r .= dec.wavpack_ref();
                wv_r = saved_wv;
                dec.src_pos = entry_src_pos;
                dec.seek_skip_frames = entry_seek_skip;
                dec.current_frame = entry_cur_frame;
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            var wv_r .= dec.wavpack_ref();
            wv_r = iter_wv;
            dec.src_pos = iter_src_pos;
            return DecodeResult { bytes_consumed: total_consumed, err: res.err };
        }
        total_consumed += res.bytes_consumed;
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return DecodeResult { bytes_consumed: total_consumed, frames_written: 0, err: CodecError.None };
        }
        if res.frames_written > 0 {
            let done, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, total_consumed, res.frames_written);
            if done {
                return final_res;
            }
        }
    }
}

fn audio_decode_mp3_chunk<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    let entry_src_pos = dec.src_pos;
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    let entry_mp3_hdr = dec.mp3_ref().last_header;
    let entry_mp3_seen = dec.mp3_ref().frames_seen;
    var total_consumed: i64 = 0;
    loop {
        if dec.src_pos >= src.len {
            return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
        }
        let rem = src[dec.src_pos..];
        if codec_is_id3v1_tail(rem) {
            dec.src_pos = src.len;
            return DecodeResult { bytes_consumed: total_consumed, err: CodecError.NeedMoreInput };
        }
        let iter_src_pos = dec.src_pos;
        let iter_mp3_hdr = dec.mp3_ref().last_header;
        let iter_mp3_seen = dec.mp3_ref().frames_seen;
        let res = dec.mp3_ref().decode_frame(rem, out_interleaved_f32);
        if !res.err.ok() {
            if res.err == CodecError.OutputBufferTooSmall {
                dec.src_pos = entry_src_pos;
                dec.seek_skip_frames = entry_seek_skip;
                dec.current_frame = entry_cur_frame;
                dec.mp3_ref().last_header = entry_mp3_hdr;
                dec.mp3_ref().frames_seen = entry_mp3_seen;
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            dec.src_pos = iter_src_pos;
            dec.mp3_ref().last_header = iter_mp3_hdr;
            dec.mp3_ref().frames_seen = iter_mp3_seen;
            return DecodeResult { bytes_consumed: total_consumed, err: res.err };
        }
        dec.src_pos += res.bytes_consumed;
        total_consumed += res.bytes_consumed;
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return DecodeResult { bytes_consumed: total_consumed, frames_written: 0, err: CodecError.None };
        }
        if res.frames_written > 0 {
            let done, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, total_consumed, res.frames_written);
            if done {
                return final_res;
            }
        }
    }
}

fn audio_decode_ogg_chunk<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    let entry_src_pos = dec.src_pos;
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    let entry_ogg = if dec.format == AudioFormat.OggVorbis {
        ogg_save_cursor(dec.vorbis_ref().ogg)
    } else if dec.format == AudioFormat.OggFlac {
        ogg_save_cursor(dec.ogg_flac_ref().ogg)
    } else {
        ogg_save_cursor(dec.opus_ref().ogg)
    };
    let entry_vorbis_has_prev = if dec.format == AudioFormat.OggVorbis { dec.vorbis_ref().has_prev } else { false };
    let entry_vorbis_prev_n = if dec.format == AudioFormat.OggVorbis { dec.vorbis_ref().prev_n } else { 0 };
    let entry_opus_skip = if dec.format == AudioFormat.OggOpus { dec.opus_ref().skip_remaining } else { 0 };
    var total_consumed: i64 = 0;
    loop {
        let use_downmix = dec.downmix_stereo && dec.raw_channels > 2;
        let iter_src_pos = dec.src_pos;
        let iter_ogg = if dec.format == AudioFormat.OggVorbis {
            ogg_save_cursor(dec.vorbis_ref().ogg)
        } else if dec.format == AudioFormat.OggFlac {
            ogg_save_cursor(dec.ogg_flac_ref().ogg)
        } else {
            ogg_save_cursor(dec.opus_ref().ogg)
        };
        let iter_vorbis_hp = if dec.format == AudioFormat.OggVorbis { dec.vorbis_ref().has_prev } else { false };
        let iter_vorbis_pn = if dec.format == AudioFormat.OggVorbis { dec.vorbis_ref().prev_n } else { 0 };
        let iter_opus_skip = if dec.format == AudioFormat.OggOpus { dec.opus_ref().skip_remaining } else { 0 };

        var res = DecodeResult { .. };
        if use_downmix {
            res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
        } else if dec.format == AudioFormat.OggFlac {
            res = dec.ogg_flac_ref().decode_packet_f32(src[dec.src_pos..], out_interleaved_f32);
        } else if dec.format == AudioFormat.OggVorbis {
            res = dec.vorbis_ref().decode_packet(src[dec.src_pos..], out_interleaved_f32);
        } else {
            res = dec.opus_ref().decode_packet(src[dec.src_pos..], out_interleaved_f32);
        }
        if !res.err.ok() {
            if res.err == CodecError.OutputBufferTooSmall {
                dec.src_pos = entry_src_pos;
                dec.seek_skip_frames = entry_seek_skip;
                dec.current_frame = entry_cur_frame;
                if dec.format == AudioFormat.OggFlac {
                    ogg_restore_cursor(dec.ogg_flac_ref().ogg, entry_ogg);
                } else if dec.format == AudioFormat.OggVorbis {
                    ogg_restore_cursor(dec.vorbis_ref().ogg, entry_ogg);
                    if !entry_vorbis_has_prev {
                        dec.vorbis_ref().has_prev = false;
                        dec.vorbis_ref().prev_n = 0;
                    } else {
                        dec.vorbis_ref().has_prev = true;
                        dec.vorbis_ref().prev_n = entry_vorbis_prev_n;
                    }
                } else {
                    ogg_restore_cursor(dec.opus_ref().ogg, entry_ogg);
                    dec.opus_ref().skip_remaining = entry_opus_skip;
                }
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            dec.src_pos = iter_src_pos;
            if dec.format == AudioFormat.OggFlac {
                ogg_restore_cursor(dec.ogg_flac_ref().ogg, iter_ogg);
            } else if dec.format == AudioFormat.OggVorbis {
                ogg_restore_cursor(dec.vorbis_ref().ogg, iter_ogg);
                dec.vorbis_ref().has_prev = iter_vorbis_hp;
                dec.vorbis_ref().prev_n = iter_vorbis_pn;
            } else {
                ogg_restore_cursor(dec.opus_ref().ogg, iter_ogg);
                dec.opus_ref().skip_remaining = iter_opus_skip;
            }
            return DecodeResult { bytes_consumed: total_consumed, err: res.err };
        }
        total_consumed += res.bytes_consumed;
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return DecodeResult { bytes_consumed: total_consumed, frames_written: 0, err: CodecError.None };
        }
        if res.frames_written > 0 {
            let done, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, total_consumed, res.frames_written);
            if done {
                return final_res;
            }
        }
    }
}

fn audio_decode_mpc_chunk<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    let entry_src_pos = dec.src_pos;
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    let entry_mpc = mpc_save_cursor(dec.mpc_ref());
    var total_consumed: i64 = 0;
    loop {
        let iter_src_pos = dec.src_pos;
        let iter_mpc = mpc_save_cursor(dec.mpc_ref());
        let res = dec.mpc_ref().decode_chunk(src[dec.src_pos..], out_interleaved_f32);
        if !res.err.ok() {
            if res.err == CodecError.OutputBufferTooSmall {
                dec.src_pos = entry_src_pos;
                dec.seek_skip_frames = entry_seek_skip;
                dec.current_frame = entry_cur_frame;
                mpc_restore_cursor(dec.mpc_ref(), entry_mpc);
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            dec.src_pos = iter_src_pos;
            mpc_restore_cursor(dec.mpc_ref(), iter_mpc);
            return DecodeResult { bytes_consumed: total_consumed, err: res.err };
        }
        total_consumed += res.bytes_consumed;
        if res.frames_written == 0 && res.bytes_consumed == 0 {
            return DecodeResult { bytes_consumed: total_consumed, frames_written: 0, err: CodecError.None };
        }
        if res.frames_written > 0 {
            let done, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, total_consumed, res.frames_written);
            if done {
                return final_res;
            }
        }
    }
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
fn codec_dec_decode_chunk<D>(dec: D&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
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
    if dec.format == AudioFormat.Dsd {
        return audio_decode_dsd_chunk(dec, src, out_interleaved_f32);
    }
    if dec.format == AudioFormat.Ac3 || dec.format == AudioFormat.Eac3 {
        return audio_decode_ac3_chunk(dec, src, out_interleaved_f32);
    }
    if dec.format == AudioFormat.WavPack {
        return audio_decode_wavpack_chunk(dec, src, out_interleaved_f32);
    }
    if dec.format == AudioFormat.Mp3 {
        return audio_decode_mp3_chunk(dec, src, out_interleaved_f32);
    }
    if dec.format == AudioFormat.OggFlac || dec.format == AudioFormat.OggVorbis || dec.format == AudioFormat.OggOpus {
        return audio_decode_ogg_chunk(dec, src, out_interleaved_f32);
    }
    if dec.format == AudioFormat.Mpc {
        return audio_decode_mpc_chunk(dec, src, out_interleaved_f32);
    }

    let entry_src_pos = dec.src_pos;
    let entry_seek_skip = dec.seek_skip_frames;
    let entry_cur_frame = dec.current_frame;
    let entry_wav_bytes_read = if dec.format == AudioFormat.Wav { dec.wav_ref().bytes_read } else { 0 };
    let entry_wav_frames_decoded = if dec.format == AudioFormat.Wav { dec.wav_ref().frames_decoded } else { 0 };
    let entry_wav_block_off = if dec.format == AudioFormat.Wav { dec.wav_ref().block_frame_off } else { 0 };
    let entry_aiff_bytes_read = if dec.format == AudioFormat.Aiff { dec.aiff_ref().bytes_read } else { 0 };
    let entry_aiff_pkt_pos = if dec.format == AudioFormat.Aiff { dec.aiff_ref().ima4_pkt_pos } else { 0 };
    let entry_aiff_pkt_len = if dec.format == AudioFormat.Aiff { dec.aiff_ref().ima4_pkt_len } else { 0 };
    let entry_aiff_ima4 = if dec.format == AudioFormat.Aiff { dec.aiff_ref().ima4_state } else { AdpcmImaQtState { .. } };

    var total_consumed: i64 = 0;
    loop {
        var res = DecodeResult { .. };
        let use_downmix = dec.downmix_stereo && dec.raw_channels > 2 && dec.format != AudioFormat.AacAdts && dec.format != AudioFormat.Ac3 && dec.format != AudioFormat.Eac3 && dec.format != AudioFormat.Alac && dec.format != AudioFormat.Wma;
        let iter_src_pos = dec.src_pos;
        let iter_wav_bytes_read = if dec.format == AudioFormat.Wav { dec.wav_ref().bytes_read } else { 0 };
        let iter_wav_frames_decoded = if dec.format == AudioFormat.Wav { dec.wav_ref().frames_decoded } else { 0 };
        let iter_wav_block_off = if dec.format == AudioFormat.Wav { dec.wav_ref().block_frame_off } else { 0 };
        let iter_aiff_bytes_read = if dec.format == AudioFormat.Aiff { dec.aiff_ref().bytes_read } else { 0 };
        let iter_aiff_pkt_pos = if dec.format == AudioFormat.Aiff { dec.aiff_ref().ima4_pkt_pos } else { 0 };
        let iter_aiff_pkt_len = if dec.format == AudioFormat.Aiff { dec.aiff_ref().ima4_pkt_len } else { 0 };
        let iter_aiff_ima4 = if dec.format == AudioFormat.Aiff { dec.aiff_ref().ima4_state } else { AdpcmImaQtState { .. } };

        var eof_early = false;
        match dec.format {
            Wav => {
                if use_downmix {
                    res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
                } else {
                    res = dec.wav_ref().decode_chunk(src[dec.src_pos..], out_interleaved_f32);
                    if res.err.ok() {
                        dec.src_pos += res.bytes_consumed;
                    }
                }
                if !res.err.ok() {
                    if res.err == CodecError.OutputBufferTooSmall {
                        dec.src_pos = entry_src_pos;
                        let w .= dec.wav_ref();
                        w.bytes_read = entry_wav_bytes_read;
                        w.frames_decoded = entry_wav_frames_decoded;
                        w.block_frame_off = entry_wav_block_off;
                        dec.seek_skip_frames = entry_seek_skip;
                        dec.current_frame = entry_cur_frame;
                        return DecodeResult { err: CodecError.OutputBufferTooSmall };
                    }
                    dec.src_pos = iter_src_pos;
                    let w .= dec.wav_ref();
                    w.bytes_read = iter_wav_bytes_read;
                    w.frames_decoded = iter_wav_frames_decoded;
                    w.block_frame_off = iter_wav_block_off;
                    return DecodeResult { bytes_consumed: total_consumed, err: res.err };
                }
                if res.frames_written == 0 && res.bytes_consumed == 0 {
                    return DecodeResult { bytes_consumed: total_consumed, frames_written: 0, err: CodecError.None };
                }
            },
            Aiff => {
                if use_downmix {
                    res = audio_decode_stream_downmixed(dec, src, out_interleaved_f32, dec.raw_channels);
                } else {
                    res = dec.aiff_ref().decode_pcm(src[dec.src_pos..], out_interleaved_f32);
                    if res.err.ok() {
                        dec.src_pos += res.bytes_consumed;
                    }
                }
                if !res.err.ok() {
                    if res.err == CodecError.OutputBufferTooSmall {
                        dec.src_pos = entry_src_pos;
                        let a .= dec.aiff_ref();
                        a.bytes_read = entry_aiff_bytes_read;
                        a.ima4_pkt_pos = entry_aiff_pkt_pos;
                        a.ima4_pkt_len = entry_aiff_pkt_len;
                        a.ima4_state = entry_aiff_ima4;
                        dec.seek_skip_frames = entry_seek_skip;
                        dec.current_frame = entry_cur_frame;
                        return DecodeResult { err: CodecError.OutputBufferTooSmall };
                    }
                    dec.src_pos = iter_src_pos;
                    let a .= dec.aiff_ref();
                    a.bytes_read = iter_aiff_bytes_read;
                    a.ima4_pkt_pos = iter_aiff_pkt_pos;
                    a.ima4_pkt_len = iter_aiff_pkt_len;
                    a.ima4_state = iter_aiff_ima4;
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
                    res = dec.flac_ref().decode_frame_f32(src[dec.src_pos..], out_interleaved_f32);
                    if res.err.ok() {
                        dec.src_pos += res.bytes_consumed;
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
                        res = dec.aac_ref().decode_adts_frame(rem, out_interleaved_f32);
                        if res.err.ok() {
                            dec.src_pos += res.bytes_consumed;
                            if dec.aac_ref().channels > 0 {
                                let cur_raw: u8 = if dec.aac_ref().raw_channels > 0 { dec.aac_ref().raw_channels } else { dec.aac_ref().channels };
                                dec.raw_channels = cur_raw;
                                if dec.stream_info.channels != dec.aac_ref().channels
                                    || dec.stream_info.sample_rate != dec.aac_ref().sample_rate {
                                    dec.stream_info = dec.aac_ref().to_audio_info();
                                }
                            }
                        }
                    }
                }
            },
            Ape => {
                let ch: i64 = dec.stream_info.channels;
                if dec.ape_ref().cur_ape_frame >= dec.ape_ref().header.total_ape_frames {
                    res = DecodeResult { bytes_consumed: 0, frames_written: 0, err: CodecError.None };
                } else if dec.src_pos >= src.len {
                    eof_early = true;
                } else if out_interleaved_f32.len < ch {
                    res = DecodeResult { err: CodecError.OutputBufferTooSmall };
                } else {
                    res = dec.ape_ref().decode_chunk(src[dec.src_pos..], out_interleaved_f32);
                    if res.err.ok() {
                        dec.src_pos += res.bytes_consumed;
                    }
                }
            },
            Mp3, OggFlac, OggVorbis, OggOpus, Mpc, Dsd, Ac3, Eac3, WavPack, Alac, Wma, Pcm, Unknown => {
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
                if dec.format == AudioFormat.Aiff {
                    dec.aiff_ref().bytes_read = entry_aiff_bytes_read;
                }
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            dec.src_pos = iter_src_pos;
            if dec.format == AudioFormat.Aiff {
                dec.aiff_ref().bytes_read = iter_aiff_bytes_read;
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
            let done, final_res = audio_finish_decoded_frames(dec, out_interleaved_f32, total_consumed, res.frames_written);
            if done {
                return final_res;
            }
            continue;
        }
    }
}

fn decode_chunk(dec: AudioDecoder&, src: const u8[:], out_interleaved_f32: f32[:]) -> DecodeResult {
    return codec_dec_decode_chunk(dec, src, out_interleaved_f32);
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

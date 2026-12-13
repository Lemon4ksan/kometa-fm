// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose MIME media-type and `codecs=` parameter probing for `kometa_codec`.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero libm, zero OS calls.
namespace kometa_codec;

import std;
import .types;

// Recognized container / framing format from MIME probing.
enum MimeContainer {
    Unknown,
    Wav,
    Aiff,
    Flac,
    Mp3,
    AacAdts,
    Ogg,
    Opus,
    Mp4,
    Webm,
    Matroska,
    Dsd,
    Ac3,
    Eac3,
    WavPack,
    Ape,
    Mpc,
    Asf,
}

// Specific audio codec identified by `codecs=` parameter or bare WebCodecs string.
enum MimeCodec {
    Unknown,
    Pcm,
    Adpcm,
    Flac,
    Alac,
    Mp3,
    AacLc,
    AacHe,
    AacPs,
    Opus,
    Vorbis,
    Dsd,
    Ac3,
    Eac3,
    WavPack,
    Ape,
    Mpc,
    Wma,
}

// Structured result of probing a container MIME type and optional `codecs=` parameter.
struct MimeProbeInfo {
    container:   MimeContainer = MimeContainer.Unknown,
    codec:       MimeCodec     = MimeCodec.Unknown,
    format:      AudioFormat   = AudioFormat.Unknown,
    support:     CodecSupport  = CodecSupport.Unsupported,
    is_mp4:      bool          = false,
    is_webm:     bool          = false,
    is_matroska: bool          = false,
    is_asf:      bool          = false,
    is_he_aac:   bool          = false,
    is_ps_aac:   bool          = false,
}

// HTMLMediaElement.canPlayType() compatibility level for a probed MIME type.
enum CodecSupport {
    Unsupported,
    Maybe,
    Probably,
}

// Converts `CodecSupport` to the HTML media element `canPlayType()` string (`""`, `"maybe"`, or `"probably"`).
fn codec_mime_supported_str(sup: CodecSupport) -> const u8[:] {
    match sup {
        Unsupported => { return ""; },
        Maybe => { return "maybe"; },
        Probably => { return "probably"; },
    }
}

inline fn mime_ascii_lower(b: u8) -> u8 {
    return if b >= 'A' && b <= 'Z' { b + 32 } else { b };
}

inline fn mime_is_space(b: u8) -> bool {
    return b == ' ' || b == '\t' || b == '\r' || b == '\n';
}

fn mime_trim(s: const u8[:]) -> const u8[:] {
    var start: i64 = 0;
    var end:   i64 = s.len;
    while start < end && mime_is_space(s[start]) {
        start += 1;
    }
    while end > start && mime_is_space(s[end - 1]) {
        end -= 1;
    }
    return s[start..end];
}

fn mime_eq_ci(a: const u8[:], b_lower: const u8[:]) -> bool {
    guard a.len == b_lower.len else { return false; }
    for i in a.len {
        if mime_ascii_lower(a[i]) != b_lower[i] {
            return false;
        }
    }
    return true;
}

fn mime_find_byte(s: const u8[:], start: i64, needle: u8) -> i64 {
    guard start >= 0 && start <= s.len else { return -1; }
    for i in start..s.len {
        if s[i] == needle {
            return i;
        }
    }
    return -1;
}

fn mime_strip_quotes(s: const u8[:]) -> const u8[:], bool {
    if s.len == 0 {
        return s[0..0], true;
    }
    let first = s[0];
    if first == '"' || first == '\'' {
        guard s.len >= 2 && s[s.len - 1] == first else { return s[0..0], false; }
        return mime_trim(s[1..s.len - 1]), true;
    }
    return s, true;
}

inline fn mime_is_mp3_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "mp3")
        || mime_eq_ci(codec, "mp4a.40.34")
        || mime_eq_ci(codec, "mp4a.69")
        || mime_eq_ci(codec, "mp4a.6b");
}

fn mime_probe_mp3(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs || mime_is_mp3_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Mp3,
            codec:     MimeCodec.Mp3,
            format:    AudioFormat.Mp3,
            support:   CodecSupport.Probably,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_wav(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs {
        return MimeProbeInfo {
            container: MimeContainer.Wav,
            codec:     MimeCodec.Pcm,
            format:    AudioFormat.Wav,
            support:   CodecSupport.Maybe,
        };
    }
    if mime_eq_ci(codec, "1")
        || mime_eq_ci(codec, "3")
        || mime_eq_ci(codec, "6")
        || mime_eq_ci(codec, "7")
        || mime_eq_ci(codec, "pcm")
        || mime_eq_ci(codec, "lpcm")
        || mime_eq_ci(codec, "float")
        || mime_eq_ci(codec, "ieee_float")
        || mime_eq_ci(codec, "ulaw")
        || mime_eq_ci(codec, "alaw") {
        return MimeProbeInfo {
            container: MimeContainer.Wav,
            codec:     MimeCodec.Pcm,
            format:    AudioFormat.Wav,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_wav_adpcm_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Wav,
            codec:     MimeCodec.Adpcm,
            format:    AudioFormat.Wav,
            support:   CodecSupport.Probably,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_flac(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs || mime_eq_ci(codec, "flac") {
        return MimeProbeInfo {
            container: MimeContainer.Flac,
            codec:     MimeCodec.Flac,
            format:    AudioFormat.Flac,
            support:   CodecSupport.Probably,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_is_mpc_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "mpc")
        || mime_eq_ci(codec, "mpc7")
        || mime_eq_ci(codec, "mpc8")
        || mime_eq_ci(codec, "mp+");
}

fn mime_probe_mpc(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs || mime_is_mpc_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Mpc,
            codec:     MimeCodec.Mpc,
            format:    AudioFormat.Mpc,
            support:   CodecSupport.Probably,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_is_ac3_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "ac-3") || mime_eq_ci(codec, "ac3") || mime_eq_ci(codec, "mp4a.a5");
}

fn mime_is_eac3_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "ec-3") || mime_eq_ci(codec, "eac3") || mime_eq_ci(codec, "mp4a.a6");
}

fn mime_is_wav_adpcm_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "2")
        || mime_eq_ci(codec, "17")
        || mime_eq_ci(codec, "adpcm")
        || mime_eq_ci(codec, "ima-adpcm")
        || mime_eq_ci(codec, "ms-adpcm");
}

fn mime_is_pcm_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "lpcm")
        || mime_eq_ci(codec, "ipcm")
        || mime_eq_ci(codec, "pcm")
        || mime_eq_ci(codec, "sowt")
        || mime_eq_ci(codec, "twos")
        || mime_eq_ci(codec, "fl32")
        || mime_eq_ci(codec, "fl64")
        || mime_eq_ci(codec, "in24")
        || mime_eq_ci(codec, "in32")
        || mime_eq_ci(codec, "ulaw")
        || mime_eq_ci(codec, "alaw");
}

fn mime_is_wma_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "wma")
        || mime_eq_ci(codec, "wma1")
        || mime_eq_ci(codec, "wma2")
        || mime_eq_ci(codec, "wmapro")
        || mime_eq_ci(codec, "wmalossless")
        || mime_eq_ci(codec, "wmav1")
        || mime_eq_ci(codec, "wmav2")
        || mime_eq_ci(codec, "wmav3")
        || mime_eq_ci(codec, "0x0160")
        || mime_eq_ci(codec, "0x0161")
        || mime_eq_ci(codec, "0x0162")
        || mime_eq_ci(codec, "0x0163");
}

fn mime_is_dsd_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "dsd")
        || mime_eq_ci(codec, "dsf")
        || mime_eq_ci(codec, "dff")
        || mime_eq_ci(codec, "dsdiff");
}

fn mime_is_wavpack_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "wavpack") || mime_eq_ci(codec, "wv") || mime_eq_ci(codec, "wvpk");
}

fn mime_is_ape_codec(codec: const u8[:]) -> bool {
    return mime_eq_ci(codec, "ape") || mime_eq_ci(codec, "mac");
}

fn mime_probe_simple(
    has_codecs: bool,
    ok:         bool,
    container:  MimeContainer,
    codec:      MimeCodec,
    format:     AudioFormat,
) -> MimeProbeInfo {
    if !has_codecs || ok {
        return MimeProbeInfo {
            container: container,
            codec:     codec,
            format:    format,
            support:   CodecSupport.Probably,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_asf(is_wma: bool, has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs {
        if is_wma {
            return MimeProbeInfo {
                container: MimeContainer.Asf,
                codec:     MimeCodec.Wma,
                format:    AudioFormat.Wma,
                support:   CodecSupport.Probably,
                is_asf:    true,
            };
        }
        return MimeProbeInfo {
            container: MimeContainer.Asf,
            support:   CodecSupport.Maybe,
            is_asf:    true,
        };
    }
    if mime_is_wma_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Asf,
            codec:     MimeCodec.Wma,
            format:    AudioFormat.Wma,
            support:   CodecSupport.Probably,
            is_asf:    true,
        };
    }
    if !is_wma && mime_is_mp3_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Asf,
            codec:     MimeCodec.Mp3,
            format:    AudioFormat.Mp3,
            support:   CodecSupport.Probably,
            is_asf:    true,
        };
    }
    if !is_wma && mime_is_pcm_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Asf,
            codec:     MimeCodec.Pcm,
            format:    AudioFormat.Pcm,
            support:   CodecSupport.Probably,
            is_asf:    true,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_ogg(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs {
        return MimeProbeInfo {
            container: MimeContainer.Ogg,
            support:   CodecSupport.Maybe,
        };
    }
    if mime_eq_ci(codec, "opus") {
        return MimeProbeInfo {
            container: MimeContainer.Ogg,
            codec:     MimeCodec.Opus,
            format:    AudioFormat.OggOpus,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(codec, "vorbis") {
        return MimeProbeInfo {
            container: MimeContainer.Ogg,
            codec:     MimeCodec.Vorbis,
            format:    AudioFormat.OggVorbis,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(codec, "flac") {
        return MimeProbeInfo {
            container: MimeContainer.Ogg,
            codec:     MimeCodec.Flac,
            format:    AudioFormat.OggFlac,
            support:   CodecSupport.Probably,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_aac_codec_fields(
    codec:     const u8[:],
    container: MimeContainer,
    is_mp4:    bool,
) -> MimeProbeInfo, bool {
    if mime_eq_ci(codec, "aac")
        || mime_eq_ci(codec, "adts")
        || mime_eq_ci(codec, "mp4a.40")
        || mime_eq_ci(codec, "mp4a.40.2")
        || mime_eq_ci(codec, "mp4a.40.02")
        || mime_eq_ci(codec, "mp4a.66")
        || mime_eq_ci(codec, "mp4a.67")
        || mime_eq_ci(codec, "mp4a.68") {
        return MimeProbeInfo {
            container: container,
            codec:     MimeCodec.AacLc,
            format:    AudioFormat.AacAdts,
            support:   CodecSupport.Probably,
            is_mp4:    is_mp4,
        }, true;
    }
    if mime_eq_ci(codec, "mp4a.40.5") || mime_eq_ci(codec, "mp4a.40.05") {
        return MimeProbeInfo {
            container: container,
            codec:     MimeCodec.AacHe,
            format:    AudioFormat.AacAdts,
            support:   CodecSupport.Probably,
            is_mp4:    is_mp4,
            is_he_aac: true,
        }, true;
    }
    if mime_eq_ci(codec, "mp4a.40.29") {
        return MimeProbeInfo {
            container: container,
            codec:     MimeCodec.AacPs,
            format:    AudioFormat.AacAdts,
            support:   CodecSupport.Probably,
            is_mp4:    is_mp4,
            is_he_aac: true,
            is_ps_aac: true,
        }, true;
    }
    return MimeProbeInfo { .. }, false;
}

fn mime_probe_aac(is_aacp: bool, has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs {
        return MimeProbeInfo {
            container: MimeContainer.AacAdts,
            codec:     if is_aacp { MimeCodec.AacHe } else { MimeCodec.AacLc },
            format:    AudioFormat.AacAdts,
            support:   CodecSupport.Probably,
            is_he_aac: is_aacp,
        };
    }
    let info, ok = mime_probe_aac_codec_fields(codec, MimeContainer.AacAdts, false);
    if ok {
        return info;
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_webm(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs {
        return MimeProbeInfo {
            container: MimeContainer.Webm,
            support:   CodecSupport.Maybe,
            is_webm:   true,
        };
    }
    if mime_eq_ci(codec, "opus") {
        return MimeProbeInfo {
            container: MimeContainer.Webm,
            codec:     MimeCodec.Opus,
            format:    AudioFormat.OggOpus,
            support:   CodecSupport.Probably,
            is_webm:   true,
        };
    }
    if mime_eq_ci(codec, "vorbis") {
        return MimeProbeInfo {
            container: MimeContainer.Webm,
            codec:     MimeCodec.Vorbis,
            format:    AudioFormat.OggVorbis,
            support:   CodecSupport.Probably,
            is_webm:   true,
        };
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_matroska(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            support:     CodecSupport.Maybe,
            is_matroska: true,
        };
    }
    if mime_eq_ci(codec, "opus") {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Opus,
            format:      AudioFormat.OggOpus,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_eq_ci(codec, "vorbis") {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Vorbis,
            format:      AudioFormat.OggVorbis,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_eq_ci(codec, "flac") {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Flac,
            format:      AudioFormat.Flac,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_eq_ci(codec, "alac") {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Alac,
            format:      AudioFormat.Alac,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_is_ac3_codec(codec) {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Ac3,
            format:      AudioFormat.Ac3,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_is_eac3_codec(codec) {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Eac3,
            format:      AudioFormat.Eac3,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_is_mp3_codec(codec) {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Mp3,
            format:      AudioFormat.Mp3,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_is_pcm_codec(codec) {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Pcm,
            format:      AudioFormat.Pcm,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    if mime_is_wav_adpcm_codec(codec) {
        return MimeProbeInfo {
            container:   MimeContainer.Matroska,
            codec:       MimeCodec.Adpcm,
            format:      AudioFormat.Wav,
            support:     CodecSupport.Probably,
            is_matroska: true,
        };
    }
    var aac_info, aac_ok = mime_probe_aac_codec_fields(codec, MimeContainer.Matroska, false);
    if aac_ok {
        aac_info.is_matroska = true;
        return aac_info;
    }
    return MimeProbeInfo { .. };
}

fn mime_probe_mp4(has_codecs: bool, codec: const u8[:]) -> MimeProbeInfo {
    if !has_codecs {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            support:   CodecSupport.Maybe,
            is_mp4:    true,
        };
    }
    if mime_eq_ci(codec, "adts") {
        return MimeProbeInfo { .. };
    }
    let aac_info, aac_ok = mime_probe_aac_codec_fields(codec, MimeContainer.Mp4, true);
    if aac_ok {
        return aac_info;
    }
    if mime_is_mp3_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Mp3,
            format:    AudioFormat.Mp3,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_eq_ci(codec, "opus") {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Opus,
            format:    AudioFormat.OggOpus,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_eq_ci(codec, "flac") {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Flac,
            format:    AudioFormat.Flac,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_eq_ci(codec, "alac") {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Alac,
            format:    AudioFormat.Alac,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_is_ac3_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Ac3,
            format:    AudioFormat.Ac3,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_is_eac3_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Eac3,
            format:    AudioFormat.Eac3,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_is_pcm_codec(codec) {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Pcm,
            format:    AudioFormat.Pcm,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_eq_ci(codec, "ima4") {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Adpcm,
            format:    AudioFormat.Aiff,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    return MimeProbeInfo { .. };
}

// Probes a bare WebCodecs `AudioDecoderConfig.codec` string (e.g. `"mp4a.40.5"`, `"opus"`, `"flac"`).
//
// Example:
//   let info = kometa_codec::codec_probe_codec_str("mp4a.40.5");
//   // info.codec == MimeCodec.AacHe, info.is_he_aac == true
fn codec_probe_codec_str(codec_str: const u8[:]) -> MimeProbeInfo {
    let tok = mime_trim(codec_str);
    if tok.len == 0 {
        return MimeProbeInfo { .. };
    }
    if mime_eq_ci(tok, "aac") || mime_eq_ci(tok, "adts") {
        return MimeProbeInfo {
            container: MimeContainer.AacAdts,
            codec:     MimeCodec.AacLc,
            format:    AudioFormat.AacAdts,
            support:   CodecSupport.Probably,
        };
    }
    let aac_info, aac_ok = mime_probe_aac_codec_fields(tok, MimeContainer.Mp4, true);
    if aac_ok {
        return aac_info;
    }
    if mime_is_mp3_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Mp3,
            codec:     MimeCodec.Mp3,
            format:    AudioFormat.Mp3,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(tok, "opus") {
        return MimeProbeInfo {
            container: MimeContainer.Ogg,
            codec:     MimeCodec.Opus,
            format:    AudioFormat.OggOpus,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(tok, "vorbis") {
        return MimeProbeInfo {
            container: MimeContainer.Ogg,
            codec:     MimeCodec.Vorbis,
            format:    AudioFormat.OggVorbis,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(tok, "flac") {
        return MimeProbeInfo {
            container: MimeContainer.Flac,
            codec:     MimeCodec.Flac,
            format:    AudioFormat.Flac,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_mpc_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Mpc,
            codec:     MimeCodec.Mpc,
            format:    AudioFormat.Mpc,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(tok, "alac") {
        return MimeProbeInfo {
            container: MimeContainer.Mp4,
            codec:     MimeCodec.Alac,
            format:    AudioFormat.Alac,
            support:   CodecSupport.Probably,
            is_mp4:    true,
        };
    }
    if mime_is_ac3_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Ac3,
            codec:     MimeCodec.Ac3,
            format:    AudioFormat.Ac3,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_eac3_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Eac3,
            codec:     MimeCodec.Eac3,
            format:    AudioFormat.Eac3,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(tok, "aiff") {
        return MimeProbeInfo {
            container: MimeContainer.Aiff,
            codec:     MimeCodec.Pcm,
            format:    AudioFormat.Aiff,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(tok, "ima4") {
        return MimeProbeInfo {
            container: MimeContainer.Aiff,
            codec:     MimeCodec.Adpcm,
            format:    AudioFormat.Aiff,
            support:   CodecSupport.Probably,
        };
    }
    if mime_eq_ci(tok, "adpcm") || mime_eq_ci(tok, "ima-adpcm") || mime_eq_ci(tok, "ms-adpcm") {
        return MimeProbeInfo {
            container: MimeContainer.Wav,
            codec:     MimeCodec.Adpcm,
            format:    AudioFormat.Wav,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_pcm_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Wav,
            codec:     MimeCodec.Pcm,
            format:    AudioFormat.Pcm,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_dsd_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Dsd,
            codec:     MimeCodec.Dsd,
            format:    AudioFormat.Dsd,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_wavpack_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.WavPack,
            codec:     MimeCodec.WavPack,
            format:    AudioFormat.WavPack,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_ape_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Ape,
            codec:     MimeCodec.Ape,
            format:    AudioFormat.Ape,
            support:   CodecSupport.Probably,
        };
    }
    if mime_is_wma_codec(tok) {
        return MimeProbeInfo {
            container: MimeContainer.Asf,
            codec:     MimeCodec.Wma,
            format:    AudioFormat.Wma,
            support:   CodecSupport.Probably,
            is_asf:    true,
        };
    }
    return MimeProbeInfo { .. };
}

// Parses MIME essence and optional single `codecs=` parameter, returning `(essence, codec_tok, has_codecs, ok)`.
fn mime_parse_header(mime: const u8[:]) -> const u8[:], const u8[:], bool, bool {
    let trimmed = mime_trim(mime);
    let empty = trimmed[0..0];
    if trimmed.len == 0 {
        return empty, empty, false, false;
    }

    let semi = mime_find_byte(trimmed, 0, ';');
    let essence = if semi >= 0 { mime_trim(trimmed[..semi]) } else { trimmed };
    if essence.len == 0 {
        return empty, empty, false, false;
    }

    var has_codecs = false;
    var codec_tok = empty;
    if semi < 0 {
        return essence, codec_tok, false, true;
    }

    var pos = semi + 1;
    while pos <= trimmed.len {
        let next_semi = mime_find_byte(trimmed, pos, ';');
        let end_p = if next_semi >= 0 { next_semi } else { trimmed.len };
        let param = mime_trim(trimmed[pos..end_p]);
        if param.len > 0 {
            let eq = mime_find_byte(param, 0, '=');
            guard eq > 0 else { return empty, empty, false, false; }
            let p_name = mime_trim(param[..eq]);
            let p_val = mime_trim(param[eq + 1..]);
            if mime_eq_ci(p_name, "codecs") {
                guard !has_codecs else { return empty, empty, false, false; }
                let unquoted, ok_q = mime_strip_quotes(p_val);
                guard ok_q && unquoted.len > 0 else { return empty, empty, false, false; }
                guard mime_find_byte(unquoted, 0, ',') < 0 else { return empty, empty, false, false; }
                codec_tok = unquoted;
                has_codecs = true;
            }
        }
        if next_semi < 0 {
            break;
        }
        pos = next_semi + 1;
    }
    return essence, codec_tok, has_codecs, true;
}

// Probes an audio container MIME type (with optional `; codecs="..."`) and returns structured `MimeProbeInfo`
// covering MP3, WAV/PCM, FLAC, Ogg, AAC/HE-AAC, MP4/M4A, and WebM.
//
// Example:
//   let info = kometa_codec::codec_probe_container_mime("audio/mp4; codecs=\"mp4a.40.5\"");
//   // info.is_mp4 && info.is_he_aac && info.support == CodecSupport.Probably
fn codec_probe_container_mime(mime: const u8[:]) -> MimeProbeInfo {
    let essence, codec_tok, has_codecs, ok = mime_parse_header(mime);
    if !ok {
        return MimeProbeInfo { .. };
    }

    if mime_eq_ci(essence, "audio/mpeg")
        || mime_eq_ci(essence, "audio/mp3")
        || mime_eq_ci(essence, "audio/x-mpeg")
        || mime_eq_ci(essence, "audio/x-mp3")
        || mime_eq_ci(essence, "audio/mpeg3")
        || mime_eq_ci(essence, "audio/x-mpeg-3") {
        return mime_probe_mp3(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/wav")
        || mime_eq_ci(essence, "audio/wave")
        || mime_eq_ci(essence, "audio/x-wav")
        || mime_eq_ci(essence, "audio/vnd.wave") {
        return mime_probe_wav(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/flac") || mime_eq_ci(essence, "audio/x-flac") {
        return mime_probe_flac(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/ogg")
        || mime_eq_ci(essence, "application/ogg")
        || mime_eq_ci(essence, "audio/x-ogg") {
        return mime_probe_ogg(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/opus") {
        return mime_probe_simple(has_codecs, mime_eq_ci(codec_tok, "opus"), MimeContainer.Opus, MimeCodec.Opus, AudioFormat.OggOpus);
    }
    if mime_eq_ci(essence, "audio/aac")
        || mime_eq_ci(essence, "audio/x-aac")
        || mime_eq_ci(essence, "audio/adts") {
        return mime_probe_aac(false, has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/aacp") {
        return mime_probe_aac(true, has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/webm") {
        return mime_probe_webm(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "video/x-matroska")
        || mime_eq_ci(essence, "audio/x-matroska")
        || mime_eq_ci(essence, "audio/matroska") {
        return mime_probe_matroska(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/mp4")
        || mime_eq_ci(essence, "audio/m4a")
        || mime_eq_ci(essence, "audio/x-m4a") {
        return mime_probe_mp4(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/musepack")
        || mime_eq_ci(essence, "audio/x-musepack")
        || mime_eq_ci(essence, "audio/mpc") {
        return mime_probe_mpc(has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/aiff") || mime_eq_ci(essence, "audio/x-aiff") {
        if has_codecs && mime_eq_ci(codec_tok, "ima4") {
            return MimeProbeInfo {
                container: MimeContainer.Aiff,
                codec:     MimeCodec.Adpcm,
                format:    AudioFormat.Aiff,
                support:   CodecSupport.Probably,
            };
        }
        let ok = mime_eq_ci(codec_tok, "aiff") || mime_is_pcm_codec(codec_tok);
        return mime_probe_simple(has_codecs, ok, MimeContainer.Aiff, MimeCodec.Pcm, AudioFormat.Aiff);
    }
    if mime_eq_ci(essence, "audio/dsd")
        || mime_eq_ci(essence, "audio/dsf")
        || mime_eq_ci(essence, "audio/x-dsf")
        || mime_eq_ci(essence, "audio/dff")
        || mime_eq_ci(essence, "audio/x-dff")
        || mime_eq_ci(essence, "audio/dsdiff") {
        return mime_probe_simple(has_codecs, mime_is_dsd_codec(codec_tok), MimeContainer.Dsd, MimeCodec.Dsd, AudioFormat.Dsd);
    }
    if mime_eq_ci(essence, "audio/ac3") || mime_eq_ci(essence, "audio/x-ac3") {
        return mime_probe_simple(has_codecs, mime_is_ac3_codec(codec_tok), MimeContainer.Ac3, MimeCodec.Ac3, AudioFormat.Ac3);
    }
    if mime_eq_ci(essence, "audio/eac3") || mime_eq_ci(essence, "audio/x-eac3") {
        return mime_probe_simple(has_codecs, mime_is_eac3_codec(codec_tok), MimeContainer.Eac3, MimeCodec.Eac3, AudioFormat.Eac3);
    }
    if mime_eq_ci(essence, "audio/wavpack") || mime_eq_ci(essence, "audio/x-wavpack") {
        return mime_probe_simple(has_codecs, mime_is_wavpack_codec(codec_tok), MimeContainer.WavPack, MimeCodec.WavPack, AudioFormat.WavPack);
    }
    if mime_eq_ci(essence, "audio/ape")
        || mime_eq_ci(essence, "audio/x-ape")
        || mime_eq_ci(essence, "audio/monkeys-audio")
        || mime_eq_ci(essence, "audio/x-monkeys-audio") {
        return mime_probe_simple(has_codecs, mime_is_ape_codec(codec_tok), MimeContainer.Ape, MimeCodec.Ape, AudioFormat.Ape);
    }
    if mime_eq_ci(essence, "audio/x-ms-wma") || mime_eq_ci(essence, "audio/wma") {
        return mime_probe_asf(true, has_codecs, codec_tok);
    }
    if mime_eq_ci(essence, "audio/x-ms-asf")
        || mime_eq_ci(essence, "video/x-ms-asf")
        || mime_eq_ci(essence, "application/vnd.ms-asf") {
        return mime_probe_asf(false, has_codecs, codec_tok);
    }
    return MimeProbeInfo { .. };
}

// Probes an audio MIME string (with optional `; codecs="..."` parameter) against supported
// containers and codecs (MP3, WAV/PCM, FLAC, Ogg, WebM, MP4/M4A, ADTS AAC/HE-AAC).
//
// Example:
//   let fmt, sup = kometa_codec::codec_from_mime("audio/ogg; codecs=\"opus\"");
//   // fmt == AudioFormat.OggOpus, sup == CodecSupport.Probably
fn codec_from_mime(mime: const u8[:]) -> AudioFormat, CodecSupport {
    let info = codec_probe_container_mime(mime);
    return info.format, info.support;
}

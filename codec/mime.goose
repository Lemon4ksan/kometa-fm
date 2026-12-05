// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose MIME media-type and `codecs=` parameter probing for `kometa_codec`.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero libm, zero OS calls.
namespace kometa_codec;

import std;
import .types;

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

fn mime_probe_mp3(has_codecs: bool, codec: const u8[:]) -> AudioFormat, CodecSupport {
    if !has_codecs {
        return AudioFormat.Mp3, CodecSupport.Probably;
    }
    if mime_eq_ci(codec, "mp3")
        || mime_eq_ci(codec, "mp4a.40.34")
        || mime_eq_ci(codec, "mp4a.69")
        || mime_eq_ci(codec, "mp4a.6b") {
        return AudioFormat.Mp3, CodecSupport.Probably;
    }
    return AudioFormat.Unknown, CodecSupport.Unsupported;
}

fn mime_probe_wav(has_codecs: bool, codec: const u8[:]) -> AudioFormat, CodecSupport {
    if !has_codecs {
        return AudioFormat.Wav, CodecSupport.Maybe;
    }
    if mime_eq_ci(codec, "1")
        || mime_eq_ci(codec, "3")
        || mime_eq_ci(codec, "pcm")
        || mime_eq_ci(codec, "lpcm")
        || mime_eq_ci(codec, "float")
        || mime_eq_ci(codec, "ieee_float") {
        return AudioFormat.Wav, CodecSupport.Probably;
    }
    return AudioFormat.Unknown, CodecSupport.Unsupported;
}

fn mime_probe_flac(has_codecs: bool, codec: const u8[:]) -> AudioFormat, CodecSupport {
    if !has_codecs || mime_eq_ci(codec, "flac") {
        return AudioFormat.Flac, CodecSupport.Probably;
    }
    return AudioFormat.Unknown, CodecSupport.Unsupported;
}

fn mime_probe_ogg(has_codecs: bool, codec: const u8[:]) -> AudioFormat, CodecSupport {
    if !has_codecs {
        return AudioFormat.Unknown, CodecSupport.Maybe;
    }
    if mime_eq_ci(codec, "opus") {
        return AudioFormat.OggOpus, CodecSupport.Probably;
    }
    if mime_eq_ci(codec, "vorbis") {
        return AudioFormat.OggVorbis, CodecSupport.Probably;
    }
    if mime_eq_ci(codec, "flac") {
        return AudioFormat.OggFlac, CodecSupport.Probably;
    }
    return AudioFormat.Unknown, CodecSupport.Unsupported;
}

fn mime_probe_aac(has_codecs: bool, codec: const u8[:]) -> AudioFormat, CodecSupport {
    if !has_codecs
        || mime_eq_ci(codec, "aac")
        || mime_eq_ci(codec, "adts")
        || mime_eq_ci(codec, "mp4a.40.2") {
        return AudioFormat.AacAdts, CodecSupport.Probably;
    }
    return AudioFormat.Unknown, CodecSupport.Unsupported;
}

// Probes an audio MIME string (with optional `; codecs="..."` parameter) against
// formats actually decoded by `kometa_codec` (MP3, WAV/PCM, FLAC, Ogg Vorbis/Opus/FLAC, ADTS AAC).
// Fails closed on unsupported containers such as `audio/webm` or unknown `codecs=` values.
//
// Example:
//   let fmt, sup = kometa_codec::codec_from_mime("audio/ogg; codecs=\"opus\"");
//   // fmt == AudioFormat.OggOpus, sup == CodecSupport.Probably
fn codec_from_mime(mime: const u8[:]) -> AudioFormat, CodecSupport {
    let trimmed = mime_trim(mime);
    if trimmed.len == 0 {
        return AudioFormat.Unknown, CodecSupport.Unsupported;
    }

    let semi = mime_find_byte(trimmed, 0, ';');
    let essence = if semi >= 0 { mime_trim(trimmed[..semi]) } else { trimmed };
    if essence.len == 0 {
        return AudioFormat.Unknown, CodecSupport.Unsupported;
    }

    var has_codecs = false;
    var codec_tok = trimmed[0..0];

    if semi >= 0 {
        var pos = semi + 1;
        while pos <= trimmed.len {
            let next_semi = mime_find_byte(trimmed, pos, ';');
            let end_p = if next_semi >= 0 { next_semi } else { trimmed.len };
            let param = mime_trim(trimmed[pos..end_p]);
            if param.len > 0 {
                let eq = mime_find_byte(param, 0, '=');
                guard eq > 0 else {
                    return AudioFormat.Unknown, CodecSupport.Unsupported;
                }
                let p_name = mime_trim(param[..eq]);
                let p_val = mime_trim(param[eq + 1..]);
                if mime_eq_ci(p_name, "codecs") {
                    guard !has_codecs else {
                        return AudioFormat.Unknown, CodecSupport.Unsupported;
                    }
                    let unquoted, ok_q = mime_strip_quotes(p_val);
                    guard ok_q && unquoted.len > 0 else {
                        return AudioFormat.Unknown, CodecSupport.Unsupported;
                    }
                    // Reject multi-codec lists (e.g. "vorbis, theora") or empty items.
                    guard mime_find_byte(unquoted, 0, ',') < 0 else {
                        return AudioFormat.Unknown, CodecSupport.Unsupported;
                    }
                    codec_tok = unquoted;
                    has_codecs = true;
                }
            }
            if next_semi < 0 {
                break;
            }
            pos = next_semi + 1;
        }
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

    if mime_eq_ci(essence, "audio/aac")
        || mime_eq_ci(essence, "audio/x-aac")
        || mime_eq_ci(essence, "audio/adts") {
        return mime_probe_aac(has_codecs, codec_tok);
    }

    return AudioFormat.Unknown, CodecSupport.Unsupported;
}

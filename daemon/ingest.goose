// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Chunked MmapFile random-access reader and non-blocking HTTP/ICY/HLS ingest.
namespace kometa_daemon;

import std;
import os;
import kometa from "..";
import kometa_ipc from "../ipc";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace core = wing_core;
namespace net = wing_net;
namespace http = wing_http;
namespace wcli = wing_client;
namespace tls = wing_tls;

const INGEST_CHUNK_BYTES:    i64 = 16384;
const INGEST_HDR_CAP:        i64 = 8192;
const INGEST_MMAP_READ_CAP:  i64 = 65536;
const INGEST_MAX_RECONNECTS: u8  = 5;

enum IngestScheme {
    LocalFile,
    HttpPlain,
    HttpsStream,
    HlsPlaylist,
}

fn ingest_ascii_lower(c: u8) -> u8 {
    return if c >= 'A' && c <= 'Z' { c + 32 } else { c };
}

fn ingest_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for bch, i in a {
        if ingest_ascii_lower(bch) != ingest_ascii_lower(b[i]) {
            return false;
        }
    }
    return true;
}

fn ingest_starts_with_ci(s: const u8[:], prefix: const u8[:]) -> bool {
    guard s.len >= prefix.len else { return false; }
    return ingest_eq_ci(s[..prefix.len], prefix);
}

fn ingest_trim_ows(s: const u8[:]) -> const u8[:] {
    var a: i64 = 0;
    var b = s.len;
    while a < b && (s[a] == ' ' || s[a] == '\t') { a += 1; }
    while b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r') { b -= 1; }
    return s[a..b];
}

fn ingest_parse_u64(s: const u8[:]) -> u64, bool {
    let t = ingest_trim_ows(s);
    guard t.len > 0 else { return 0, false; }
    var v: i64 = 0;
    for ch in t {
        guard ch >= '0' && ch <= '9' else { return 0, false; }
        let d: i64 = ch - '0';
        guard v <= (9223372036854775807 - d) / 10 else { return 0, false; }
        v = v * 10 + d;
    }
    return v as! u64, true;
}

// Parses URL into host, port, path, and scheme; returns `LocalFile` for non-URL paths.
fn ingest_split_url(
    uri:      const u8[:],
    out_host: u8[..128]&,
    out_port: u16&,
    out_path: u8[..256]&,
) -> IngestScheme {
    out_host.clear();
    out_path.clear();
    out_port = 0;
    var off: i64 = 0;
    var is_https = false;
    if ingest_starts_with_ci(uri, "http://") {
        off = 7;
        out_port = 80;
    } else if ingest_starts_with_ci(uri, "https://") {
        off = 8;
        out_port = 443;
        is_https = true;
    } else {
        return IngestScheme.LocalFile;
    }

    let ulen = uri.len;
    var slash = off;
    while slash < ulen && uri[slash] != '/' { slash += 1; }
    let authority = uri[off..slash];
    guard authority.len > 0 else { return IngestScheme.LocalFile; }

    var host:     const u8[:] = authority;
    var port_str: const u8[:] = authority[..0];
    var has_port = false;
    if authority[0] == '[' {
        var rbracket: i64 = -1;
        for ch, i in authority {
            if ch == ']' {
                rbracket = i;
                break;
            }
        }
        guard rbracket > 1 else { return IngestScheme.LocalFile; }
        for i in 1..rbracket {
            guard authority[i] != '[' else { return IngestScheme.LocalFile; }
        }
        host = authority[..(rbracket + 1)];
        let after = rbracket + 1;
        if after < authority.len {
            guard authority[after] == ':' else { return IngestScheme.LocalFile; }
            port_str = authority[(after + 1)..];
            has_port = true;
        }
    } else {
        var colon: i64 = -1;
        for ch, i in authority {
            guard ch != '[' && ch != ']' else { return IngestScheme.LocalFile; }
            if ch == ':' {
                guard colon < 0 else { return IngestScheme.LocalFile; }
                colon = i;
            }
        }
        if colon >= 0 {
            host = authority[..colon];
            port_str = authority[(colon + 1)..];
            has_port = true;
        }
    }
    guard host.len > 0 && host.len <= 128 else { return IngestScheme.LocalFile; }
    if has_port {
        let p_u64, ok_p = ingest_parse_u64(port_str);
        guard ok_p && p_u64 > 0 && p_u64 <= 65535 else { return IngestScheme.LocalFile; }
        out_port = p_u64 as! u16;
    }
    let _ = out_host.try_set(host);
    if slash < uri.len {
        let _ = out_path.try_set(uri[slash..]);
    } else {
        let _ = out_path.try_set("/");
    }
    var pview = out_path[..];
    var qpos: i64 = -1;
    for ch, i in pview {
        if ch == '?' { qpos = i; break; }
    }
    if qpos >= 0 { pview = pview[..qpos]; }
    let has_m3u = (pview.len >= 5 && ingest_eq_ci(pview[(pview.len - 5)..], ".m3u8"))
        || (pview.len >= 4 && ingest_eq_ci(pview[(pview.len - 4)..], ".m3u"));
    if has_m3u {
        return IngestScheme.HlsPlaylist;
    }
    if is_https {
        return IngestScheme.HttpsStream;
    }
    return IngestScheme.HttpPlain;
}

// Parses HTTP/1.x or SHOUTcast `ICY 200 OK` headers from `buf`.
// Returns `(complete_header, parse_ok)` with `out_hdr_end` pointing to body start.
//
// Example:
//   // "ICY 200 OK\r\nicy-metaint: 16\r\n\r\n..." -> complete=true, ok=true, status=200, metaint=16
fn ingest_parse_http_head(
    buf:         const u8[:],
    out_hdr_end: i64&,
    out_metaint: i64&,
    out_is_icy:  bool&,
    out_status:  i32&,
    out_loc:     u8[:],
    out_loc_len: u16&,
) -> bool, bool {
    out_hdr_end = 0;
    out_metaint = 0;
    out_is_icy = false;
    out_status = 0;
    out_loc_len = 0;

    var crlf2:   i64 = -1;
    var sep_len: i64 = 0;
    for i in buf.len {
        if i + 3 < buf.len && buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n' {
            crlf2 = i;
            sep_len = 4;
            break;
        }
        if i + 1 < buf.len && buf[i] == '\n' && buf[i + 1] == '\n' {
            crlf2 = i;
            sep_len = 2;
            break;
        }
    }
    guard crlf2 > 0 else {
        if buf.len >= INGEST_HDR_CAP { return true, false; }
        return false, true;
    }
    out_hdr_end = crlf2 + sep_len;

    var line_end: i64 = 0;
    while line_end < crlf2 && buf[line_end] != '\n' { line_end += 1; }
    let status_line = ingest_trim_ows(buf[..line_end]);
    let sline_len = status_line.len;
    var sp: i64 = 0;
    while sp < sline_len && status_line[sp] != ' ' { sp += 1; }
    guard sp > 0 && sp < sline_len else { return true, false; }
    let proto = status_line[..sp];
    if ingest_eq_ci(proto, "ICY") {
        out_is_icy = true;
    } else if !ingest_starts_with_ci(proto, "HTTP/") {
        return true, false;
    }
    var rest = ingest_trim_ows(status_line[sp..]);
    let rlen = rest.len;
    var sp2: i64 = 0;
    while sp2 < rlen && rest[sp2] != ' ' { sp2 += 1; }
    let st_u64, ok_st = ingest_parse_u64(rest[..sp2]);
    guard ok_st && st_u64 >= 100 && st_u64 <= 599 else { return true, false; }
    out_status = st_u64 as! i32;

    var pos = line_end + 1;
    while pos < crlf2 {
        var next_nl = pos;
        while next_nl < crlf2 && buf[next_nl] != '\n' { next_nl += 1; }
        let line = ingest_trim_ows(buf[pos..next_nl]);
        pos = next_nl + 1;
        var col: i64 = -1;
        for b, k in line {
            if b == ':' { col = k; break; }
        }
        if col <= 0 { continue; }
        let hname = ingest_trim_ows(line[..col]);
        let hval = ingest_trim_ows(line[(col + 1)..]);
        if ingest_eq_ci(hname, "icy-metaint") {
            let mi, ok_mi = ingest_parse_u64(hval);
            if ok_mi && mi <= 1048576 { out_metaint = mi as! i64; }
        } else if ingest_eq_ci(hname, "location") {
            let n = min(hval.len, out_loc.len);
            for j in n { out_loc[j] = hval[j]; }
            out_loc_len = n as! u16;
        }
    }
    return true, true;
}

fn ingest_parse_ipv4(s: const u8[:], out: u8[4]&) -> bool {
    var part:   i64 = 0;
    var val:    i64 = 0;
    var digits: i64 = 0;
    for ch in s {
        if ch == '.' {
            guard digits > 0 && part < 3 else { return false; }
            out[part] = val as! u8;
            part += 1;
            val = 0;
            digits = 0;
        } else if ch >= '0' && ch <= '9' {
            guard digits < 3 else { return false; }
            val = val * 10 + (ch - '0');
            guard val <= 255 else { return false; }
            digits += 1;
        } else {
            return false;
        }
    }
    guard part == 3 && digits > 0 else { return false; }
    out[3] = val as! u8;
    return true;
}

fn ingest_is_local_ipv4_bytes(a: u8, b: u8, _c: u8, _d: u8) -> bool {
    if a == 0 || a == 10 || a == 127 { return true; }
    if a == 192 && b == 168 { return true; }
    if a == 169 && b == 254 { return true; }
    if a == 172 && b >= 16 && b <= 31 { return true; }
    if a == 100 && b >= 64 && b <= 127 { return true; }
    return false;
}

fn ingest_hex_digit(ch: u8) -> i64 {
    if ch >= '0' && ch <= '9' { return ch - '0'; }
    if ch >= 'a' && ch <= 'f' { return ch - 'a' + 10; }
    if ch >= 'A' && ch <= 'F' { return ch - 'A' + 10; }
    return -1;
}

fn ingest_parse_ipv6(s: const u8[:], out: u16[8]&) -> bool {
    out = [0; 8];
    let slen = s.len;
    guard slen >= 2 else { return false; }
    var words:       u16[8] = [0; 8];
    var count:       i64    = 0;
    var compress_at: i64    = -1;
    var i:           i64    = 0;

    if s[0] == ':' {
        guard s[1] == ':' else { return false; }
        compress_at = 0;
        i = 2;
        if i == slen { return true; }
    }

    while i < slen {
        if count >= 8 { return false; }
        var seg_end = i;
        var has_dot = false;
        while seg_end < slen && s[seg_end] != ':' {
            if s[seg_end] == '.' { has_dot = true; }
            seg_end += 1;
        }
        let seg = s[i..seg_end];
        if has_dot {
            guard seg_end == slen && count <= 6 else { return false; }
            var ip4: u8[4] = [0; 4];
            guard ingest_parse_ipv4(seg, ip4) else { return false; }
            words[count] = (((ip4[0] as u16) << 8) | ip4[1]);
            words[count + 1] = (((ip4[2] as u16) << 8) | ip4[3]);
            count += 2;
            break;
        }
        guard seg.len >= 1 && seg.len <= 4 else { return false; }
        var val: i64 = 0;
        for ch in seg {
            let d = ingest_hex_digit(ch);
            guard d >= 0 else { return false; }
            val = (val << 4) | d;
        }
        words[count] = val as! u16;
        count += 1;
        i = seg_end;
        if i < slen {
            if i + 1 < slen && s[i + 1] == ':' {
                guard compress_at < 0 else { return false; }
                compress_at = count;
                i += 2;
                if i == slen { break; }
            } else {
                i += 1;
                guard i < slen else { return false; }
            }
        }
    }

    if compress_at >= 0 {
        guard count < 8 else { return false; }
        let tail_len = count - compress_at;
        let dst_tail = 8 - tail_len;
        for k in compress_at {
            out[k] = words[k];
        }
        for k in tail_len {
            out[dst_tail + k] = words[compress_at + k];
        }
        return true;
    }
    guard count == 8 else { return false; }
    out = words;
    return true;
}

fn ingest_is_local_host(raw_host: const u8[:]) -> bool {
    var host = raw_host;
    if host.len >= 2 && host[0] == '[' && host[host.len - 1] == ']' {
        host = host[1..(host.len - 1)];
    }
    if ingest_eq_ci(host, "localhost") || host == "::1" || host == "::" {
        return true;
    }
    var ip4: u8[4] = [0; 4];
    if ingest_parse_ipv4(host, ip4) {
        return ingest_is_local_ipv4_bytes(ip4[0], ip4[1], ip4[2], ip4[3]);
    }
    var ip6: u16[8] = [0; 8];
    if ingest_parse_ipv6(host, ip6) {
        let zero_head = ip6[0] == 0 && ip6[1] == 0 && ip6[2] == 0 && ip6[3] == 0 && ip6[4] == 0;
        if zero_head && ip6[5] == 0 && ip6[6] == 0 && (ip6[7] == 0 || ip6[7] == 1) {
            return true;
        }
        if zero_head && ip6[5] == 0xFFFF {
            return ingest_is_local_ipv4_bytes(
                (ip6[6] >> 8) as! u8,
                (ip6[6] & 0xFF) as! u8,
                (ip6[7] >> 8) as! u8,
                (ip6[7] & 0xFF) as! u8,
            );
        }
        if (ip6[0] & 0xFE00) == 0xFC00 || (ip6[0] & 0xFFC0) == 0xFE80 {
            return true;
        }
    }
    if ingest_starts_with_ci(host, "fc") || ingest_starts_with_ci(host, "fd") || ingest_starts_with_ci(host, "fe80:") {
        return true;
    }
    return false;
}

enum FeederKind {
    None,
    Mmap,
    TcpIcy,
    WingStream,
    WingHls,
}

// Lazy-allocating daemon decoder wrapper: reserves 2 GB virtual data stacks only for codecs actually played.
root struct DaemonLazyCodec {
    format:           kometa_codec::AudioFormat           = kometa_codec::AudioFormat.Unknown,
    stream_info:      kometa_codec::AudioStreamInfo       = kometa_codec::AudioStreamInfo { .. },
    src_pos:          i64                                 = 0,
    data_start_pos:   i64                                 = 0,
    rebased_bytes:    i64                                 = 0,
    raw_channels:     u8                                  = 0,
    downmix_stereo:   bool                                = false,
    raw_mode:         bool                                = false,
    ready:            bool                                = false,
    current_frame:    u64                                 = 0,
    seek_skip_frames: i64                                 = 0,
    raw_pcm_enc:      kometa_codec::PcmSampleEncoding     = kometa_codec::PcmSampleEncoding.Unknown,
    raw_pcm_bps:      i64                                 = 0,
    wav:              kometa_codec::WavDecoder            = kometa_codec::WavDecoder { .. },
    aiff:             kometa_codec::AiffDecoder           = kometa_codec::AiffDecoder { .. },
    dsd:              kometa_codec::DsdDecoder[>..]       = [],
    flac:             kometa_codec::FlacDecoder[>..]      = [],
    alac:             kometa_codec::AlacDecoder[>..]      = [],
    ogg_flac:         kometa_codec::OggFlacDecoder[>..]   = [],
    mp3:              kometa_codec::Mp3Decoder[>..]       = [],
    vorbis:           kometa_codec::OggVorbisDecoder[>..] = [],
    opus:             kometa_codec::OggOpusDecoder[>..]   = [],
    aac:              kometa_codec::AacDecoder[>..]       = [],
    ac3:              kometa_codec::Ac3Decoder[>..]       = [],
    wavpack:          kometa_codec::WavPackDecoder[>..]   = [],
    ape:              kometa_codec::ApeDecoder[>..]       = [],
    mpc:              kometa_codec::MpcDecoder[>..]       = [],
    wma:              kometa_codec::WmaDecoder[>..]       = [],
}

inline fn wav_ref(d: DaemonLazyCodec&) -> kometa_codec::WavDecoder& { return d.wav; }
inline fn aiff_ref(d: DaemonLazyCodec&) -> kometa_codec::AiffDecoder& { return d.aiff; }
fn dsd_ref(d: DaemonLazyCodec&) -> kometa_codec::DsdDecoder& { if d.dsd.len == 0 { d.dsd.push(kometa_codec::DsdDecoder { .. }); } return d.dsd[0]; }
fn flac_ref(d: DaemonLazyCodec&) -> kometa_codec::FlacDecoder& { if d.flac.len == 0 { d.flac.push(kometa_codec::FlacDecoder { .. }); } return d.flac[0]; }
fn alac_ref(d: DaemonLazyCodec&) -> kometa_codec::AlacDecoder& { if d.alac.len == 0 { d.alac.push(kometa_codec::AlacDecoder { .. }); } return d.alac[0]; }
fn ogg_flac_ref(d: DaemonLazyCodec&) -> kometa_codec::OggFlacDecoder& { if d.ogg_flac.len == 0 { d.ogg_flac.push(kometa_codec::OggFlacDecoder { .. }); } return d.ogg_flac[0]; }
fn mp3_ref(d: DaemonLazyCodec&) -> kometa_codec::Mp3Decoder& { if d.mp3.len == 0 { d.mp3.push(kometa_codec::Mp3Decoder { .. }); } return d.mp3[0]; }
fn vorbis_ref(d: DaemonLazyCodec&) -> kometa_codec::OggVorbisDecoder& { if d.vorbis.len == 0 { d.vorbis.push(kometa_codec::OggVorbisDecoder { .. }); } return d.vorbis[0]; }
fn opus_ref(d: DaemonLazyCodec&) -> kometa_codec::OggOpusDecoder& { if d.opus.len == 0 { d.opus.push(kometa_codec::OggOpusDecoder { .. }); } return d.opus[0]; }
fn aac_ref(d: DaemonLazyCodec&) -> kometa_codec::AacDecoder& { if d.aac.len == 0 { d.aac.push(kometa_codec::AacDecoder { .. }); } return d.aac[0]; }
fn ac3_ref(d: DaemonLazyCodec&) -> kometa_codec::Ac3Decoder& { if d.ac3.len == 0 { d.ac3.push(kometa_codec::Ac3Decoder { .. }); } return d.ac3[0]; }
fn wavpack_ref(d: DaemonLazyCodec&) -> kometa_codec::WavPackDecoder& { if d.wavpack.len == 0 { d.wavpack.push(kometa_codec::WavPackDecoder { .. }); } return d.wavpack[0]; }
fn ape_ref(d: DaemonLazyCodec&) -> kometa_codec::ApeDecoder& { if d.ape.len == 0 { d.ape.push(kometa_codec::ApeDecoder { .. }); } return d.ape[0]; }
fn mpc_ref(d: DaemonLazyCodec&) -> kometa_codec::MpcDecoder& { if d.mpc.len == 0 { d.mpc.push(kometa_codec::MpcDecoder { .. }); } return d.mpc[0]; }
fn wma_ref(d: DaemonLazyCodec&) -> kometa_codec::WmaDecoder& { if d.wma.len == 0 { d.wma.push(kometa_codec::WmaDecoder { .. }); } return d.wma[0]; }

inline fn has_wav(d: const DaemonLazyCodec&) -> bool { let _ = d; return true; }
inline fn has_aiff(d: const DaemonLazyCodec&) -> bool { let _ = d; return true; }
inline fn has_dsd(d: const DaemonLazyCodec&) -> bool { return d.dsd.len > 0; }
inline fn has_flac(d: const DaemonLazyCodec&) -> bool { return d.flac.len > 0; }
inline fn has_alac(d: const DaemonLazyCodec&) -> bool { return d.alac.len > 0; }
inline fn has_ogg_flac(d: const DaemonLazyCodec&) -> bool { return d.ogg_flac.len > 0; }
inline fn has_mp3(d: const DaemonLazyCodec&) -> bool { return d.mp3.len > 0; }
inline fn has_vorbis(d: const DaemonLazyCodec&) -> bool { return d.vorbis.len > 0; }
inline fn has_opus(d: const DaemonLazyCodec&) -> bool { return d.opus.len > 0; }
inline fn has_aac(d: const DaemonLazyCodec&) -> bool { return d.aac.len > 0; }
inline fn has_ac3(d: const DaemonLazyCodec&) -> bool { return d.ac3.len > 0; }
inline fn has_wavpack(d: const DaemonLazyCodec&) -> bool { return d.wavpack.len > 0; }
inline fn has_ape(d: const DaemonLazyCodec&) -> bool { return d.ape.len > 0; }
inline fn has_mpc(d: const DaemonLazyCodec&) -> bool { return d.mpc.len > 0; }
inline fn has_wma(d: const DaemonLazyCodec&) -> bool { return d.wma.len > 0; }

inline fn ogg_flac_discard_pos(d: const DaemonLazyCodec&) -> i64 { return if d.ogg_flac.len > 0 { d.ogg_flac[0].ogg.safe_discard_pos() } else { 0 }; }
inline fn vorbis_discard_pos(d: const DaemonLazyCodec&) -> i64 { return if d.vorbis.len > 0 { d.vorbis[0].ogg.safe_discard_pos() } else { 0 }; }
inline fn opus_discard_pos(d: const DaemonLazyCodec&) -> i64 { return if d.opus.len > 0 { d.opus[0].ogg.safe_discard_pos() } else { 0 }; }
inline fn mpc_discard_pos(d: const DaemonLazyCodec&) -> i64 { return if d.mpc.len > 0 { d.mpc[0].safe_discard_pos() } else { 0 }; }

fn clear_stream_slots(d: DaemonLazyCodec&) {
    match d.format {
        Wav => { d.wav = kometa_codec::WavDecoder { .. }; },
        Aiff => { d.aiff = kometa_codec::AiffDecoder { .. }; },
        Dsd => { if d.dsd.len > 0 { d.dsd[0] = kometa_codec::DsdDecoder { .. }; } },
        Flac => { if d.flac.len > 0 { d.flac[0].reset(); } },
        Alac => { if d.alac.len > 0 { d.alac[0].reset(); } },
        OggFlac => { if d.ogg_flac.len > 0 { d.ogg_flac[0].reset(); } },
        Mp3 => { if d.mp3.len > 0 { d.mp3[0].reset(); } },
        OggVorbis => { if d.vorbis.len > 0 { d.vorbis[0].reset(); } },
        OggOpus => { if d.opus.len > 0 { d.opus[0].reset(); } },
        AacAdts => { if d.aac.len > 0 { d.aac[0].reset(); } },
        Ac3, Eac3 => { if d.ac3.len > 0 { d.ac3[0].reset(); } },
        WavPack => { if d.wavpack.len > 0 { d.wavpack[0].reset(); } },
        Ape => { if d.ape.len > 0 { d.ape[0].reset(); } },
        Mpc => { if d.mpc.len > 0 { d.mpc[0].reset(); } },
        Wma => { if d.wma.len > 0 { d.wma[0].reset(); } },
        Pcm, Unknown => {},
    }
}

fn reset(d: DaemonLazyCodec&) { kometa_codec::codec_dec_reset(d); }
inline fn info(d: const DaemonLazyCodec&) -> kometa_codec::AudioStreamInfo { return kometa_codec::codec_dec_info(d); }
inline fn is_ready(d: const DaemonLazyCodec&) -> bool { return kometa_codec::codec_dec_is_ready(d); }
inline fn position_frames(d: const DaemonLazyCodec&) -> u64 { return kometa_codec::codec_dec_position_frames(d); }
inline fn position_ms(d: const DaemonLazyCodec&) -> u64 { return kometa_codec::codec_dec_position_ms(d); }
inline fn cursor_offset(d: const DaemonLazyCodec&) -> i64 { return kometa_codec::codec_dec_cursor_offset(d); }
fn rebase_input(d: DaemonLazyCodec&, consumed: i64) -> bool { return kometa_codec::codec_dec_rebase_input(d, consumed); }
fn set_downmix_stereo(d: DaemonLazyCodec&, enabled: bool) { kometa_codec::codec_dec_set_downmix_stereo(d, enabled); }
fn init(d: DaemonLazyCodec&, src: const u8[:]) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init(d, src); }
fn flush_raw_state(d: DaemonLazyCodec&) -> bool { return kometa_codec::codec_dec_flush_raw_state(d); }
fn init_raw_opus(d: DaemonLazyCodec&, head_bytes: const u8[:]) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_opus(d, head_bytes); }
fn init_raw_opus_params(d: DaemonLazyCodec&, channels: u8, input_sample_rate: u32 = 48000, pre_skip: u16 = 0, output_gain_q8: i16 = 0) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_opus_params(d, channels, input_sample_rate, pre_skip, output_gain_q8); }
fn init_raw_vorbis(d: DaemonLazyCodec&, p0: const u8[:], p1: const u8[:], p2: const u8[:]) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_vorbis(d, p0, p1, p2); }
fn init_raw_flac(d: DaemonLazyCodec&, streaminfo: const u8[:]) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_flac(d, streaminfo); }
fn init_raw_aac(d: DaemonLazyCodec&, asc: const u8[:]) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_aac(d, asc); }
fn init_raw_mp3(d: DaemonLazyCodec&, sample_rate: u32 = 0, channels: u8 = 0) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_mp3(d, sample_rate, channels); }
fn init_raw_alac(d: DaemonLazyCodec&, cookie: const u8[:]) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_alac(d, cookie); }
fn init_raw_ac3(d: DaemonLazyCodec&, is_eac3: bool = false, sample_rate: u32 = 0, channels: u8 = 0) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_ac3(d, is_eac3, sample_rate, channels); }
fn init_raw_wma(d: DaemonLazyCodec&, format_tag: u16, channels: u16, sample_rate: u32, avg_bytes_per_sec: u32, block_align: u16, bits_per_sample: u16, codec_data: const u8[:]) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_wma(d, format_tag, channels, sample_rate, avg_bytes_per_sec, block_align, bits_per_sample, codec_data); }
fn init_raw_pcm(d: DaemonLazyCodec&, encoding: kometa_codec::PcmSampleEncoding, sample_rate: u32, channels: u8, bits_per_sample: u8 = 0) -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_pcm(d, encoding, sample_rate, channels, bits_per_sample); }
fn init_raw_adpcm(d: DaemonLazyCodec&, encoding: kometa_codec::AdpcmEncoding, sample_rate: u32, channels: u8, block_align: u16, samples_per_block: u16 = 0, extra_data: const u8[:] = "") -> kometa_codec::CodecError { return kometa_codec::codec_dec_init_raw_adpcm(d, encoding, sample_rate, channels, block_align, samples_per_block, extra_data); }
fn decode_raw_packet(d: DaemonLazyCodec&, pkt: const u8[:], out_interleaved_f32: f32[:]) -> kometa_codec::DecodeResult { return kometa_codec::codec_dec_decode_raw_packet(d, pkt, out_interleaved_f32); }
fn seek_to_frame(d: DaemonLazyCodec&, src: const u8[:], target_frame: u64) -> kometa_codec::CodecError { return kometa_codec::codec_dec_seek_to_frame(d, src, target_frame); }
fn seek_to_ms(d: DaemonLazyCodec&, src: const u8[:], target_ms: u64) -> kometa_codec::CodecError { return kometa_codec::codec_dec_seek_to_ms(d, src, target_ms); }
fn decode_chunk(d: DaemonLazyCodec&, src: const u8[:], out_interleaved_f32: f32[:]) -> kometa_codec::DecodeResult { return kometa_codec::codec_dec_decode_chunk(d, src, out_interleaved_f32); }

// Top-level deck owners (Goose disallows nested `root struct` fields inside structs).
var g_ds_a:             kometa::DeckSource          = kometa::DeckSource { .. };
var g_ds_b:             kometa::DeckSource          = kometa::DeckSource { .. };
var g_ds_probe:         kometa::DeckSource          = kometa::DeckSource { .. };
var g_pipe_a:           kometa::AudioStreamPipeline = kometa::AudioStreamPipeline { .. };
var g_pipe_b:           kometa::AudioStreamPipeline = kometa::AudioStreamPipeline { .. };
var g_dec_a:            DaemonLazyCodec             = DaemonLazyCodec { .. };
var g_dec_b:            DaemonLazyCodec             = DaemonLazyCodec { .. };
var g_dec_probe:        DaemonLazyCodec             = DaemonLazyCodec { .. };
var g_sess:             wcli::Client                = wcli::Client { .. };
var g_sess_ready:       bool                        = false;
var g_sess_allow_local: bool                        = false;
var g_slot_busy:        bool[2]                     = [false, false];
var g_stream_a:         wcli::ResponseStream        = wcli::ResponseStream { .. };
var g_stream_b:         wcli::ResponseStream        = wcli::ResponseStream { .. };
var g_sig_a:            wcli::AbortSignal           = wcli::AbortSignal { .. };
var g_sig_b:            wcli::AbortSignal           = wcli::AbortSignal { .. };
var g_hdr_a:            u8[..8192]                  = [];
var g_hdr_b:            u8[..8192]                  = [];
var g_hls_a:            kometa::HlsPlaylistCursor   = kometa::HlsPlaylistCursor { .. };
var g_hls_b:            kometa::HlsPlaylistCursor   = kometa::HlsPlaylistCursor { .. };
var g_m3u8_a:           u8[..32768]                 = [];
var g_m3u8_b:           u8[..32768]                 = [];
var g_cov_sess:         wcli::Client                = wcli::Client { .. };
var g_cov_ready:        bool                        = false;
var g_cov_sig:          wcli::AbortSignal           = wcli::AbortSignal { .. };
var g_cov_strm:         wcli::ResponseStream        = wcli::ResponseStream { .. };

inline fn feeder_ds(id: u8) -> kometa::DeckSource& { return if id == 0 { g_ds_a } else { g_ds_b }; }
inline fn feeder_pipe(id: u8) -> kometa::AudioStreamPipeline& { return if id == 0 { g_pipe_a } else { g_pipe_b }; }
inline fn feeder_dec(id: u8) -> DaemonLazyCodec& { return if id == 0 { g_dec_a } else { g_dec_b }; }
inline fn feeder_sess(_id: u8) -> wcli::Client& { return g_sess; }
inline fn feeder_stream(id: u8) -> wcli::ResponseStream& { return if id == 0 { g_stream_a } else { g_stream_b }; }
inline fn feeder_sig(id: u8) -> wcli::AbortSignal& { return if id == 0 { g_sig_a } else { g_sig_b }; }
inline fn feeder_hdr(id: u8) -> u8[..8192]& { return if id == 0 { g_hdr_a } else { g_hdr_b }; }
inline fn feeder_hls(id: u8) -> kometa::HlsPlaylistCursor& { return if id == 0 { g_hls_a } else { g_hls_b }; }
inline fn feeder_m3u8_buf(id: u8) -> u8[..32768]& { return if id == 0 { g_m3u8_a } else { g_m3u8_b }; }

// Unified chunked media feeder supporting MmapFile local seeking and non-blocking HTTP/ICY/HLS.
struct DeckFeeder {
    slot_id:            u8                     = 0,
    kind:               FeederKind             = FeederKind.None,
    uri:                u8[512]                = [0; 512],
    uri_len:            u16                    = 0,
    allow_local:        bool                   = false,
    mf:                 kometa_ipc::MappedFile = kometa_ipc::MappedFile { .. },
    sock_fd:            i64                    = -1,
    connect_pending:    bool                   = false,
    hdr_done:           bool                   = false,
    req_buf:            u8[1024]               = [0; 1024],
    req_len:            i64                    = 0,
    req_off:            i64                    = 0,
    redirects:          u8                     = 0,
    stream_eof:         bool                   = false,
    stream_err:         bool                   = false,
    ready:              bool                   = false,
    icy_title:          u8[128]                = [0; 128],
    icy_len:            u8                     = 0,
    hls_reload_ns:      i64                    = 0,
    reconnect_attempts: u8                     = 0,
    next_retry_ns:      i64                    = 0,
    reconnecting:       bool                   = false,
    last_err:           u8[96]                 = [0; 96],
    last_err_len:       u8                     = 0,
}

fn feeder_set_err(f: DeckFeeder&, msg: const u8[:]) {
    kometa_ipc::ipc_set_text8(f.last_err, f.last_err_len, msg);
}

fn feeder_set_ds_err(f: DeckFeeder&, ds: const kometa::DeckSource&, fallback: const u8[:]) {
    let rej = ds.reject_message();
    if rej.len > 0 {
        feeder_set_err(f, rej);
    } else {
        feeder_set_err(f, fallback);
    }
}

fn feeder_is_live_net(f: const DeckFeeder&) -> bool {
    if f.kind == FeederKind.TcpIcy || f.kind == FeederKind.WingStream { return true; }
    return f.kind == FeederKind.WingHls && !feeder_hls(f.slot_id).end_list;
}

fn feeder_schedule_retry(f: DeckFeeder&, reason: const u8[:]) -> bool {
    if f.reconnect_attempts >= INGEST_MAX_RECONNECTS {
        f.reconnecting = false;
        f.next_retry_ns = 0;
        feeder_set_err(f, str(reason, " (retries exhausted)"));
        return false;
    }
    f.reconnect_attempts += 1;
    let shift = min(4, (f.reconnect_attempts as i64) - 1);
    let backoff_ns: i64 = (500_000_000 << shift);
    f.next_retry_ns = clock_ns() + backoff_ns;
    f.reconnecting = true;
    feeder_set_err(f, str(reason, " (retry ", f.reconnect_attempts, "/", INGEST_MAX_RECONNECTS, ")"));
    return true;
}

fn feeder_push_req(dst: u8[:], len: i64&, s: const u8[:]) {
    let n = min(s.len, dst.len - len);
    for i in n { dst[len + i] = s[i]; }
    len += n;
}

fn feeder_close(f: DeckFeeder&) {
    let id = f.slot_id;
    if f.kind == FeederKind.Mmap {
        kometa_ipc::file_close(f.mf);
    } else if f.kind == FeederKind.TcpIcy {
        if f.sock_fd > 0 { net::tcp_close(f.sock_fd); }
    } else if f.kind == FeederKind.WingStream || f.kind == FeederKind.WingHls {
        let strm .= feeder_stream(id);
        let sess .= feeder_sess(id);
        if strm.active {
            wcli::close_response_stream(sess, strm);
        }
    }
    f.kind = FeederKind.None;
    f.sock_fd = -1;
    f.connect_pending = false;
    f.hdr_done = false;
    feeder_hdr(id).clear();
    f.req_len = 0;
    f.req_off = 0;
    f.stream_eof = false;
    f.stream_err = false;
    f.ready = false;
    feeder_ds(id).reset(0, true);
    feeder_pipe(id).reset(kometa::StreamPipelineConfig { downmix_stereo: true, .. });
    feeder_hls(id).reset();
    feeder_m3u8_buf(id).clear();
    f.icy_len = 0;
    f.hls_reload_ns = 0;
    g_slot_busy[(id & 1) as i64] = false;
}

fn feeder_open_tcp_icy(
    f:         DeckFeeder&,
    host:      const u8[:],
    port:      u16,
    path:      const u8[:],
    redirects: u8,
) -> bool {
    let id = f.slot_id;
    let _ = net::tcp_init();
    var conn_state: i32 = 0;
    let fd = net::tcp_connect_begin(host, port, conn_state);
    guard fd > 0 else { return false; }
    let _ = net::tcp_set_nonblocking(fd, true);
    let _ = net::tcp_set_nodelay(fd, true);

    f.kind = FeederKind.TcpIcy;
    f.sock_fd = fd;
    f.connect_pending = (conn_state == 0);
    f.hdr_done = false;
    feeder_hdr(id).clear();
    f.redirects = redirects;
    f.req_len = 0;
    f.req_off = 0;
    feeder_push_req(f.req_buf[..], f.req_len, "GET ");
    feeder_push_req(f.req_buf[..], f.req_len, path);
    feeder_push_req(f.req_buf[..], f.req_len, " HTTP/1.0\r\nHost: ");
    feeder_push_req(f.req_buf[..], f.req_len, host);
    feeder_push_req(f.req_buf[..], f.req_len, "\r\nUser-Agent: kometa-fm/0.1\r\nIcy-MetaData: 1\r\nAccept: */*\r\nConnection: close\r\n\r\n");
    feeder_pipe(id).reset(kometa::StreamPipelineConfig { downmix_stereo: true, .. });
    return true;
}

fn feeder_wing_open_stream(id: u8, url: const u8[:], allow_local: bool, read_ms: u32) -> bool {
    let cfg = wcli::Config {
        timeout_ms:                3000,
        connect_timeout_ms:        1500,
        read_timeout_ms:           read_ms,
        unlimited_response_stream: true,
        allow_loopback_ssrf:       allow_local,
        tls_min_version:           tls::TlsMinVersion.Tls12,
        ..
    };
    let sess .= feeder_sess(id);
    let strm .= feeder_stream(id);
    let sig .= feeder_sig(id);
    if strm.active {
        wcli::close_response_stream(sess, strm);
    }
    if !g_sess_ready || (g_sess_allow_local != allow_local && !g_stream_a.active && !g_stream_b.active) {
        g_sess = wcli::new_client(cfg);
        g_sess_ready = true;
        g_sess_allow_local = allow_local;
    }
    var req = http::Request { .. };
    guard req.url.try_set(url) else { return false; }
    sig = wcli::AbortSignal { .. };
    let err = wcli::open_response_stream(sess, req, sig, strm);
    guard http::ok(err) && strm.status_code >= 200 && strm.status_code < 300 else {
        if strm.active { wcli::close_response_stream(sess, strm); }
        return false;
    }
    return true;
}

fn feeder_open_wing(f: DeckFeeder&, uri: const u8[:], allow_local: bool) -> bool {
    let id = f.slot_id;
    guard feeder_wing_open_stream(id, uri, allow_local, 40) else { return false; }
    f.kind = FeederKind.WingStream;
    feeder_pipe(id).reset(kometa::StreamPipelineConfig { downmix_stereo: true, .. });
    return true;
}

fn ingest_resolve_url<B>(base: const u8[:], rel: const u8[:], out: B&) -> bool {
    out.clear();
    let t = ingest_trim_ows(rel);
    guard t.len > 0 else { return false; }
    if ingest_starts_with_ci(t, "http://") || ingest_starts_with_ci(t, "https://") {
        guard t.len <= 512 else { return false; }
        out.append(t);
        return true;
    }
    var auth_start: i64 = 0;
    for i in 0..max(0, base.len - 2) {
        if base[i] == ':' && base[i + 1] == '/' && base[i + 2] == '/' {
            auth_start = i + 3;
            break;
        }
    }
    guard auth_start > 0 else { return false; }
    var path_start = base.len;
    for i in auth_start..base.len {
        if base[i] == '/' || base[i] == '?' {
            path_start = i;
            break;
        }
    }
    var scan_end = base.len;
    for i in path_start..base.len {
        if base[i] == '?' {
            scan_end = i;
            break;
        }
    }
    if t[0] == '/' {
        guard path_start + t.len <= 512 else { return false; }
        out.append(base[..path_start]);
        out.append(t);
        return true;
    }
    var dir_end = path_start;
    var j = scan_end - 1;
    while j >= path_start {
        if base[j] == '/' {
            dir_end = j + 1;
            break;
        }
        j -= 1;
    }
    let need = dir_end + (if dir_end == path_start { 1 } else { 0 }) + t.len;
    guard need <= 512 else { return false; }
    out.append(base[..dir_end]);
    if dir_end == path_start { out.push('/'); }
    out.append(t);
    return true;
}

fn feeder_fetch_small<B>(id: u8, url: const u8[:], allow_local: bool, out: B&) -> bool {
    out.clear();
    guard feeder_wing_open_stream(id, url, allow_local, 300) else { return false; }
    let sess .= feeder_sess(id);
    let strm .= feeder_stream(id);
    let sig .= feeder_sig(id);
    var tmp: u8[8192] = [0; 8192];
    for _ in 64 {
        let space = out.cap - out.len;
        if space <= 0 { break; }
        let want = min(space, 8192);
        let n, rst = wcli::read_response_stream_chunk(sess, strm, tmp[..want], sig);
        if n > 0 && n <= out.cap - out.len {
            out.append(tmp[..n]);
        }
        if rst == wcli::ResponseStreamReadStatus.Eof { break; }
        if rst == wcli::ResponseStreamReadStatus.Error || rst == wcli::ResponseStreamReadStatus.Aborted {
            wcli::close_response_stream(sess, strm);
            return false;
        }
    }
    wcli::close_response_stream(sess, strm);
    return out.len > 0;
}

fn ingest_is_image_magic(src: const u8[:]) -> bool {
    if src.len >= 3 && src[0] == 0xFF && src[1] == 0xD8 && src[2] == 0xFF { return true; }
    if src.len >= 8 && src[0] == 0x89 && src[1] == 'P' && src[2] == 'N' && src[3] == 'G'
        && src[4] == 0x0D && src[5] == 0x0A && src[6] == 0x1A && src[7] == 0x0A {
        return true;
    }
    if src.len >= 12 && src[0] == 'R' && src[1] == 'I' && src[2] == 'F' && src[3] == 'F'
        && src[8] == 'W' && src[9] == 'E' && src[10] == 'B' && src[11] == 'P' {
        return true;
    }
    return false;
}

// Fetches bounded HTTPS artwork bytes into `out`, validating JPEG/PNG/WebP magic headers.
// Fails closed silently on SSRF, HTTP error, size overflow, or unrecognized payload.
fn ingest_fetch_ext_cover(url: const u8[:], max_cap: i64, out: u8[>..]&) -> bool {
    out.clear();
    guard url.len > 8 && max_cap > 0 && ingest_starts_with_ci(url, "https://") else { return false; }

    if !g_cov_ready {
        let cfg = wcli::Config {
            timeout_ms:          1500,
            connect_timeout_ms:  1000,
            read_timeout_ms:     1000,
            allow_loopback_ssrf: false,
            tls_min_version:     tls::TlsMinVersion.Tls12,
            ..
        };
        g_cov_sess = wcli::new_client(cfg);
        g_cov_ready = true;
    }
    if g_cov_strm.active {
        wcli::close_response_stream(g_cov_sess, g_cov_strm);
    }
    var req = http::Request { .. };
    guard req.url.try_set(url) else { return false; }
    g_cov_sig = wcli::AbortSignal { .. };
    let err = wcli::open_response_stream(g_cov_sess, req, g_cov_sig, g_cov_strm);
    guard http::ok(err) && g_cov_strm.status_code >= 200 && g_cov_strm.status_code < 300 else {
        if g_cov_strm.active { wcli::close_response_stream(g_cov_sess, g_cov_strm); }
        return false;
    }

    var tmp: u8[8192] = [0; 8192];
    for _ in 160 {
        let rem = max_cap - out.len;
        if rem <= 0 { break; }
        let want = min(rem, 8192);
        let n, rst = wcli::read_response_stream_chunk(g_cov_sess, g_cov_strm, tmp[..want], g_cov_sig);
        if n > 0 {
            if out.len + n > max_cap {
                out.clear();
                wcli::close_response_stream(g_cov_sess, g_cov_strm);
                return false;
            }
            out.append(tmp[..n]);
        }
        if rst == wcli::ResponseStreamReadStatus.Eof { break; }
        if rst == wcli::ResponseStreamReadStatus.Error || rst == wcli::ResponseStreamReadStatus.Aborted {
            out.clear();
            wcli::close_response_stream(g_cov_sess, g_cov_strm);
            return false;
        }
    }
    wcli::close_response_stream(g_cov_sess, g_cov_strm);

    guard out.len > 0 && out.len <= max_cap && ingest_is_image_magic(out[..]) else {
        out.clear();
        return false;
    }
    return true;
}

fn feeder_hls_has_magic(src: const u8[:]) -> bool {
    let slen = src.len;
    var i: i64 = 0;
    if slen >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF { i = 3; }
    while i < slen && (src[i] == ' ' || src[i] == '\t' || src[i] == '\r' || src[i] == '\n') { i += 1; }
    return slen - i >= 7 && src[i..(i + 7)] == "#EXTM3U";
}

fn feeder_hls_advance_segment(f: DeckFeeder&, allow_reload: bool) -> bool {
    let id = f.slot_id;
    let hls .= feeder_hls(id);
    let mbuf .= feeder_m3u8_buf(id);
    let pipe .= feeder_pipe(id);
    let base_url = f.uri[..f.uri_len];

    var seg, st = hls.next_segment(mbuf[..]);
    if st == kometa::HlsStepStatus.End {
        if hls.end_list {
            f.stream_eof = true;
            pipe.mark_eos();
            return true;
        }
        if !allow_reload { return false; }
        let min_wait_ns = max(1_000_000_000, ((hls.target_duration_sec as i64) * 500_000_000));
        if clock_ns() - f.hls_reload_ns < min_wait_ns {
            return true;
        }
        guard feeder_fetch_small(id, base_url, f.allow_local, mbuf) else { return false; }
        guard hls.begin_playlist(mbuf[..]) else { return false; }
        f.hls_reload_ns = clock_ns();
        seg, st = hls.next_segment(mbuf[..]);
        if st == kometa::HlsStepStatus.End { return true; }
    }
    guard st == kometa::HlsStepStatus.Segment else { return false; }

    var resolved: u8[..1024] = [];
    if seg.has_init_map && seg.init_changed && seg.init_uri.len > 0 {
        guard ingest_resolve_url(base_url, seg.init_uri[..], resolved) else { return false; }
        var init_buf: u8[..32768] = [];
        guard feeder_fetch_small(id, resolved[..], f.allow_local, init_buf) else { return false; }
        let _ = pipe.feed_bytes(init_buf[..]);
    }
    let seg_raw = seg.seg.uri.slice(mbuf[..]);
    guard ingest_resolve_url(base_url, seg_raw, resolved) else { return false; }
    return feeder_wing_open_stream(id, resolved[..], f.allow_local, 40);
}

fn feeder_open_hls_or_m3u<B>(
    f:            DeckFeeder&,
    url:          const u8[:],
    allow_local:  bool,
    out_redirect: B&,
    is_redirect:  bool&,
) -> bool {
    is_redirect = false;
    out_redirect.clear();
    let id = f.slot_id;
    let mbuf .= feeder_m3u8_buf(id);
    guard feeder_fetch_small(id, url, allow_local, mbuf) else { return false; }

    if !feeder_hls_has_magic(mbuf[..]) {
        // Plain `.m3u` link list: pick first non-comment URL for caller to reopen.
        var pos: i64 = 0;
        let raw = mbuf[..];
        let rlen = raw.len;
        while pos < rlen {
            var end = pos;
            while end < rlen && raw[end] != '\n' { end += 1; }
            let line = ingest_trim_ows(raw[pos..end]);
            pos = end + 1;
            if line.len == 0 || line[0] == '#' { continue; }
            guard ingest_resolve_url(url, line, out_redirect) else { return false; }
            is_redirect = true;
            return true;
        }
        return false;
    }

    let best_var, is_master = kometa::hls_pick_variant(mbuf[..], 0);
    if is_master {
        var var_url: u8[..1024] = [];
        guard ingest_resolve_url(url, best_var.uri.slice(mbuf[..]), var_url) else { return false; }
        for i in var_url.len { f.uri[i] = var_url[i]; }
        f.uri_len = var_url.len as! u16;
        var var_host: u8[..128] = [];
        var var_port: u16       = 0;
        var var_path: u8[..256] = [];
        let _ = ingest_split_url(var_url[..], var_host, var_port, var_path);
        let var_local = ingest_is_local_host(var_host[..]);
        guard allow_local || !var_local else { return false; }
        guard feeder_fetch_small(id, var_url[..], allow_local && var_local, mbuf) else { return false; }
    }

    let hls .= feeder_hls(id);
    hls.reset();
    guard hls.begin_playlist(mbuf[..]) else { return false; }
    f.kind = FeederKind.WingHls;
    f.hls_reload_ns = clock_ns();
    feeder_pipe(id).reset(kometa::StreamPipelineConfig { downmix_stereo: true, .. });
    return feeder_hls_advance_segment(f, false);
}

fn feeder_open_uri_with_policy(
    f:                 DeckFeeder&,
    uri:               const u8[:],
    reset_retry:       bool,
    initial_redirects: u8,
    inherit_policy:    bool,
    allow_local_in:    bool,
) -> bool {
    let saved_attempts: u8 = if reset_retry { 0 } else { f.reconnect_attempts };
    let saved_reconn = !reset_retry && f.reconnecting;
    let id = f.slot_id;
    var opened = false;
    defer if !opened { g_slot_busy[(id & 1) as i64] = false; }
    var cur_uri: u8[..1024] = [];
    guard uri.len <= cur_uri.cap else {
        feeder_set_err(f, "Invalid media URI");
        return false;
    }
    cur_uri.append(uri);
    var allow_initial = allow_local_in;
    let start_r: i64 = initial_redirects;

    for iter in 4 {
        let total_r = start_r + iter;
        if total_r > 3 { break; }
        feeder_close(f);
        g_slot_busy[(id & 1) as i64] = true;
        f.reconnect_attempts = saved_attempts;
        f.reconnecting = saved_reconn;
        f.redirects = total_r as! u8;
        if reset_retry {
            f.next_retry_ns = 0;
            f.last_err_len = 0;
        }
        let dec .= feeder_dec(id);
        dec.reset();
        dec.set_downmix_stereo(true);
        guard cur_uri.len > 0 && cur_uri.len <= 512 else {
            feeder_set_err(f, "Invalid media URI");
            return false;
        }
        for i in cur_uri.len { f.uri[i] = cur_uri[i]; }
        f.uri_len = cur_uri.len as! u16;

        var host: u8[..128] = [];
        var port: u16       = 0;
        var path: u8[..256] = [];
        let scheme = ingest_split_url(cur_uri[..], host, port, path);
        let is_local = ingest_is_local_host(host[..]);
        if !inherit_policy && iter == 0 {
            allow_initial = is_local;
        } else if !allow_initial && is_local {
            f.allow_local = false;
            feeder_set_err(f, "SSRF blocked local redirect");
            return false;
        }
        f.allow_local = allow_initial && is_local;

        if scheme == IngestScheme.LocalFile {
            let mf, ok_m = kometa_ipc::file_open(cur_uri[..]);
            guard ok_m && mf.size > 0 else {
                let tail_n = min(cur_uri.len, 64);
                let tail = cur_uri[(cur_uri.len - tail_n)..];
                let msg = str("Open failed: ", tail);
                feeder_set_err(f, msg[..]);
                return false;
            }
            f.mf = mf;
            f.kind = FeederKind.Mmap;
            feeder_ds(id).reset(mf.size as! i64, true);
            opened = true;
            return true;
        }
        if scheme == IngestScheme.HttpPlain {
            if feeder_open_tcp_icy(f, host[..], port, path[..], total_r as! u8) {
                opened = true;
                return true;
            }
            feeder_set_err(f, "Stream connect failed");
            return false;
        }
        if scheme == IngestScheme.HlsPlaylist {
            var next_uri: u8[..1024] = [];
            var is_red = false;
            guard feeder_open_hls_or_m3u(f, cur_uri[..], f.allow_local, next_uri, is_red) else {
                feeder_set_err(f, "HLS playlist open failed");
                return false;
            }
            if is_red {
                cur_uri.clear();
                cur_uri.append(next_uri[..]);
                continue;
            }
            opened = true;
            return true;
        }
        if feeder_open_wing(f, cur_uri[..], f.allow_local) {
            opened = true;
            return true;
        }
        feeder_set_err(f, "HTTPS stream open failed");
        return false;
    }
    feeder_set_err(f, "Too many redirects");
    return false;
}

fn feeder_open_uri_inner(f: DeckFeeder&, uri: const u8[:], reset_retry: bool) -> bool {
    return feeder_open_uri_with_policy(f, uri, reset_retry, 0, false, false);
}

// Opens a local path (via MmapFile) or HTTP/HTTPS/ICY/HLS URI into `f`.
fn feeder_open_uri(f: DeckFeeder&, uri: const u8[:]) -> bool {
    return feeder_open_uri_inner(f, uri, true);
}

fn ingest_pump_mmap_loop<D>(
    ds:        kometa::DeckSource&,
    dec:       D&,
    mf:        const kometa_ipc::MappedFile&,
    max_iters: i64,
    out_err:   bool&,
) -> kometa::DeckSourceStatus {
    out_err = false;
    if ds.phase == kometa::DeckPhase.Failed {
        return kometa::DeckSourceStatus.Error;
    }
    if ds.phase == kometa::DeckPhase.Eos {
        return kometa::DeckSourceStatus.Eos;
    }
    var st = if ds.need().required || !ds.ready {
        kometa::DeckSourceStatus.NeedRead
    } else {
        kometa::DeckSourceStatus.Ready
    };
    var tmp:   u8[65536] = [0; 65536];
    var steps: i64       = 0;
    while st == kometa::DeckSourceStatus.NeedRead && steps < max_iters {
        steps += 1;
        let req = ds.need();
        guard req.required else { break; }
        let file_sz = mf.size as! i64;
        if req.offset < 0 || req.offset >= file_sz {
            st = ds.feed_read(dec, max(0, min(req.offset, file_sz)), tmp[..0]);
            break;
        }
        let max_len = min(min(req.max_bytes, INGEST_MMAP_READ_CAP), file_sz - req.offset);
        guard max_len > 0 else {
            st = ds.feed_read(dec, req.offset, tmp[..0]);
            break;
        }
        let n, ok_r = kometa_ipc::file_read(mf, req.offset as! u64, tmp[..max_len]);
        guard ok_r && n > 0 else {
            out_err = true;
            return kometa::DeckSourceStatus.Error;
        }
        st = ds.feed_read(dec, req.offset, tmp[..n]);
    }
    return st;
}

fn feeder_pump_mmap_read(f: DeckFeeder&) -> kometa::DeckSourceStatus {
    let ds .= feeder_ds(f.slot_id);
    let dec .= feeder_dec(f.slot_id);
    var io_err = false;
    let st = ingest_pump_mmap_loop(ds, dec, f.mf, 16, io_err);
    if io_err || st == kometa::DeckSourceStatus.Error {
        f.stream_err = true;
        feeder_set_ds_err(f, ds, "Local file read error");
        return kometa::DeckSourceStatus.Error;
    }
    if st == kometa::DeckSourceStatus.Ready || st == kometa::DeckSourceStatus.PcmFrame {
        f.ready = true;
    }
    return st;
}

// Quickly probes a local audio file's duration and basename title without touching active decks.
fn ingest_probe_local_info<B>(uri: const u8[:], out_dur_ms: i64&, out_title: B&) -> bool {
    out_dur_ms = 0;
    out_title.clear();
    guard uri.len > 0 else { return false; }

    var host: u8[..128] = [];
    var port: u16       = 0;
    var path: u8[..256] = [];
    guard ingest_split_url(uri, host, port, path) == IngestScheme.LocalFile else { return false; }

    var last_sep: i64 = -1;
    for b, i in uri {
        if b == '/' || b == '\\' { last_sep = i; }
    }
    let bname = if last_sep >= 0 && last_sep + 1 < uri.len { uri[(last_sep + 1)..] } else { uri };
    let bn = min(bname.len, 256);
    if bn > 0 { out_title.append(bname[..bn]); }

    let mf, ok_m = kometa_ipc::file_open(uri);
    guard ok_m && mf.size > 0 else { return false; }
    defer kometa_ipc::file_close(mf);

    var io_err = false;
    var sample_rate: u32 = 0;
    var duration_ms: i64 = 0;
    if !g_slot_busy[1] {
        g_ds_b.reset(mf.size as! i64, false);
        g_dec_b.reset();
        defer {
            g_ds_b.reset(0, true);
            g_dec_b.reset();
        }
        let _ = ingest_pump_mmap_loop(g_ds_b, g_dec_b, mf, 128, io_err);
        let info = g_ds_b.info();
        sample_rate = info.sample_rate;
        duration_ms = info.duration_ms as! i64;
    } else if !g_slot_busy[0] {
        g_ds_a.reset(mf.size as! i64, false);
        g_dec_a.reset();
        defer {
            g_ds_a.reset(0, true);
            g_dec_a.reset();
        }
        let _ = ingest_pump_mmap_loop(g_ds_a, g_dec_a, mf, 128, io_err);
        let info = g_ds_a.info();
        sample_rate = info.sample_rate;
        duration_ms = info.duration_ms as! i64;
    } else {
        g_ds_probe.reset(mf.size as! i64, false);
        g_dec_probe.reset();
        defer {
            g_ds_probe.reset(0, true);
            g_dec_probe.reset();
        }
        let _ = ingest_pump_mmap_loop(g_ds_probe, g_dec_probe, mf, 128, io_err);
        let info = g_ds_probe.info();
        sample_rate = info.sample_rate;
        duration_ms = info.duration_ms as! i64;
    }
    guard !io_err && (sample_rate >= 8000 || duration_ms > 0) else { return false; }
    out_dur_ms = duration_ms;
    return true;
}

fn feeder_handle_tcp_redirect(f: DeckFeeder&, loc: const u8[:]) -> bool {
    guard f.redirects < 3 && loc.len > 0 else { return false; }
    var host: u8[..128] = [];
    var port: u16       = 0;
    var path: u8[..256] = [];
    let scheme = ingest_split_url(loc, host, port, path);
    if !f.allow_local && ingest_is_local_host(host[..]) {
        return false;
    }
    let prev_allow = f.allow_local;
    let next_r: u8 = f.redirects + 1;
    if scheme == IngestScheme.HlsPlaylist || scheme == IngestScheme.HttpsStream {
        net::tcp_close(f.sock_fd);
        f.sock_fd = -1;
        return feeder_open_uri_with_policy(f, loc, false, next_r, true, prev_allow);
    }
    guard scheme == IngestScheme.HttpPlain else { return false; }
    net::tcp_close(f.sock_fd);
    f.sock_fd = -1;
    return feeder_open_tcp_icy(f, host[..], port, path[..], next_r);
}

fn feeder_pump_tcp_icy(f: DeckFeeder&) {
    guard f.sock_fd > 0 && !f.stream_eof && !f.stream_err else { return; }
    if f.connect_pending {
        let cst = net::tcp_connect_poll(f.sock_fd);
        if cst == 0 { return; }
        if cst < 0 { feeder_set_err(f, "TCP connect failed"); f.stream_err = true; return; }
        f.connect_pending = false;
    }
    if f.req_off < f.req_len {
        let sent = net::tcp_send(f.sock_fd, f.req_buf[f.req_off..f.req_len]);
        if sent > 0 { f.req_off += sent; }
        else if sent < 0 { feeder_set_err(f, "TCP send failed"); f.stream_err = true; return; }
    }
    guard f.req_off >= f.req_len else { return; }

    let pipe .= feeder_pipe(f.slot_id);
    let hdr_buf .= feeder_hdr(f.slot_id);
    var tmp: u8[8192] = [0; 8192];
    for _ in 4 {
        let room = if f.hdr_done { min(pipe.available_input(), 8192) } else { min(INGEST_HDR_CAP - hdr_buf.len, 8192) };
        if room <= 0 { break; }
        let n = net::tcp_recv_nonblocking_slice(f.sock_fd, tmp[..room]);
        if n == -2 { break; }
        if n < 0 { feeder_set_err(f, "Stream read error"); f.stream_err = true; break; }
        if n == 0 {
            f.stream_eof = true;
            pipe.mark_eos();
            break;
        }
        if !f.hdr_done {
            hdr_buf.append(tmp[..n]);
            var hdr_end: i64 = 0;
            var metaint: i64 = 0;
            var is_icy = false;
            var status:  i32     = 0;
            var loc:     u8[256] = [0; 256];
            var loc_len: u16     = 0;
            let done, ok = ingest_parse_http_head(hdr_buf[..], hdr_end, metaint, is_icy, status, loc, loc_len);
            if done {
                guard ok else { feeder_set_err(f, "Invalid stream header"); f.stream_err = true; break; }
                if status == 301 || status == 302 || status == 303 || status == 307 || status == 308 {
                    if !feeder_handle_tcp_redirect(f, loc[..loc_len]) {
                        feeder_set_err(f, "Stream redirect blocked/failed");
                        f.stream_err = true;
                    }
                    break;
                }
                guard status >= 200 && status < 300 else {
                    feeder_set_err(f, str("Stream HTTP ", status));
                    f.stream_err = true;
                    break;
                }
                f.hdr_done = true;
                if metaint > 0 { let _ = pipe.set_icy_metaint(metaint); }
                if hdr_end < hdr_buf.len {
                    let _ = pipe.feed_bytes(hdr_buf[hdr_end..]);
                }
                hdr_buf.clear();
            }
        } else {
            let _ = pipe.feed_bytes(tmp[..n]);
        }
    }
}

fn feeder_pump_wing(f: DeckFeeder&) {
    let id = f.slot_id;
    let sess .= feeder_sess(id);
    let strm .= feeder_stream(id);
    let pipe .= feeder_pipe(id);
    guard !f.stream_eof && !f.stream_err else { return; }
    if !strm.active {
        if f.kind == FeederKind.WingHls {
            if !feeder_hls_advance_segment(f, true) { f.stream_err = true; }
        }
        return;
    }
    let avail = min(pipe.available_input(), 8192);
    guard avail > 0 else { return; }
    var tmp: u8[8192] = [0; 8192];
    let n, rst = wcli::read_response_stream_chunk(sess, strm, tmp[..avail], feeder_sig(id));
    if n > 0 {
        let _ = pipe.feed_bytes(tmp[..n]);
    }
    if rst == wcli::ResponseStreamReadStatus.Eof {
        if f.kind == FeederKind.WingHls {
            wcli::close_response_stream(sess, strm);
            if !feeder_hls_advance_segment(f, true) { f.stream_err = true; }
        } else {
            f.stream_eof = true;
            pipe.mark_eos();
        }
    } else if rst == wcli::ResponseStreamReadStatus.Error || rst == wcli::ResponseStreamReadStatus.Aborted {
        feeder_set_err(f, "Stream read error");
        f.stream_err = true;
    }
}

fn feeder_try_recover_stream(f: DeckFeeder&, default_reason: const u8[:]) -> kometa_codec::DecodeResult, kometa::DeckSourceStatus {
    let reason = if f.last_err_len > 0 { f.last_err[..f.last_err_len] } else { default_reason };
    if feeder_is_live_net(f) && feeder_schedule_retry(f, reason) {
        return kometa_codec::DecodeResult { .. }, kometa::DeckSourceStatus.NeedRead;
    }
    if f.last_err_len == 0 { feeder_set_err(f, default_reason); }
    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream, .. }, kometa::DeckSourceStatus.Error;
}

// Advances stream/mmap ingest and decodes up to one PCM chunk into `out_pcm`.
fn feeder_decode_step(f: DeckFeeder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, kometa::DeckSourceStatus {
    if f.next_retry_ns > 0 {
        if clock_ns() < f.next_retry_ns {
            return kometa_codec::DecodeResult { .. }, kometa::DeckSourceStatus.NeedRead;
        }
        f.next_retry_ns = 0;
        var saved_uri: u8[..512] = [];
        for i in clamp(f.uri_len as i64, 0, 512) { let _ = saved_uri.try_push(f.uri[i]); }
        if !feeder_open_uri_inner(f, saved_uri[..], false) {
            return feeder_try_recover_stream(f, "Reconnect dial failed");
        }
    }

    let id = f.slot_id;
    let dec .= feeder_dec(id);
    let ds .= feeder_ds(id);
    let pipe .= feeder_pipe(id);

    if f.kind == FeederKind.Mmap {
        let st_p = feeder_pump_mmap_read(f);
        if st_p == kometa::DeckSourceStatus.Error {
            feeder_set_ds_err(f, ds, "Local file read error");
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream, .. }, st_p;
        }
        if st_p == kometa::DeckSourceStatus.Eos {
            return kometa_codec::DecodeResult { .. }, st_p;
        }
        if st_p == kometa::DeckSourceStatus.NeedRead && !ds.ready {
            return kometa_codec::DecodeResult { .. }, kometa::DeckSourceStatus.NeedRead;
        }
        var res = kometa_codec::DecodeResult { .. };
        var st = st_p;
        for _ in 8 {
            res, st = ds.step(dec, out_pcm);
            if st == kometa::DeckSourceStatus.NeedRead {
                let st2 = feeder_pump_mmap_read(f);
                if st2 == kometa::DeckSourceStatus.Error {
                    feeder_set_ds_err(f, ds, "Local file read error");
                    return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream, .. }, st2;
                }
                if st2 == kometa::DeckSourceStatus.Eos || st2 == kometa::DeckSourceStatus.NeedRead {
                    return res, st2;
                }
                continue;
            }
            if st == kometa::DeckSourceStatus.Error {
                feeder_set_ds_err(f, ds, "Local decode error");
            }
            break;
        }
        if dec.ready { f.ready = true; }
        return res, st;
    }

    if f.kind == FeederKind.TcpIcy {
        feeder_pump_tcp_icy(f);
    } else if f.kind == FeederKind.WingStream || f.kind == FeederKind.WingHls {
        feeder_pump_wing(f);
    } else {
        return kometa_codec::DecodeResult { .. }, kometa::DeckSourceStatus.Eos;
    }

    if f.stream_err {
        return feeder_try_recover_stream(f, "Stream error");
    }
    let meta, has_meta = pipe.take_meta_update();
    if has_meta && meta.has_title {
        let n = min(meta.title.len, 128);
        for i in n { f.icy_title[i] = meta.title[i]; }
        f.icy_len = n as! u8;
    }
    let res = pipe.decode_step(dec, out_pcm);
    if dec.ready { f.ready = true; }
    if res.frames_written > 0 {
        f.reconnect_attempts = 0;
        f.reconnecting = false;
        f.next_retry_ns = 0;
        f.last_err_len = 0;
        return res, kometa::DeckSourceStatus.PcmFrame;
    }
    if f.stream_eof && pipe.buffered_bytes() == 0 {
        if feeder_is_live_net(f) {
            return feeder_try_recover_stream(f, "Stream disconnected");
        }
        return res, kometa::DeckSourceStatus.Eos;
    }
    if !res.err.ok() && res.err != kometa_codec::CodecError.NeedMoreInput {
        feeder_set_err(f, "Stream decode error");
        return res, kometa::DeckSourceStatus.Error;
    }
    return res, kometa::DeckSourceStatus.NeedRead;
}

// Seeks `f` to `target_ms` when backed by random-access `MmapFile` (`DeckSource`).
fn feeder_seek_ms(f: DeckFeeder&, target_ms: u64) -> bool {
    guard f.kind == FeederKind.Mmap else { return false; }
    let id = f.slot_id;
    let ds .= feeder_ds(id);
    let dec .= feeder_dec(id);
    let st = ds.seek_to_ms(dec, target_ms);
    if st == kometa::DeckSourceStatus.NeedRead {
        let st2 = feeder_pump_mmap_read(f);
        return st2 == kometa::DeckSourceStatus.Ready || st2 == kometa::DeckSourceStatus.Eos;
    }
    return st == kometa::DeckSourceStatus.Ready || st == kometa::DeckSourceStatus.Eos;
}

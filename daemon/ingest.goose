// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Chunked MmapFile random-access reader and non-blocking HTTP/ICY/HLS ingest.
namespace kometa_daemon;

import std;
import kometa from "..";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace core = wing_core;
namespace net = wing_net;
namespace http = wing_http;
namespace wcli = wing_client;
namespace tls = wing_tls;

const INGEST_CHUNK_BYTES:   i64 = 16384;
const INGEST_HDR_CAP:       i64 = 8192;
const INGEST_MMAP_READ_CAP: i64 = 65536;

enum IngestScheme {
    LocalFile,
    HttpPlain,
    HttpsOrHls,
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
    var v: u64 = 0;
    for ch in t {
        guard ch >= '0' && ch <= '9' else { return 0, false; }
        let d: u64 = ch - '0';
        guard v <= (0xFFFF_FFFF_FFFF_FFFF - d) / 10 else { return 0, false; }
        v = v * 10 + d;
    }
    return v, true;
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

    var slash = off;
    while slash < uri.len && uri[slash] != '/' { slash += 1; }
    let authority = uri[off..slash];
    var colon: i64 = -1;
    for ch, i in authority {
        if ch == ':' { colon = i; }
    }
    let host = if colon >= 0 { authority[..colon] } else { authority };
    guard host.len > 0 && host.len <= 128 else { return IngestScheme.LocalFile; }
    if colon >= 0 {
        let p_u64, ok_p = ingest_parse_u64(authority[(colon + 1)..]);
        guard ok_p && p_u64 > 0 && p_u64 <= 65535 else { return IngestScheme.LocalFile; }
        out_port = p_u64 as! u16;
    }
    let _ = out_host.try_set(host);
    if slash < uri.len {
        let _ = out_path.try_set(uri[slash..]);
    } else {
        let _ = out_path.try_set("/");
    }
    let pview = out_path[..];
    let has_m3u = (pview.len >= 5 && ingest_eq_ci(pview[(pview.len - 5)..], ".m3u8"))
        || (pview.len >= 4 && ingest_eq_ci(pview[(pview.len - 4)..], ".m3u"));
    if is_https || has_m3u {
        return IngestScheme.HttpsOrHls;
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
    var sp: i64 = 0;
    while sp < status_line.len && status_line[sp] != ' ' { sp += 1; }
    guard sp > 0 && sp < status_line.len else { return true, false; }
    let proto = status_line[..sp];
    if ingest_eq_ci(proto, "ICY") {
        out_is_icy = true;
    } else if !ingest_starts_with_ci(proto, "HTTP/") {
        return true, false;
    }
    var rest = ingest_trim_ows(status_line[sp..]);
    var sp2: i64 = 0;
    while sp2 < rest.len && rest[sp2] != ' ' { sp2 += 1; }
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

fn ingest_is_local_host(host: const u8[:]) -> bool {
    if ingest_eq_ci(host, "localhost") || host == "127.0.0.1" || host == "::1" {
        return true;
    }
    if host.len >= 3 && host[..3] == "10." { return true; }
    if host.len >= 4 && host[..4] == "127." { return true; }
    if host.len >= 8 && host[..8] == "192.168." { return true; }
    return false;
}

enum FeederKind {
    None,
    Mmap,
    TcpIcy,
    WingStream,
}

// Top-level deck owners (Goose disallows nested `root struct` fields inside structs).
var g_ds_a:     kometa::DeckSource          = kometa::DeckSource { .. };
var g_ds_b:     kometa::DeckSource          = kometa::DeckSource { .. };
var g_pipe_a:   kometa::AudioStreamPipeline = kometa::AudioStreamPipeline { .. };
var g_pipe_b:   kometa::AudioStreamPipeline = kometa::AudioStreamPipeline { .. };
var g_dec_a:    kometa_codec::AudioDecoder  = kometa_codec::AudioDecoder { .. };
var g_dec_b:    kometa_codec::AudioDecoder  = kometa_codec::AudioDecoder { .. };
var g_sess_a:   wcli::Client                = wcli::Client { .. };
var g_sess_b:   wcli::Client                = wcli::Client { .. };
var g_stream_a: wcli::ResponseStream        = wcli::ResponseStream { .. };
var g_stream_b: wcli::ResponseStream        = wcli::ResponseStream { .. };
var g_sig_a:    wcli::AbortSignal           = wcli::AbortSignal { .. };
var g_sig_b:    wcli::AbortSignal           = wcli::AbortSignal { .. };
var g_hdr_a:    u8[..8192]                  = [];
var g_hdr_b:    u8[..8192]                  = [];

inline fn feeder_ds(id: u8) -> kometa::DeckSource& { return if id == 0 { g_ds_a } else { g_ds_b }; }
inline fn feeder_pipe(id: u8) -> kometa::AudioStreamPipeline& { return if id == 0 { g_pipe_a } else { g_pipe_b }; }
inline fn feeder_dec(id: u8) -> kometa_codec::AudioDecoder& { return if id == 0 { g_dec_a } else { g_dec_b }; }
inline fn feeder_sess(id: u8) -> wcli::Client& { return if id == 0 { g_sess_a } else { g_sess_b }; }
inline fn feeder_stream(id: u8) -> wcli::ResponseStream& { return if id == 0 { g_stream_a } else { g_stream_b }; }
inline fn feeder_sig(id: u8) -> wcli::AbortSignal& { return if id == 0 { g_sig_a } else { g_sig_b }; }
inline fn feeder_hdr(id: u8) -> u8[..8192]& { return if id == 0 { g_hdr_a } else { g_hdr_b }; }

// Unified chunked media feeder supporting MmapFile local seeking and non-blocking HTTP/ICY/HLS.
struct DeckFeeder {
    slot_id:         u8             = 0,
    kind:            FeederKind     = FeederKind.None,
    uri:             u8[512]        = [0; 512],
    uri_len:         u16            = 0,
    allow_local:     bool           = false,
    mf:              core::MmapFile = core::MmapFile { .. },
    sock_fd:         i64            = -1,
    connect_pending: bool           = false,
    hdr_done:        bool           = false,
    req_buf:         u8[1024]       = [0; 1024],
    req_len:         i64            = 0,
    req_off:         i64            = 0,
    redirects:       u8             = 0,
    stream_eof:      bool           = false,
    stream_err:      bool           = false,
    ready:           bool           = false,
    icy_title:       u8[128]        = [0; 128],
    icy_len:         u8             = 0,
}

fn feeder_push_req(dst: u8[:], len: i64&, s: const u8[:]) {
    let n = min(s.len, dst.len - len);
    for i in n { dst[len + i] = s[i]; }
    len += n;
}

fn feeder_close(f: DeckFeeder&) {
    let id = f.slot_id;
    if f.kind == FeederKind.Mmap {
        core::mmap_file_close(f.mf);
    } else if f.kind == FeederKind.TcpIcy {
        if f.sock_fd > 0 { net::tcp_close(f.sock_fd); }
    } else if f.kind == FeederKind.WingStream {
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
    feeder_pipe(id).reset(kometa::StreamPipelineConfig { .. });
    f.icy_len = 0;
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
    feeder_pipe(id).reset();
    return true;
}

fn feeder_open_wing(f: DeckFeeder&, uri: const u8[:], allow_local: bool) -> bool {
    let id = f.slot_id;
    let cfg = wcli::Config {
        timeout_ms:                3000,
        connect_timeout_ms:        1500,
        read_timeout_ms:           40,
        unlimited_response_stream: true,
        allow_loopback_ssrf:       allow_local,
        tls_min_version:           tls::TlsMinVersion.Tls12,
        ..
    };
    let sess .= feeder_sess(id);
    let strm .= feeder_stream(id);
    let sig .= feeder_sig(id);
    sess = wcli::new_client(cfg);
    var req = http::Request { .. };
    guard req.url.try_set(uri) else { return false; }
    sig = wcli::AbortSignal { .. };
    let err = wcli::open_response_stream(sess, req, sig, strm);
    guard http::ok(err) && strm.status_code >= 200 && strm.status_code < 300 else {
        if strm.active { wcli::close_response_stream(sess, strm); }
        return false;
    }
    f.kind = FeederKind.WingStream;
    feeder_pipe(id).reset();
    return true;
}

// Opens a local path (via MmapFile) or HTTP/HTTPS/ICY/HLS URI into `f`.
fn feeder_open_uri(f: DeckFeeder&, uri: const u8[:]) -> bool {
    let id = f.slot_id;
    feeder_close(f);
    let dec .= feeder_dec(id);
    dec.reset();
    dec.downmix_stereo = true;
    guard uri.len > 0 && uri.len <= 512 else { return false; }
    for i in uri.len { f.uri[i] = uri[i]; }
    f.uri_len = uri.len as! u16;

    var host: u8[..128] = [];
    var port: u16       = 0;
    var path: u8[..256] = [];
    let scheme = ingest_split_url(uri, host, port, path);
    f.allow_local = ingest_is_local_host(host[..]);

    if scheme == IngestScheme.LocalFile {
        let mf, ok_m = core::mmap_file_open(uri);
        guard ok_m && mf.size > 0 else { return false; }
        f.mf = mf;
        f.kind = FeederKind.Mmap;
        feeder_ds(id).reset(mf.size as! i64, false);
        return true;
    }
    if scheme == IngestScheme.HttpPlain {
        return feeder_open_tcp_icy(f, host[..], port, path[..], 0);
    }
    return feeder_open_wing(f, uri, f.allow_local);
}

fn feeder_pump_mmap_read(f: DeckFeeder&) -> kometa::DeckSourceStatus {
    let ds .= feeder_ds(f.slot_id);
    let dec .= feeder_dec(f.slot_id);
    var st = if ds.need().required || !ds.ready {
        kometa::DeckSourceStatus.NeedRead
    } else {
        kometa::DeckSourceStatus.Ready
    };
    var tmp:   u8[65536] = [0; 65536];
    var steps: i64       = 0;
    while st == kometa::DeckSourceStatus.NeedRead && steps < 16 {
        steps += 1;
        let req = ds.need();
        guard req.required else { break; }
        let file_sz = f.mf.size as! i64;
        if req.offset < 0 || req.offset >= file_sz {
            st = ds.feed_read(dec, max(0, min(req.offset, file_sz)), tmp[..0]);
            break;
        }
        let max_len = min(min(req.max_bytes, INGEST_MMAP_READ_CAP), file_sz - req.offset);
        guard max_len > 0 else {
            st = ds.feed_read(dec, req.offset, tmp[..0]);
            break;
        }
        let n, ok_r = core::mmap_file_read(f.mf, req.offset as! u64, tmp[..max_len]);
        guard ok_r && n > 0 else {
            f.stream_err = true;
            return kometa::DeckSourceStatus.Error;
        }
        st = ds.feed_read(dec, req.offset, tmp[..n]);
    }
    if st == kometa::DeckSourceStatus.Ready || st == kometa::DeckSourceStatus.PcmFrame {
        f.ready = true;
    }
    return st;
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
    let next_r: u8 = f.redirects + 1;
    if scheme == IngestScheme.HttpsOrHls {
        net::tcp_close(f.sock_fd);
        f.sock_fd = -1;
        return feeder_open_wing(f, loc, f.allow_local);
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
        if cst < 0 { f.stream_err = true; return; }
        f.connect_pending = false;
    }
    if f.req_off < f.req_len {
        let sent = net::tcp_send(f.sock_fd, f.req_buf[f.req_off..f.req_len]);
        if sent > 0 { f.req_off += sent; }
        else if sent < 0 { f.stream_err = true; return; }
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
        if n < 0 { f.stream_err = true; break; }
        if n == 0 {
            f.stream_eof = true;
            pipe.mark_eos();
            break;
        }
        if !f.hdr_done {
            let _ = hdr_buf.try_append(tmp[..n]);
            var hdr_end: i64 = 0;
            var metaint: i64 = 0;
            var is_icy = false;
            var status:  i32     = 0;
            var loc:     u8[256] = [0; 256];
            var loc_len: u16     = 0;
            let done, ok = ingest_parse_http_head(hdr_buf[..], hdr_end, metaint, is_icy, status, loc, loc_len);
            if done {
                guard ok else { f.stream_err = true; break; }
                if status == 301 || status == 302 || status == 303 || status == 307 || status == 308 {
                    if !feeder_handle_tcp_redirect(f, loc[..loc_len]) { f.stream_err = true; }
                    break;
                }
                guard status >= 200 && status < 300 else { f.stream_err = true; break; }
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
    let strm .= feeder_stream(id);
    guard strm.active && !f.stream_eof && !f.stream_err else { return; }
    let pipe .= feeder_pipe(id);
    let avail = min(pipe.available_input(), 8192);
    guard avail > 0 else { return; }
    var tmp: u8[8192] = [0; 8192];
    let n, rst = wcli::read_response_stream_chunk(feeder_sess(id), strm, tmp[..avail], feeder_sig(id));
    if n > 0 {
        let _ = pipe.feed_bytes(tmp[..n]);
    }
    if rst == wcli::ResponseStreamReadStatus.Eof {
        f.stream_eof = true;
        pipe.mark_eos();
    } else if rst == wcli::ResponseStreamReadStatus.Error || rst == wcli::ResponseStreamReadStatus.Aborted {
        f.stream_err = true;
    }
}

// Advances stream/mmap ingest and decodes up to one PCM chunk into `out_pcm`.
fn feeder_decode_step(f: DeckFeeder&, out_pcm: f32[:]) -> kometa_codec::DecodeResult, kometa::DeckSourceStatus {
    let id = f.slot_id;
    let dec .= feeder_dec(id);
    let ds .= feeder_ds(id);
    let pipe .= feeder_pipe(id);

    if f.kind == FeederKind.Mmap {
        let st_p = feeder_pump_mmap_read(f);
        if st_p == kometa::DeckSourceStatus.Error {
            return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream, .. }, st_p;
        }
        if st_p == kometa::DeckSourceStatus.Eos {
            return kometa_codec::DecodeResult { .. }, st_p;
        }
        var res = kometa_codec::DecodeResult { .. };
        var st = st_p;
        for _ in 8 {
            res, st = ds.step(dec, out_pcm);
            if st == kometa::DeckSourceStatus.NeedRead {
                let st2 = feeder_pump_mmap_read(f);
                if st2 == kometa::DeckSourceStatus.Error || st2 == kometa::DeckSourceStatus.Eos {
                    return res, st2;
                }
                continue;
            }
            break;
        }
        if dec.ready { f.ready = true; }
        return res, st;
    }

    if f.kind == FeederKind.TcpIcy {
        feeder_pump_tcp_icy(f);
    } else if f.kind == FeederKind.WingStream {
        feeder_pump_wing(f);
    } else {
        return kometa_codec::DecodeResult { .. }, kometa::DeckSourceStatus.Eos;
    }

    if f.stream_err {
        return kometa_codec::DecodeResult { err: kometa_codec::CodecError.CorruptedBitstream, .. }, kometa::DeckSourceStatus.Error;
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
        return res, kometa::DeckSourceStatus.PcmFrame;
    }
    if f.stream_eof && pipe.buffered_bytes() == 0 {
        return res, kometa::DeckSourceStatus.Eos;
    }
    if !res.err.ok() && res.err != kometa_codec::CodecError.NeedMoreInput {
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

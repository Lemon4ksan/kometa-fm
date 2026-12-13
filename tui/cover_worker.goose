// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Background HTTPS-only, SSRF-hardened, RAM-only album cover art fetcher.
// Zero disk cache; validates `https://` URLs and denies localhost, RFC1918,
// link-local, CGNAT, and obfuscated IPv4/IPv6 hosts before dialing via `wing_client`.
namespace kometa_tui;

import std;
import os;
import kometa_ipc from "../ipc";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";

namespace http = wing_http;
namespace tls = wing_tls;
namespace wcli = wing_client;

const COVER_FETCH_MAX_BYTES: i64 = COVER_IMAGE_MAX_SIZE; // 1 MiB

struct CoverWorkerArgs {
    unused: u8 = 0,
}

struct CoverFetchReqMsg {
    url:     u8[512] = [0; 512],
    url_len: u16     = 0,
}

struct CoverFetchStopMsg {
    stop: bool = true,
}

struct CoverFetchResultMsg {
    url:     u8[512]       = [0; 512],
    url_len: u16           = 0,
    ok:      bool          = false,
    cache:   CoverArtCache = CoverArtCache { .. },
}

fn cover_worker_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for ch, i in a {
        if cover_ascii_lower(ch) != cover_ascii_lower(b[i]) { return false; }
    }
    return true;
}

fn cover_worker_ends_ci(s: const u8[:], suffix: const u8[:]) -> bool {
    guard s.len >= suffix.len else { return false; }
    return cover_worker_eq_ci(s[(s.len - suffix.len)..], suffix);
}

fn cover_worker_parse_u16_dec(s: const u8[:]) -> u16, bool {
    guard s.len > 0 && s.len <= 5 else { return 0, false; }
    var v: i64 = 0;
    for b in s {
        guard b >= '0' && b <= '9' else { return 0, false; }
        v = v * 10 + (b - '0');
        guard v <= 65535 else { return 0, false; }
    }
    return v as! u16, v > 0;
}

fn cover_worker_parse_ipv4_quad(host: const u8[:], out_oct: u8[4]&) -> bool {
    var seg:    i64 = 0;
    var cur:    i64 = 0;
    var digits: i64 = 0;
    for b in host {
        if b == '.' {
            guard digits > 0 && seg < 3 else { return false; }
            out_oct[seg] = cur as! u8;
            seg += 1;
            cur = 0;
            digits = 0;
            continue;
        }
        guard b >= '0' && b <= '9' else { return false; }
        // Reject leading zero octal ambiguity (`0177.0.0.1`).
        if digits == 1 && cur == 0 { return false; }
        cur = cur * 10 + (b - '0');
        guard cur <= 255 else { return false; }
        digits += 1;
    }
    guard seg == 3 && digits > 0 else { return false; }
    out_oct[3] = cur as! u8;
    return true;
}

fn cover_worker_is_numeric_only_or_hex(host: const u8[:]) -> bool {
    guard host.len > 0 else { return true; }
    if cover_starts_with_ci(host, "0x") { return true; }
    var all_hex_or_dot = true;
    var has_dot = false;
    for b in host {
        if b == '.' {
            has_dot = true;
            continue;
        }
        let is_dec = (b >= '0' && b <= '9');
        let is_hex = is_dec || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F');
        if !is_hex {
            all_hex_or_dot = false;
            break;
        }
    }
    if !has_dot && all_hex_or_dot {
        // Reject decimal integer IPv4 (`2130706433`) or bare hex host (`7f000001`).
        var all_dec = true;
        for b in host {
            if b < '0' || b > '9' { all_dec = false; break; }
        }
        if all_dec { return true; }
    }
    if has_dot {
        // Reject shorthand/octal/hex dotted IPv4 forms like `127.1` or `0x7f.0.0.1`.
        var oct: u8[4] = [0; 4];
        var only_oct_chars = true;
        for b in host {
            let ok_c = (b == '.') || (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F') || b == 'x' || b == 'X';
            if !ok_c { only_oct_chars = false; break; }
        }
        if only_oct_chars && !cover_worker_parse_ipv4_quad(host, oct) {
            return true;
        }
    }
    return false;
}

// Returns `true` when `raw_host` points to localhost, loopback, link-local, CGNAT,
// RFC1918 private networks, ULA/link-local IPv6, or numeric IP obfuscations.
fn cover_host_is_local_or_private(raw_host: const u8[:]) -> bool {
    var hl = raw_host.len;
    while hl > 0 && raw_host[hl - 1] == '.' {
        hl -= 1;
    }
    var host = raw_host[..hl];
    if host.len == 0 { return true; }
    if host.len >= 2 && host[0] == '[' && host[host.len - 1] == ']' {
        host = host[1..(host.len - 1)];
    }
    if host.len == 0 { return true; }

    if cover_worker_eq_ci(host, "localhost")
        || cover_worker_ends_ci(host, ".localhost")
        || cover_worker_ends_ci(host, ".local")
        || cover_worker_ends_ci(host, ".internal")
        || host == "::"
        || host == "::1"
    {
        return true;
    }

    // Any colon in host indicates IPv6 literal (`::ffff:...`, `fe80::`, `fc00::`, `fd00::`, `ff00::`, etc.).
    if find(host, ":") >= 0 {
        if cover_starts_with_ci(host, "::ffff:")
            || cover_starts_with_ci(host, "::")
            || cover_starts_with_ci(host, "fc")
            || cover_starts_with_ci(host, "fd")
            || cover_starts_with_ci(host, "fe8")
            || cover_starts_with_ci(host, "fe9")
            || cover_starts_with_ci(host, "fea")
            || cover_starts_with_ci(host, "feb")
            || cover_starts_with_ci(host, "ff")
            || cover_starts_with_ci(host, "0:")
        {
            return true;
        }
        return false;
    }

    var oct: u8[4] = [0; 4];
    if cover_worker_parse_ipv4_quad(host, oct) {
        let a = oct[0] as i64;
        let b = oct[1] as i64;
        if a == 0 || a == 10 || a == 127 || a >= 224 { return true; }
        if a == 169 && b == 254 { return true; }
        if a == 172 && b >= 16 && b <= 31 { return true; }
        if a == 192 && b == 168 { return true; }
        if a == 100 && b >= 64 && b <= 127 { return true; }
        return false;
    }

    return cover_worker_is_numeric_only_or_hex(host);
}

// Validates that `url` is a clean `https://` URL targeting a non-local public host.
//
// Example:
//   cover_url_is_safe_https("https://i.scdn.co/image/abc") -> true
//   cover_url_is_safe_https("http://i.scdn.co/image/abc")  -> false
//   cover_url_is_safe_https("https://127.0.0.1/art.png")   -> false
fn cover_url_is_safe_https(url: const u8[:]) -> bool {
    guard url.len >= 10 && url.len <= COVER_URI_CAP else { return false; }
    guard cover_starts_with_ci(url, "https://") else { return false; }
    for b in url {
        guard b > 32 && b < 127 else { return false; }
    }
    let rest = url[8..];
    var auth_end = rest.len;
    for ch, i in rest {
        if ch == '/' || ch == '?' || ch == '#' {
            auth_end = i;
            break;
        }
    }
    guard auth_end > 0 else { return false; }
    let auth = rest[..auth_end];
    guard find(auth, "@") < 0 else { return false; }

    var host = auth;
    if auth[0] == '[' {
        let rb = find(auth, "]");
        guard rb > 1 else { return false; }
        host = auth[..(rb + 1)];
        if rb + 1 < auth.len {
            guard auth[rb + 1] == ':' else { return false; }
            let _, ok_p = cover_worker_parse_u16_dec(auth[(rb + 2)..]);
            guard ok_p else { return false; }
        }
    } else {
        let col = find(auth, ":");
        if col >= 0 {
            guard col > 0 else { return false; }
            let port_s = auth[(col + 1)..];
            guard find(port_s, ":") < 0 else { return false; }
            let _, ok_p = cover_worker_parse_u16_dec(port_s);
            guard ok_p else { return false; }
            host = auth[..col];
        }
    }
    guard !cover_host_is_local_or_private(host) else { return false; }
    return true;
}

// Fetches compressed cover bytes over HTTPS (`<= 1 MiB`) and decodes strictly in RAM
// into `out_cache` via `cover_set_memory_bytes`. Performs zero disk writes.
fn cover_worker_fetch_https(url: const u8[:], out_cache: CoverArtCache&) -> bool {
    out_cache = CoverArtCache { .. };
    guard cover_url_is_safe_https(url) else { return false; }

    let cfg = wcli::Config {
        timeout_ms:                4000,
        connect_timeout_ms:        2000,
        read_timeout_ms:           1500,
        unlimited_response_stream: false,
        allow_loopback_ssrf:       false,
        tls_min_version:           tls::TlsMinVersion.Tls12,
        ..
    };
    var sess = wcli::new_client(cfg);
    var req = http::Request { .. };
    guard req.url.try_set(url) else { return false; }

    var sig = wcli::AbortSignal { .. };
    var strm = wcli::ResponseStream { .. };
    let err = wcli::open_response_stream(sess, req, sig, strm);
    guard http::ok(err) && strm.status_code == 200 else {
        if strm.active { wcli::close_response_stream(sess, strm); }
        return false;
    }

    var raw_buf: u8[>..]  = [];
    var tmp:     u8[8192] = [0; 8192];
    var too_big = false;
    var read_err = false;
    for _ in 256 {
        let n, rst = wcli::read_response_stream_chunk(sess, strm, tmp[..], sig);
        if n > 0 {
            if raw_buf.len + n > COVER_FETCH_MAX_BYTES {
                too_big = true;
                break;
            }
            raw_buf.append(tmp[..n]);
        }
        if rst == wcli::ResponseStreamReadStatus.Eof { break; }
        if rst == wcli::ResponseStreamReadStatus.Error || rst == wcli::ResponseStreamReadStatus.Aborted {
            read_err = true;
            break;
        }
    }
    wcli::close_response_stream(sess, strm);
    guard !too_big && !read_err && raw_buf.len > 0 else { return false; }
    return cover_set_memory_bytes(out_cache, url, raw_buf[..], COVER_MAX_DIM, COVER_MAX_DIM);
}

fn cover_worker_drain_queues() {
    loop { let _, ok = qpoll<CoverFetchReqMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<CoverFetchStopMsg>(); if !ok { break; } }
    loop { let _, ok = qpoll<CoverFetchResultMsg>(); if !ok { break; } }
}

// Background worker thread processing HTTPS cover fetch requests in RAM only.
thread_fn cover_worker_main(_args: CoverWorkerArgs) {
    qlimit<CoverFetchResultMsg>(4);
    loop {
        let _, stop_req = qpoll<CoverFetchStopMsg>();
        if stop_req { break; }

        var has_req = false;
        var latest = CoverFetchReqMsg { .. };
        loop {
            let req, ok_r = qpoll<CoverFetchReqMsg>();
            if !ok_r { break; }
            latest = req;
            has_req = true;
        }
        if !has_req {
            sleep_ms(20);
            continue;
        }
        let url = kometa_ipc::ipc_text(latest.url[..], latest.url_len);
        var res = CoverFetchResultMsg {
            url:     latest.url,
            url_len: latest.url_len,
            ..
        };
        res.ok = cover_worker_fetch_https(url, res.cache);
        let _ = qput(res);
    }
}

fn cover_worker_start() -> i64 {
    cover_worker_drain_queues();
    return thread_spawn(cover_worker_main, CoverWorkerArgs { .. });
}

fn cover_worker_stop(tid: i64) {
    guard tid != 0 else { return; }
    let _ = qput(CoverFetchStopMsg { stop: true });
    let _ = thread_wait(tid);
    cover_worker_drain_queues();
}

// Enqueues an asynchronous HTTPS cover fetch if `url` is safe and not already requested.
fn cover_worker_request(m: TuiModel&, url: const u8[:]) -> bool {
    guard cover_url_is_safe_https(url) else { return false; }
    let cur_req = kometa_ipc::ipc_text(m.cover_req_url[..], m.cover_req_len);
    if cur_req == url && m.cover_pending { return false; }

    var msg = CoverFetchReqMsg { .. };
    kometa_ipc::ipc_set_text16(msg.url[..], msg.url_len, url);
    guard qput(msg) else { return false; }
    kometa_ipc::ipc_set_text16(m.cover_req_url[..], m.cover_req_len, url);
    m.cover_pending = true;
    return true;
}

// Polls completed cover decodes from the background worker into `cache`. Returns `true` if updated.
fn cover_worker_poll_into(m: TuiModel&, cache: CoverArtCache&) -> bool {
    var updated = false;
    let want_url = kometa_ipc::ipc_text(m.cover_req_url[..], m.cover_req_len);
    loop {
        let res, ok = qpoll<CoverFetchResultMsg>();
        if !ok { break; }
        let res_url = kometa_ipc::ipc_text(res.url[..], res.url_len);
        if want_url.len > 0 && res_url == want_url {
            m.cover_pending = false;
            if res.ok && res.cache.has_pixels {
                cache = res.cache;
                updated = true;
            }
        }
    }
    return updated;
}

// Synchronizes `cache` for the active local or external track before painting Tab 3 / Focus art.
fn cover_sync_for_model(m: TuiModel&, cache: CoverArtCache&) {
    let _ = cover_worker_poll_into(m, cache);
    let s .= m.snap;
    if s.ext_active && s.ext_cover_url_len > 0 {
        let cov_url = kometa_ipc::ipc_text(s.ext_cover_url[..], s.ext_cover_url_len);
        let cached_url = kometa_ipc::ipc_text(cache.uri[..], cache.uri_len);
        if cached_url != cov_url && !m.offline_mode && cover_url_is_safe_https(cov_url) {
            let _ = cover_worker_request(m, cov_url);
        }
        if cached_url == cov_url && cache.has_pixels {
            return;
        }
    }
    let uri = kometa_ipc::ipc_text(s.uri, s.uri_len);
    let _ = tui_cover_ensure_loaded(cache, uri, COVER_MAX_DIM, COVER_MAX_DIM);
}

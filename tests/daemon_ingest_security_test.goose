// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: daemon ingest security tests ok
import std;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
import kometa from "..";
import audio from "github.com/Lemon4ksan/goose-audio@v0.1.0";
import kometa_ipc from "../ipc";
import kometa_daemon from "../daemon";

fn test_split_url_ipv6() {
    var h:  u8[..128] = [];
    var p:  u16       = 0;
    var pa: u8[..256] = [];

    assert(kometa_daemon::ingest_split_url("http://[::1]/live.mp3", h, p, pa) == kometa_daemon::IngestScheme.HttpPlain);
    assert(h[..] == "[::1]" && p == 80 && pa[..] == "/live.mp3");

    assert(kometa_daemon::ingest_split_url("http://[::1]:8080/live.mp3", h, p, pa) == kometa_daemon::IngestScheme.HttpPlain);
    assert(h[..] == "[::1]" && p == 8080 && pa[..] == "/live.mp3");

    assert(kometa_daemon::ingest_split_url("https://[::1]/stream.m3u8?tok=1", h, p, pa) == kometa_daemon::IngestScheme.HlsPlaylist);
    assert(h[..] == "[::1]" && p == 443 && pa[..] == "/stream.m3u8?tok=1");

    assert(kometa_daemon::ingest_split_url("https://[2001:db8::1]:8443", h, p, pa) == kometa_daemon::IngestScheme.HttpsStream);
    assert(h[..] == "[2001:db8::1]" && p == 8443 && pa[..] == "/");

    assert(kometa_daemon::ingest_split_url("http://[::ffff:127.0.0.1]/a", h, p, pa) == kometa_daemon::IngestScheme.HttpPlain);
    assert(h[..] == "[::ffff:127.0.0.1]" && p == 80 && pa[..] == "/a");

    assert(kometa_daemon::ingest_split_url("http://[::ffff:7f00:1]:9000/a", h, p, pa) == kometa_daemon::IngestScheme.HttpPlain);
    assert(h[..] == "[::ffff:7f00:1]" && p == 9000 && pa[..] == "/a");

    // Malformed brackets, unbracketed IPv6, and invalid ports fall back to LocalFile.
    assert(kometa_daemon::ingest_split_url("http://[]/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://[::1/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://[::1]extra/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://[[::1]]/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://[::1]:/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://[::1]:0/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://[::1]:65536/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://::1/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://foo[bar]/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://foo]/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
    assert(kometa_daemon::ingest_split_url("http://:80/a", h, p, pa) == kometa_daemon::IngestScheme.LocalFile);
}

fn test_is_local_host_ipv4_mapped() {
    assert(kometa_daemon::ingest_is_local_host("::ffff:127.0.0.1"));
    assert(kometa_daemon::ingest_is_local_host("[::ffff:127.0.0.1]"));
    assert(kometa_daemon::ingest_is_local_host("::FFFF:127.0.0.1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:7f00:0001"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:7f00:1"));
    assert(kometa_daemon::ingest_is_local_host("[::FFFF:7F00:1]"));
    assert(kometa_daemon::ingest_is_local_host("0:0:0:0:0:ffff:127.0.0.1"));
    assert(kometa_daemon::ingest_is_local_host("0000:0000:0000:0000:0000:FFFF:7F00:0001"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:169.254.169.254"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:a9fe:a9fe"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:10.0.0.1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:0a00:1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:192.168.1.1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:c0a8:101"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:172.16.0.1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:ac10:1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:ac1f:ffff"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:100.64.0.1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:6440:1"));
    assert(kometa_daemon::ingest_is_local_host("::ffff:0.0.0.0"));
    assert(kometa_daemon::ingest_is_local_host("[::1]"));
    assert(kometa_daemon::ingest_is_local_host("0:0:0:0:0:0:0:1"));
    assert(kometa_daemon::ingest_is_local_host("0:0:0:0:0:0:0:0"));

    assert(!kometa_daemon::ingest_is_local_host("::ffff:8.8.8.8"));
    assert(!kometa_daemon::ingest_is_local_host("[::ffff:0808:0808]"));
    assert(!kometa_daemon::ingest_is_local_host("::ffff:ac20:1"));
    assert(!kometa_daemon::ingest_is_local_host("::ffff:6480:1"));
    assert(!kometa_daemon::ingest_is_local_host("::ffff:0:127.0.0.1"));
    assert(!kometa_daemon::ingest_is_local_host("2001:db8::1"));
    assert(!kometa_daemon::ingest_is_local_host(":::1"));
    assert(!kometa_daemon::ingest_is_local_host("1::2::3"));
    assert(!kometa_daemon::ingest_is_local_host("::ffff:127.0.0.1:1"));
    assert(!kometa_daemon::ingest_is_local_host("1:2:3:4:5:6:7::8"));
}

fn test_redirect_policy_and_hop_count() {
    var f = kometa_daemon::DeckFeeder { allow_local: false, redirects: 0, .. };
    assert(!kometa_daemon::feeder_handle_tcp_redirect(f, "https://[::ffff:127.0.0.1]/live.mp3"));
    assert(!kometa_daemon::feeder_handle_tcp_redirect(f, "https://[::ffff:7f00:1]/live.m3u8"));
    assert(!kometa_daemon::feeder_handle_tcp_redirect(f, "http://[::ffff:169.254.169.254]/meta"));
    assert(!kometa_daemon::feeder_handle_tcp_redirect(f, "http://[::1]:8080/live.mp3"));
    assert(!kometa_daemon::feeder_handle_tcp_redirect(f, "/etc/passwd"));

    f.allow_local = true;
    f.redirects = 3;
    assert(!kometa_daemon::feeder_handle_tcp_redirect(f, "https://example.invalid/live.mp3"));

    // Inherited remote policy rejects local targets even on hop 0 of the reopened URI call.
    assert(!kometa_daemon::feeder_open_uri_with_policy(f, "https://127.0.0.1:1/live.mp3", false, 1, true, false));
    assert(!f.allow_local && f.redirects == 1);
    assert(f.last_err[..f.last_err_len] == "SSRF blocked local redirect");

    assert(!kometa_daemon::feeder_open_uri_with_policy(f, "https://[::ffff:7f00:0001]:1/live.m3u8", false, 2, true, false));
    assert(!f.allow_local && f.redirects == 2);
    assert(f.last_err[..f.last_err_len] == "SSRF blocked local redirect");

    assert(!kometa_daemon::feeder_open_uri_with_policy(f, "http://[::1]:1/live.mp3", false, 3, true, false));
    assert(!f.allow_local && f.redirects == 3);
    assert(f.last_err[..f.last_err_len] == "SSRF blocked local redirect");

    // Inherited redirect count stops hops past the limit of 3.
    assert(!kometa_daemon::feeder_open_uri_with_policy(f, "https://example.invalid/live.m3u8", false, 4, true, false));
    assert(f.last_err[..f.last_err_len] == "Too many redirects");
}

fn main() {
    test_split_url_ipv6();
    test_is_local_host_ipv4_mapped();
    test_redirect_policy_and_hop_count();
    print("daemon ingest security tests ok\n");
}

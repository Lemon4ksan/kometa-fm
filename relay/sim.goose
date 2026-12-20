// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Deterministic seeded Stream Harness exercising disconnects, track switches, clock skew,
// malformed HLS/M3U8/ICY inputs, and SSRF/redirect-loop fences.
namespace kometa_relay;

// SplitMix64 PRNG state for reproducible simulation traces.
struct RelayRng {
    state: u64 = 0,
}

fn rng_next(r: RelayRng&) -> u64 {
    r.state += 0x9E37_79B9_7F4A_7C15;
    var z = r.state;
    z = (z ^ (z >> 30)) * 0xBF58_476D_1CE4_E5B9;
    z = (z ^ (z >> 27)) * 0x94D0_49BB_1331_11EB;
    return z ^ (z >> 31);
}

struct TraceHash {
    val: u64 = 0xCBF2_9CE4_8422_2325,
}

fn hash_u64(h: TraceHash&, v: u64) {
    h.val ^= v;
    h.val *= 0x0000_0100_0000_01B3;
}

fn security_reason_code(r: SecurityReason) -> u64 {
    return match r {
        None => 0,
        LocalHostBlocked => 1,
        PrivateIpBlocked => 2,
        RedirectLoop => 3,
        RedirectLimit => 4,
        InvalidScheme => 5,
        InvalidUri => 6,
    };
}

fn wait_reason_code(r: WaitReason) -> u64 {
    return match r {
        ReconnectBackoff => 0,
        HlsReload => 1,
    };
}

fn fail_reason_code(r: FailReason) -> u64 {
    return match r {
        None => 0,
        InvalidDeck => 1,
        RetriesExhausted => 2,
        RedirectDenied => 3,
        BadPlaylist => 4,
        BadHeader => 5,
        BadMetaint => 6,
    };
}

fn hash_effects(h_out: u64&, fx: const RelayEffect[:], n: i64) {
    var h = TraceHash { val: h_out };
    for i in n {
        match fx[i] {
            ConnectHttp c => {
                hash_u64(h, 1);
                hash_u64(h, c.deck);
                hash_u64(h, c.attempt);
                hash_u64(h, c.uri.len);
            },
            BlockRedirect b => {
                hash_u64(h, 2);
                hash_u64(h, b.deck);
                hash_u64(h, security_reason_code(b.reason));
            },
            WaitUntil w => {
                hash_u64(h, 3);
                hash_u64(h, w.deck);
                hash_u64(h, w.wake_ns);
                hash_u64(h, wait_reason_code(w.reason));
            },
            FetchSegment s => {
                hash_u64(h, 4);
                hash_u64(h, s.deck);
                hash_u64(h, s.media_seq);
            },
            EmitAudioSpan a => {
                hash_u64(h, 5);
                hash_u64(h, a.deck);
                hash_u64(h, a.span.len);
            },
            EmitTrackTitle t => {
                hash_u64(h, 6);
                hash_u64(h, t.deck);
                hash_u64(h, t.title.len);
            },
            PreopenNext p => {
                hash_u64(h, 7);
                hash_u64(h, p.next_deck);
                hash_u64(h, p.lead_ms);
            },
            SwapDecks sw => {
                hash_u64(h, 8);
                hash_u64(h, sw.from_deck);
                hash_u64(h, sw.to_deck);
            },
            PushSmtcTimeline tl => {
                hash_u64(h, 9);
                hash_u64(h, tl.pos_ms);
                hash_u64(h, tl.dur_ms);
            },
            FailDeck f => {
                hash_u64(h, 10);
                hash_u64(h, f.deck);
                hash_u64(h, fail_reason_code(f.reason));
            },
        }
    }
    h_out = h.val;
}

// Summary returned by `relay_run_sim`.
struct RelaySimResult {
    ok:              bool = true,
    fail_code:       u32  = 0,
    steps_run:       i64  = 0,
    trace_hash:      u64  = 0,
    ssrf_blocks:     u32  = 0,
    loop_blocks:     u32  = 0,
    seq_dispatched:  u32  = 0,
    smtc_pushes:     u32  = 0,
    reconnect_fails: u32  = 0,
}

fn sim_fail(res: RelaySimResult&, code: u32) {
    if res.ok {
        res.ok = false;
        res.fail_code = code;
    }
}

fn sim_copy_lit(dst: u8[:], lit: const u8[:]) -> ByteSpan {
    let n = min(dst.len, lit.len);
    for i in n {
        dst[i] = lit[i];
    }
    return ByteSpan { off: 0, len: n as! u32 };
}

struct SimClock {
    ns: u64 = 10_000_000_000,
}

fn sim_backoff_step(
    st:          RelayState&,
    clk:         SimClock&,
    buf:         const u8[:],
    fx:          RelayEffect[:],
    res:         RelaySimResult&,
    expected_ms: u64,
) {
    var n = step(st, RelayInput.Disconnect { deck: 0, code: -1, now_ns: clk.ns }, buf, fx);
    hash_effects(res.trace_hash, fx, n);
    res.steps_run += 1;
    if n != 1 { sim_fail(res, 1); }
    match fx[0] {
        WaitUntil w => {
            if w.wake_ns != clk.ns + expected_ms * 1_000_000 {
                sim_fail(res, 1);
            }
            clk.ns = w.wake_ns;
        },
        _ => { sim_fail(res, 1); },
    }
    n = step(st, RelayInput.Tick { now_ns: clk.ns }, buf, fx);
    hash_effects(res.trace_hash, fx, n);
    res.steps_run += 1;
}

fn sim_clock_step(
    st:           RelayState&,
    rng:          RelayRng&,
    clk:          SimClock&,
    buf:          const u8[:],
    fx:           RelayEffect[:],
    res:          RelaySimResult&,
    preopen_seen: bool&,
    iter:         i64,
) {
    let r = rng_next(rng);
    let fed:    u64 = 48_000 * ((iter as u64) % 6) + (r % 24_000);
    let queued: u64 = if (r & 3) == 0 { fed + 96_000 } else { r % 48_000 };
    if (r & 7) == 0 && clk.ns > 5_000_000_000 {
        clk.ns -= 2_000_000_000;
    } else if (r & 15) == 1 {
        clk.ns += 60_000_000_000;
    } else {
        clk.ns += 250_000_000 + (r % 1_200_000_000);
    }
    let n = step(st, RelayInput.ClockSample { deck: 0, fed_frames: fed, queued_frames: queued, sample_rate: 48_000, now_ns: clk.ns }, buf, fx);
    hash_effects(res.trace_hash, fx, n);
    res.steps_run += 1;
    for i in n {
        match fx[i] {
            PushSmtcTimeline _ => {
                let u = relay_to_smtc_timeline(fx[i]);
                if !u.valid || (u.dur_ms > 0 && u.pos_ms > u.dur_ms) { sim_fail(res, 7); }
                res.smtc_pushes += 1;
            },
            PreopenNext _ => { preopen_seen = true; },
            _ => {},
        }
    }
}

// Runs the deterministic fault suite for `seed` and verifies every relay invariant.
// Fail codes: 1=backoff, 2=ssrf, 3=redirect-loop/hop, 4=hls-seq, 5=bad-playlist,
// 6=icy-metaint/split, 7=clock-underflow/skew, 8=switch/preopen, 9=utf8-clamp.
fn relay_run_sim(seed: u64) -> RelaySimResult {
    var rng = RelayRng { state: seed };
    var res = RelaySimResult { trace_hash: 0xCBF2_9CE4_8422_2325, .. };
    var st = RelayState { .. };
    var buf:      u8[2048]        = [0; 2048];
    var meta_out: u8[4080]        = [0; 4080];
    var fx:       RelayEffect[16] = [RelayEffect.SwapDecks { from_deck: 0, to_deck: 0 }; 16];

    let pub_uri = sim_copy_lit(buf[..], "https://stream.example.org/live.mp3");
    var clk = SimClock { .. };

    // 1. Disconnect backoff schedule: 500, 1000, 2000, 4000, 8000 ms then RetriesExhausted.
    var n = step(st, RelayInput.TuneUri { deck: 0, uri: pub_uri, kind: StreamKind.IcyRadio, allow_local: false, now_ns: clk.ns }, buf[..], fx[..]);
    hash_effects(res.trace_hash, fx[..], n);
    res.steps_run += 1;

    let expected_ms: u64[5] = [500, 1000, 2000, 4000, 8000];
    for attempt in 0..5 {
        sim_backoff_step(st, clk, buf[..], fx[..], res, expected_ms[attempt]);
    }
    n = step(st, RelayInput.Disconnect { deck: 0, code: -1, now_ns: clk.ns }, buf[..], fx[..]);
    hash_effects(res.trace_hash, fx[..], n);
    res.steps_run += 1;
    match fx[0] {
        FailDeck f => {
            if f.reason != FailReason.RetriesExhausted { sim_fail(res, 1); }
            res.reconnect_fails += 1;
        },
        _ => { sim_fail(res, 1); },
    }
    if st.decks[0].reconnect_attempts > RELAY_MAX_RECONNECTS { sim_fail(res, 1); }

    // 2. SSRF redirect fence: loopback, link-local metadata, private RFC1918, IPv4-mapped IPv6.
    let bad_targets: const u8[:][4] = [
        "http://127.0.0.1/secret",
        "http://169.254.169.254/latest/meta-data/",
        "http://10.0.0.1/internal",
        "http://[::ffff:127.0.0.1]/admin",
    ];
    for t_idx in 4 {
        let sp = sim_copy_lit(buf[..], "https://public.example.org/radio");
        n = step(st, RelayInput.TuneUri { deck: 0, uri: sp, kind: StreamKind.DirectAudio, allow_local: false, now_ns: clk.ns }, buf[..], fx[..]);
        let red_sp = sim_copy_lit(buf[..], bad_targets[t_idx]);
        n = step(st, RelayInput.HttpResponse { deck: 0, status: 302, location: red_sp, metaint: 0, content_type: ByteSpan { .. }, now_ns: clk.ns }, buf[..], fx[..]);
        hash_effects(res.trace_hash, fx[..], n);
        res.steps_run += 1;
        var saw_block = false;
        for i in n {
            match fx[i] {
                ConnectHttp _ => { sim_fail(res, 2); },
                BlockRedirect _ => { saw_block = true; res.ssrf_blocks += 1; },
                _ => {},
            }
        }
        if !saw_block { sim_fail(res, 2); }
    }

    // 3. Redirect loop & 8-hop cap.
    let loop_a = sim_copy_lit(buf[..], "https://a.example.org/s");
    n = step(st, RelayInput.TuneUri { deck: 1, uri: loop_a, kind: StreamKind.DirectAudio, allow_local: false, now_ns: clk.ns }, buf[..], fx[..]);
    n = step(st, RelayInput.HttpResponse { deck: 1, status: 302, location: loop_a, metaint: 0, content_type: ByteSpan { .. }, now_ns: clk.ns }, buf[..], fx[..]);
    hash_effects(res.trace_hash, fx[..], n);
    res.steps_run += 1;
    match fx[0] {
        BlockRedirect b => {
            if b.reason != SecurityReason.RedirectLoop { sim_fail(res, 3); }
            res.loop_blocks += 1;
        },
        _ => { sim_fail(res, 3); },
    }
    if st.decks[1].redirect_hops > RELAY_MAX_REDIRECT_HOPS { sim_fail(res, 3); }

    let hop_base: const u8[:][9] = [
        "https://h0.example.org/",
        "https://h1.example.org/",
        "https://h2.example.org/",
        "https://h3.example.org/",
        "https://h4.example.org/",
        "https://h5.example.org/",
        "https://h6.example.org/",
        "https://h7.example.org/",
        "https://h8.example.org/",
    ];
    let h0 = sim_copy_lit(buf[..], hop_base[0]);
    n = step(st, RelayInput.TuneUri { deck: 1, uri: h0, kind: StreamKind.DirectAudio, allow_local: false, now_ns: clk.ns }, buf[..], fx[..]);
    for hi in 1..9 {
        let hsp = sim_copy_lit(buf[..], hop_base[hi]);
        n = step(st, RelayInput.HttpResponse { deck: 1, status: 307, location: hsp, metaint: 0, content_type: ByteSpan { .. }, now_ns: clk.ns }, buf[..], fx[..]);
        hash_effects(res.trace_hash, fx[..], n);
        res.steps_run += 1;
    }
    let h9 = sim_copy_lit(buf[..], "https://h9.example.org/");
    n = step(st, RelayInput.HttpResponse { deck: 1, status: 307, location: h9, metaint: 0, content_type: ByteSpan { .. }, now_ns: clk.ns }, buf[..], fx[..]);
    match fx[0] {
        BlockRedirect b => {
            if b.reason != SecurityReason.RedirectLimit { sim_fail(res, 3); }
            res.loop_blocks += 1;
        },
        _ => { sim_fail(res, 3); },
    }

    // 4. HLS Sequence Anchor across live reload + broken playlists.
    let p_uri = sim_copy_lit(buf[..], "https://cdn.example.org/live.m3u8");
    n = step(st, RelayInput.TuneUri { deck: 0, uri: p_uri, kind: StreamKind.HlsLive, allow_local: false, now_ns: clk.ns }, buf[..], fx[..]);
    let pl1 = sim_copy_lit(buf[..], "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:10\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:4.0,\nseg10.m4s\n#EXTINF:4.0,\nseg11.m4s\n");
    n = relay_dispatch_m3u8_playlist(st, 0, pl1, clk.ns, buf[..], fx[..]);
    hash_effects(res.trace_hash, fx[..], n);
    res.steps_run += 1;
    var seg_hits: u32 = 0;
    for i in n {
        match fx[i] {
            FetchSegment _ => { seg_hits += 1; res.seq_dispatched += 1; },
            _ => {},
        }
    }
    if seg_hits != 2 || st.decks[0].last_dispatched_seq != 11 { sim_fail(res, 4); }

    // Overlapping reload (seq 10, 11 duplicated, 12 new) must dispatch only seq 12.
    let pl2 = sim_copy_lit(buf[..], "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:10\n#EXTINF:4.0,\nseg10.m4s\n#EXTINF:4.0,\nseg11.m4s\n#EXTINF:4.0,\nseg12.m4s\n");
    n = relay_dispatch_m3u8_playlist(st, 0, pl2, clk.ns + 2_000_000_000, buf[..], fx[..]);
    hash_effects(res.trace_hash, fx[..], n);
    var seg_hits2: u32 = 0;
    for i in n {
        match fx[i] {
            FetchSegment s => {
                if s.media_seq != 12 { sim_fail(res, 4); }
                seg_hits2 += 1;
                res.seq_dispatched += 1;
            },
            _ => {},
        }
    }
    if seg_hits2 != 1 { sim_fail(res, 4); }

    // Broken playlists must emit FailDeck(BadPlaylist).
    let bad_pls: const u8[:][4] = [
        "NOT-A-PLAYLIST\n",
        "#EXTM3U\n#EXT-X-TARGETDURATION:0\n#EXTINF:2.0,\na.ts\n",
        "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MAP:BYTERANGE=\"100@0\"\n",
        "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\n",
    ];
    for bi in 4 {
        let bsp = sim_copy_lit(buf[..], bad_pls[bi]);
        n = relay_dispatch_m3u8_playlist(st, 1, bsp, clk.ns, buf[..], fx[..]);
        hash_effects(res.trace_hash, fx[..], n);
        var failed = false;
        for i in n {
            match fx[i] {
                FailDeck f => {
                    if f.reason == FailReason.BadPlaylist { failed = true; }
                },
                _ => {},
            }
        }
        if !failed { sim_fail(res, 5); }
    }

    // 5. ICY metaint guard + 1-byte split chunks across metadata boundary.
    n = step(st, RelayInput.TuneUri { deck: 0, uri: pub_uri, kind: StreamKind.IcyRadio, allow_local: false, now_ns: clk.ns }, buf[..], fx[..]);
    n = step(st, RelayInput.HttpResponse { deck: 0, status: 200, location: ByteSpan { .. }, metaint: RELAY_MAX_ICY_METAINT + 1, content_type: ByteSpan { .. }, now_ns: clk.ns }, buf[..], fx[..]);
    match fx[0] {
        FailDeck f => { if f.reason != FailReason.BadMetaint { sim_fail(res, 6); } },
        _ => { sim_fail(res, 6); },
    }

    var icy_ad = RelayIcyAdapter { .. };
    if !relay_icy_open(icy_ad, st.decks[0], 4) { sim_fail(res, 6); }
    let icy_wire = "ABCD\x02StreamTitle='A-B';\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00WXYZ";
    let wlen = icy_wire.len;
    for i in wlen { buf[i] = icy_wire[i]; }
    var audio_bytes: i64 = 0;
    var title_seen = false;
    for i in wlen {
        let one = ByteSpan { off: i as! u32, len: 1 };
        n = relay_icy_feed(st, icy_ad, 0, one, buf[..], meta_out[..], fx[..]);
        hash_effects(res.trace_hash, fx[..], n);
        for k in n {
            match fx[k] {
                EmitAudioSpan a => { audio_bytes += a.span.len; },
                EmitTrackTitle t => {
                    if t.title.len == 3 { title_seen = true; }
                },
                _ => {},
            }
        }
    }
    if audio_bytes != 8 || !title_seen { sim_fail(res, 6); }

    // 6. Seeded clock skew / underflow / NTP leap / SMTC throttle + preopen + track switch.
    st.decks[0].duration_ms = 5_000;
    st.decks[0].preopen_fired = false;
    st.smtc_initialized = false;
    var preopen_seen = false;
    for iter in 0..32 {
        sim_clock_step(st, rng, clk, buf[..], fx[..], res, preopen_seen, iter);
    }
    // Explicit near-end clock sample must fire preopen once.
    n = step(st, RelayInput.ClockSample { deck: 0, fed_frames: 48_000 * 5 - 4_800 * 2, queued_frames: 0, sample_rate: 48_000, now_ns: clk.ns + 2_000_000_000 }, buf[..], fx[..]);
    for i in n {
        match fx[i] {
            PreopenNext _ => { preopen_seen = true; },
            _ => {},
        }
    }
    if !preopen_seen { sim_fail(res, 8); }

    n = step(st, RelayInput.TrackSwitch { from_deck: 0, to_deck: 1, crossfade_ms: 500, now_ns: clk.ns }, buf[..], fx[..]);
    hash_effects(res.trace_hash, fx[..], n);
    if st.active_deck != 1 { sim_fail(res, 8); }

    // 7. UTF-8 lead-byte clamp check (3-byte char at boundary must not leave dangling lead byte).
    let utf8_s = "a\xE2\x82\xACb"; // "a€b" -> 5 bytes
    let cl = relay_utf8_clamp(utf8_s, 3);
    if cl.len != 1 { sim_fail(res, 9); }

    return res;
}

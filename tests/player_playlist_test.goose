// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: player playlist tests ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

fn bytes_eq(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len {
        return false;
    }
    for i in a.len {
        if a[i] != b[i] {
            return false;
        }
    }
    return true;
}

fn test_queue_and_repeat_modes() {
    var q = kometa::PlaylistQueue { .. };
    let empty_item, empty_ok = q.current();
    assert(!empty_ok);
    let _, next_empty = q.advance_next(true);
    assert(!next_empty);
    let _, prev_empty = q.advance_prev();
    assert(!prev_empty);

    assert(q.add("C:/Music/01.flac", "Track One", 185000));
    assert(q.add("https://stream.example.com/live.aac", "Live Radio", 0));
    assert(q.add("icy://legacy.fm:8000/stream", "Legacy ICY", 0));
    assert(q.len == 3);
    assert(q.cursor == 0);

    let it0, ok0 = q.current();
    assert(ok0);
    assert(bytes_eq(it0.uri_slice(), "C:/Music/01.flac"));
    assert(bytes_eq(it0.title_slice(), "Track One"));
    assert(it0.duration_ms == 185000);
    assert(!it0.is_stream);

    // RepeatMode.Off forward & end boundary
    q.set_repeat(kometa::RepeatMode.Off);
    let it1, ok1 = q.advance_next(true);
    assert(ok1 && it1.is_stream && bytes_eq(it1.title_slice(), "Live Radio"));
    let it2, ok2 = q.advance_next(true);
    assert(ok2 && it2.is_stream && bytes_eq(it2.title_slice(), "Legacy ICY"));
    let _, ok_end = q.advance_next(true);
    assert(!ok_end);
    assert(q.cursor == 2);

    // Manual/auto prev
    let prev1, pok1 = q.advance_prev();
    assert(pok1 && bytes_eq(prev1.title_slice(), "Live Radio"));
    let prev0, pok0 = q.advance_prev();
    assert(pok0 && bytes_eq(prev0.title_slice(), "Track One"));
    let _, pok_start = q.advance_prev();
    assert(!pok_start);

    // RepeatMode.One: auto-advance repeats current, manual advance moves forward
    assert(q.select(1));
    q.set_repeat(kometa::RepeatMode.One);
    let auto_rep, aok = q.advance_next(true);
    assert(aok && q.cursor == 1 && bytes_eq(auto_rep.title_slice(), "Live Radio"));
    let manual_nxt, mok = q.advance_next(false);
    assert(mok && q.cursor == 2 && bytes_eq(manual_nxt.title_slice(), "Legacy ICY"));

    // RepeatMode.All wraps both ways
    q.set_repeat(kometa::RepeatMode.All);
    let wrap_fwd, wfok = q.advance_next(true);
    assert(wfok && q.cursor == 0 && bytes_eq(wrap_fwd.title_slice(), "Track One"));
    let wrap_back, wbok = q.advance_prev();
    assert(wbok && q.cursor == 2 && bytes_eq(wrap_back.title_slice(), "Legacy ICY"));

    // Move & remove while keeping active item consistent
    assert(q.select(0)); // active is Track One (item 0)
    assert(q.move(2, 0)); // order: [2, 0, 1], cursor moves to 1 (still Track One)
    let after_move, amok = q.current();
    assert(amok && bytes_eq(after_move.title_slice(), "Track One"));
    assert(q.cursor == 1);

    assert(q.remove_at(0)); // remove Track One (physical item 0)
    assert(q.len == 2);
    let after_rm, armok = q.current();
    assert(armok);
    assert(bytes_eq(after_rm.title_slice(), "Live Radio") || bytes_eq(after_rm.title_slice(), "Legacy ICY"));
}

fn test_deterministic_shuffle() {
    var q = kometa::PlaylistQueue { .. };
    assert(q.add("t0.mp3", "T0", 1000));
    assert(q.add("t1.mp3", "T1", 2000));
    assert(q.add("t2.mp3", "T2", 3000));
    assert(q.add("t3.mp3", "T3", 4000));
    assert(q.add("t4.mp3", "T4", 5000));
    assert(q.add("t5.mp3", "T5", 6000));

    assert(q.select(3)); // T3 active
    q.set_shuffle(true, 0x123456789ABCDEF0);
    assert(q.shuffle);
    assert(q.cursor == 0);
    let cur, ok = q.current();
    assert(ok && bytes_eq(cur.title_slice(), "T3"));

    // Verify valid permutation 0..5 and identical determinism on second queue
    var seen: bool[6] = [false; 6];
    for i in q.len {
        let idx = q.order[i];
        assert(idx >= 0 && idx < 6);
        assert(!seen[idx]);
        seen[idx] = true;
    }

    var q2 = kometa::PlaylistQueue { .. };
    assert(q2.add("t0.mp3", "T0", 1000));
    assert(q2.add("t1.mp3", "T1", 2000));
    assert(q2.add("t2.mp3", "T2", 3000));
    assert(q2.add("t3.mp3", "T3", 4000));
    assert(q2.add("t4.mp3", "T4", 5000));
    assert(q2.add("t5.mp3", "T5", 6000));
    assert(q2.select(3));
    q2.set_shuffle(true, 0x123456789ABCDEF0);
    for i in q.len {
        assert(q.order[i] == q2.order[i]);
    }

    // Move cursor and unshuffle: linear order restored while preserving active track
    assert(q.select(2));
    let expected_item = q.order[2];
    let shuffled_it, sok = q.current();
    assert(sok);
    q.set_shuffle(false, 0);
    assert(!q.shuffle);
    assert(q.cursor == expected_item);
    let unshuffled_it, uok = q.current();
    assert(uok && bytes_eq(unshuffled_it.title_slice(), shuffled_it.title_slice()));
}

fn test_m3u_parse_and_roundtrip() {
    let raw_m3u = "\xEF\xBB\xBF#EXTM3U\r\n# comment line\r\n#EXTINF:215,Kino - Spokoynaya Noch\r\nalbums\\kino.flac\r\n\r\n#EXTINF:-1,STVOL.FM\nhttps://radio.example/live.mp3\nplain_local.wav\n";

    var q = kometa::PlaylistQueue { .. };
    let count, pok = kometa::playlist_parse_m3u(raw_m3u, "D:\\Music\\", q);
    assert(pok);
    assert(count == 3);
    assert(q.len == 3);

    assert(bytes_eq(q.items[0].uri_slice(), "D:/Music/albums/kino.flac"));
    assert(bytes_eq(q.items[0].title_slice(), "Kino - Spokoynaya Noch"));
    assert(q.items[0].duration_ms == 215000);
    assert(!q.items[0].is_stream);

    assert(bytes_eq(q.items[1].uri_slice(), "https://radio.example/live.mp3"));
    assert(bytes_eq(q.items[1].title_slice(), "STVOL.FM"));
    assert(q.items[1].duration_ms == 0);
    assert(q.items[1].is_stream);

    assert(bytes_eq(q.items[2].uri_slice(), "D:/Music/plain_local.wav"));
    assert(q.items[2].duration_ms == 0);
    assert(!q.items[2].is_stream);

    // Format overflow rollback check
    var tiny: u8[..12] = [65, 66];
    assert(!kometa::playlist_format_m3u(q, tiny));
    assert(tiny.len == 2);

    // Full roundtrip
    var out: u8[..2048] = [];
    assert(kometa::playlist_format_m3u(q, out));

    var q_rt = kometa::PlaylistQueue { .. };
    let rt_count, rt_ok = kometa::playlist_parse_m3u(out[..], "", q_rt);
    assert(rt_ok);
    assert(rt_count == 3);
    for i in 3 {
        assert(bytes_eq(q_rt.items[i].uri_slice(), q.items[i].uri_slice()));
        assert(bytes_eq(q_rt.items[i].title_slice(), q.items[i].title_slice()));
        assert(q_rt.items[i].duration_ms == q.items[i].duration_ms);
        assert(q_rt.items[i].is_stream == q.items[i].is_stream);
    }

    // POSIX filename containing colon is relative, not treated as Windows drive root
    var q_rel = kometa::PlaylistQueue { .. };
    let rel_n, rel_ok = kometa::playlist_parse_m3u("a:b.mp3\n", "/music", q_rel);
    assert(rel_ok && rel_n == 1 && bytes_eq(q_rel.items[0].uri_slice(), "/music/a:b.mp3"));

    // Parse overflow rolls back partially added items cleanly
    var long_m3u: u8[..512] = [];
    long_m3u.append("ok1.mp3\n");
    for _ in 260 { long_m3u.push('a'); }
    long_m3u.append(".mp3\n");
    let fail_n, fail_ok = kometa::playlist_parse_m3u(long_m3u[..], "", q_rel);
    assert(!fail_ok && fail_n == 0);
    assert(q_rel.len == 1);

    // UTF-8 multi-byte title clamping never splits inside a 2-byte UTF-8 sequence
    var utf_title: u8[..130] = [];
    for _ in 63 { utf_title.push(0xD0); utf_title.push(0xAF); } // 126 bytes
    utf_title.push('x'); // 127 bytes
    utf_title.push(0xD0); utf_title.push(0xAF); // 129 bytes -> must clamp cleanly to 127 bytes!
    assert(q_rel.add("ok2.mp3", utf_title[..], 1000));
    assert(q_rel.items[1].title.len == 127);
    assert(q_rel.remove_order_at(0));
    assert(q_rel.len == 1 && bytes_eq(q_rel.items[0].uri_slice(), "ok2.mp3"));
}

fn test_extinf_short_and_malformed() {
    let d0, t0 = kometa::playlist_parse_extinf("");
    assert(d0 == 0 && t0.len == 0);
    let d1, t1 = kometa::playlist_parse_extinf("#EXT");
    assert(d1 == 0 && t1.len == 0);
    let d2, t2 = kometa::playlist_parse_extinf("#EXTINF");
    assert(d2 == 0 && t2.len == 0);
    let d3, t3 = kometa::playlist_parse_extinf("#EXTINF:");
    assert(d3 == 0 && t3.len == 0);
    let d4, t4 = kometa::playlist_parse_extinf("not_extinf_at_all");
    assert(d4 == 0 && t4.len == 0);
    let d5, t5 = kometa::playlist_parse_extinf("#extinf:12,Song");
    assert(d5 == 12000 && bytes_eq(t5, "Song"));
}

fn main() {
    test_queue_and_repeat_modes();
    test_deterministic_shuffle();
    test_m3u_parse_and_roundtrip();
    test_extinf_short_and_malformed();
    print("player playlist tests ok\n");
}

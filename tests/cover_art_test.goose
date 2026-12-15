// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: cover art tests ok
import std;
import os;
import loon from "nicodes/loon@v0.7.1";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_ipc from "../ipc";
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import gosling from "github.com/anser-web/gosling@v0.1.0";
import kometa_tui from "../tui";

fn push_be16<B>(out: B&, v: u16) {
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_be32<B>(out: B&, v: u32) {
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_le16<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
}

fn crc32_ieee(buf: const u8[:]) -> u32 {
    var c: u32 = 0xFFFFFFFF;
    for b in buf {
        c ^= b;
        for _ in 8 {
            c = if (c & 1) != 0 { (c >> 1) ^ 0xEDB88320 } else { c >> 1 };
        }
    }
    return c ^ 0xFFFFFFFF;
}

fn adler32_calc(buf: const u8[:]) -> u32 {
    var s1: u32 = 1;
    var s2: u32 = 0;
    for b in buf {
        s1 = (s1 + b) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    return (s2 << 16) | s1;
}

fn append_png_chunk<B>(dst: B&, tag: const u8[:], payload: const u8[:]) {
    push_be32(dst, payload.len as! u32);
    let crc_start = dst.len;
    dst.append(tag);
    if payload.len > 0 {
        dst.append(payload);
    }
    let crc = crc32_ieee(dst[crc_start..]);
    push_be32(dst, crc);
}

fn make_solid_png_rgba<B>(w: i32, h: i32, r: u8, g: u8, b: u8, a: u8, out: B&) {
    out.clear();
    let sig: u8[8] = [137, 80, 78, 71, 13, 10, 26, 10];
    out.append(sig[..]);

    var ihdr: u8[..16] = [];
    push_be32(ihdr, w as! u32);
    push_be32(ihdr, h as! u32);
    ihdr.push(8); // bit depth
    ihdr.push(6); // RGBA
    ihdr.push(0);
    ihdr.push(0);
    ihdr.push(0);
    append_png_chunk(out, "IHDR", ihdr[..]);

    var raw: u8[>..] = [];
    for _ in h {
        raw.push(0); // filter None
        for _ in w {
            raw.push(r);
            raw.push(g);
            raw.push(b);
            raw.push(a);
        }
    }

    var zbuf: u8[>..] = [];
    zbuf.push(0x78);
    zbuf.push(0x01);
    zbuf.push(0x01); // final stored zlib block (raw.len < 65535)
    push_le16(zbuf, raw.len as! u16);
    push_le16(zbuf, (~(raw.len as! u32) & 0xFFFF) as! u16);
    zbuf.append(raw[..]);
    push_be32(zbuf, adler32_calc(raw[..]));

    append_png_chunk(out, "IDAT", zbuf[..]);
    append_png_chunk(out, "IEND", "");
}

fn append_id3v23_frame<B>(body: B&, id: const u8[:], payload: const u8[:]) {
    body.append(id);
    push_be32(body, payload.len as! u32);
    push_be16(body, 0);
    body.append(payload);
}

fn build_mp3_with_id3_png<B>(title: const u8[:], artist: const u8[:], album: const u8[:], png: const u8[:], out: B&) {
    out.clear();
    var body: u8[>..] = [];

    var f_tit: u8[>..] = [];
    f_tit.push(3); // UTF-8
    f_tit.append(title);
    append_id3v23_frame(body, "TIT2", f_tit[..]);

    var f_art: u8[>..] = [];
    f_art.push(3);
    f_art.append(artist);
    append_id3v23_frame(body, "TPE1", f_art[..]);

    var f_alb: u8[>..] = [];
    f_alb.push(3);
    f_alb.append(album);
    append_id3v23_frame(body, "TALB", f_alb[..]);

    var apic: u8[>..] = [];
    apic.push(0); // ISO-8859-1 MIME
    apic.append("image/png");
    apic.push(0);
    apic.push(3); // Front cover
    apic.push(0); // Empty description
    apic.append(png);
    append_id3v23_frame(body, "APIC", apic[..]);

    let enc_sz, ok = kometa::id3v2_encode_synchsafe(body.len as! u32);
    assert(ok);
    out.append("ID3");
    out.push(3);
    out.push(0);
    out.push(0);
    out.append(enc_sz[..]);
    out.append(body[..]);

    // Minimal valid MPEG-1 Layer III 128 kbps 44.1 kHz stereo frame header + padding.
    let mp3_hdr: u8[4] = [0xFF, 0xFB, 0x90, 0x00];
    out.append(mp3_hdr[..]);
    for _ in 416 {
        out.push(0);
    }
}

fn append_mp4_box<B>(out: B&, tag: const u8[:], payload: const u8[:]) {
    push_be32(out, (8 + payload.len) as! u32);
    out.append(tag);
    if payload.len > 0 {
        out.append(payload);
    }
}

fn append_ilst_text<B>(out: B&, tag: const u8[:], text: const u8[:]) {
    var data_p: u8[>..] = [];
    push_be32(data_p, 1); // UTF-8
    push_be32(data_p, 0);
    data_p.append(text);
    var box: u8[>..] = [];
    append_mp4_box(box, "data", data_p[..]);
    append_mp4_box(out, tag, box[..]);
}

fn build_large_m4a_tail_moov<B>(title: const u8[:], png: const u8[:], out: B&) {
    out.clear();
    // ftyp (20 bytes)
    var ftyp_p: u8[>..] = [];
    ftyp_p.append("M4A ");
    push_be32(ftyp_p, 0);
    ftyp_p.append("M4A ");
    append_mp4_box(out, "ftyp", ftyp_p[..]);

    // mdat > 2 MiB so `moov` sits past `COVER_HEAD_READ_MAX`.
    let mdat_payload_len: i64 = 2150000;
    push_be32(out, (8 + mdat_payload_len) as! u32);
    out.append("mdat");
    for _ in mdat_payload_len {
        out.push(0);
    }

    // moov -> udta -> meta -> ilst (title + covr)
    var ilst_p: u8[>..] = [];
    let tag_nam: u8[4] = [0xA9, 'n', 'a', 'm'];
    append_ilst_text(ilst_p, tag_nam[..], title);

    var covr_data_p: u8[>..] = [];
    push_be32(covr_data_p, 14); // PNG
    push_be32(covr_data_p, 0);
    covr_data_p.append(png);
    var covr_data_box: u8[>..] = [];
    append_mp4_box(covr_data_box, "data", covr_data_p[..]);
    append_mp4_box(ilst_p, "covr", covr_data_box[..]);

    var ilst_box: u8[>..] = [];
    append_mp4_box(ilst_box, "ilst", ilst_p[..]);

    var meta_p: u8[>..] = [];
    push_be32(meta_p, 0); // FullBox version+flags
    meta_p.append(ilst_box[..]);

    var meta_box: u8[>..] = [];
    append_mp4_box(meta_box, "meta", meta_p[..]);

    var udta_box: u8[>..] = [];
    append_mp4_box(udta_box, "udta", meta_box[..]);

    append_mp4_box(out, "moov", udta_box[..]);
}

fn cleanup_path(p: const u8[:]) {
    if file_exists(p) {
        let _ = delete_file(p);
    }
}

fn test_embedded_cover_cache_and_draw(tmp_dir: const u8[:]) {
    assert(kometa_tui::native_cover_probe() == 1);

    var png_wide: u8[>..] = [];
    make_solid_png_rgba(80, 40, 210, 90, 45, 255, png_wide);

    var mp3_bytes: u8[>..] = [];
    build_mp3_with_id3_png("Коммета", "Артист", "Альбом", png_wide[..], mp3_bytes);

    let track_path = str(tmp_dir, "/track_embedded.mp3");
    assert(write_file(track_path[..], mp3_bytes[..]));

    var cache = kometa_tui::CoverArtCache { .. };
    assert(kometa_tui::tui_cover_ensure_loaded(cache, track_path[..], 64, 64));
    assert(cache.loaded && cache.has_pixels);
    assert(cache.width == 64 && cache.height == 32);
    assert(kometa::title_slice(cache.tag) == "Коммета");
    assert(kometa::artist_slice(cache.tag) == "Артист");
    assert(kometa::album_slice(cache.tag) == "Альбом");
    assert(cache.rgba[0] == 210 && cache.rgba[1] == 90 && cache.rgba[2] == 45 && cache.rgba[3] == 255);

    // Delete file to prove repeated lookup uses cached entry without re-reading disk.
    cleanup_path(track_path[..]);
    assert(kometa_tui::tui_cover_ensure_loaded(cache, track_path[..], 64, 64));
    assert(cache.width == 64 && cache.height == 32);
    assert(cache.rgba[0] == 210);

    // Aspect-fitted HalfBlock draw into a square cell box leaves transparent margins top/bottom.
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 20, 12));
    var surf = loon::Surface { .. };
    let rect = loon::Rect { 2, 1, 16, 8 }; // 16x16 pixels; 2:1 image centers as 16x8 at oy=4
    kometa_tui::tui_cover_draw_from_cache(frame, rect, cache, true, 12, surf);
    assert(surf.width == 16 && surf.height == 16);
    let top_px, ok_top = loon::surface_get(surf, 8, 1);
    assert(ok_top && top_px.alpha == 0);
    let mid_px, ok_mid = loon::surface_get(surf, 8, 8);
    assert(ok_mid && mid_px.red == 210 && mid_px.green == 90 && mid_px.blue == 45 && mid_px.alpha == 255);

    var snap: u8[>..] = [];
    loon::snapshot(frame, snap);
    assert(snap.len > 0);
}

fn test_sibling_cover_and_file_uri(tmp_dir: const u8[:]) {
    let sub_dir = str(tmp_dir, "/album_dir");
    assert(make_dir(sub_dir[..]));

    var png_sib: u8[>..] = [];
    make_solid_png_rgba(16, 32, 15, 195, 90, 255, png_sib);
    let sib_path = str(sub_dir[..], "/Folder.png");
    assert(write_file(sib_path[..], png_sib[..]));

    let bare_mp3: u8[4] = [0xFF, 0xFB, 0x90, 0x00];
    let track_path = str(sub_dir[..], "/01_track.mp3");
    assert(write_file(track_path[..], bare_mp3[..]));

    var cache = kometa_tui::CoverArtCache { .. };
    assert(kometa_tui::tui_cover_ensure_loaded(cache, track_path[..], 32, 32));
    assert(cache.has_pixels);
    assert(cache.width == 16 && cache.height == 32);
    assert(cache.rgba[0] == 15 && cache.rgba[1] == 195 && cache.rgba[2] == 90);

    // Also verify `file://` URI handling on the global cache via `tui_cover_draw`.
    kometa_tui::tui_cover_reset_cache();
    let file_uri = str("file://", track_path[..]);
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 20, 12));
    var surf = loon::Surface { .. };
    kometa_tui::tui_cover_draw(frame, loon::Rect { 0, 0, 12, 8 }, file_uri[..], false, 0, surf);
    let px, ok_px = loon::surface_get(surf, 6, 8);
    assert(ok_px && px.red == 15 && px.green == 195 && px.blue == 90 && px.alpha == 255);

    cleanup_path(track_path[..]);
    cleanup_path(sib_path[..]);
    let _ = delete_dir(sub_dir[..]);
}

fn test_large_m4a_tail_moov(tmp_dir: const u8[:]) {
    var png_m4a: u8[>..] = [];
    make_solid_png_rgba(24, 24, 90, 60, 220, 255, png_m4a);

    var m4a_bytes: u8[>..] = [];
    build_large_m4a_tail_moov("TailMoovTrack", png_m4a[..], m4a_bytes);
    let m4a_path = str(tmp_dir, "/large_tail.m4a");
    assert(write_file(m4a_path[..], m4a_bytes[..]));

    var cache = kometa_tui::CoverArtCache { .. };
    assert(kometa_tui::tui_cover_ensure_loaded(cache, m4a_path[..], 64, 64));
    assert(cache.has_pixels);
    assert(cache.width == 24 && cache.height == 24);
    assert(kometa::title_slice(cache.tag) == "TailMoovTrack");
    assert(cache.rgba[0] == 90 && cache.rgba[1] == 60 && cache.rgba[2] == 220);

    cleanup_path(m4a_path[..]);
}

fn test_vinyl_fallback_and_rotation() {
    kometa_tui::tui_cover_reset_cache();
    var frame = loon::Frame { .. };
    assert(loon::begin(frame, 24, 14));
    var s0 = loon::Surface { .. };
    var s1 = loon::Surface { .. };
    var s2 = loon::Surface { .. };
    let rect = loon::Rect { 2, 1, 16, 8 };

    kometa_tui::tui_cover_draw(frame, rect, "https://stream.kometa.fm/live.mp3", true, 0, s0);
    kometa_tui::tui_cover_draw(frame, rect, "https://stream.kometa.fm/live.mp3", true, 30, s1);
    kometa_tui::tui_cover_draw(frame, rect, "gen://sine/440", false, 30, s2);

    assert(s0.width == 16 && s0.height == 16);
    let corner, ok_c = loon::surface_get(s0, 0, 0);
    assert(ok_c && corner.alpha == 0);
    let mid, ok_m = loon::surface_get(s0, 8, 8);
    assert(ok_m && mid.alpha == 255);

    // Playing rotates shine/spindle notch between tick 0 and tick 30.
    var diff_count: i64 = 0;
    for i in s0.pixels.len {
        let p0 = s0.pixels[i];
        let p1 = s1.pixels[i];
        if p0.red != p1.red || p0.green != p1.green || p0.blue != p1.blue {
            diff_count += 1;
        }
    }
    assert(diff_count > 0);

    // Paused (`playing == false`) produces identical pixels regardless of `ui_tick`.
    var s2_later = loon::Surface { .. };
    kometa_tui::tui_cover_draw(frame, rect, "gen://sine/440", false, 90, s2_later);
    for i in s2.pixels.len {
        assert(s2.pixels[i].red == s2_later.pixels[i].red);
        assert(s2.pixels[i].green == s2_later.pixels[i].green);
        assert(s2.pixels[i].blue == s2_later.pixels[i].blue);
    }
}

fn main() {
    let base_lit = ".lit/cache";
    if !is_dir(".lit") { let _ = make_dir(".lit"); }
    if !is_dir(base_lit) { let _ = make_dir(base_lit); }
    let tmp_dir = str(".lit/cache/cover_art_test_", random_seed());
    assert(make_dir(tmp_dir[..]));

    test_embedded_cover_cache_and_draw(tmp_dir[..]);
    test_sibling_cover_and_file_uri(tmp_dir[..]);
    test_large_m4a_tail_moov(tmp_dir[..]);
    test_vinyl_fallback_and_rotation();

    let _ = delete_dir(tmp_dir[..]);
    print("cover art tests ok\n");
}

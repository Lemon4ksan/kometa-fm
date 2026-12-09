// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Album cover art loader, aspect-preserving RGBA cache, and vinyl fallback renderer.
// Uses pure-Goose `kometa::media_extract_track_tags` plus dynamic C11 GDI+ decoding
// (`tui/shim/cover_bridge.c`), with flat POD caching to keep `tui_ws_worker` isolated.
namespace kometa_tui;

import std;
import os;
import loon from "../vendor/loon";
import kometa from "..";
import kometa_ipc from "../ipc";

extern fn native_cover_probe() -> i32 = "kometa_cover_probe_available";
extern fn native_cover_decode_rgba(
    src:      const u8[:],
    max_w:    i32,
    max_h:    i32,
    out_rgba: u8[:],
    out_w:    i32&,
    out_h:    i32&,
) -> i32 = "kometa_cover_decode_rgba";

const COVER_URI_CAP:        i64 = 512;
const COVER_MAX_DIM:        i32 = 64;
const COVER_RGBA_CAP:       i64 = 16384; // 64 * 64 * 4
const COVER_HEAD_READ_MAX:  i64 = 2097152; // 2 MiB bounded track read
const COVER_IMAGE_MAX_SIZE: i64 = 1048576; // 1 MiB max compressed cover image
const COVER_VINYL_PERIOD:   u64 = 120; // ~4s per rotation at ~30 FPS
const COVER_TAU:            f64 = 6.283185307179586;

const COVER_SIBLING_NAMES: const u8[:][27] = [
    "cover.jpg", "cover.jpeg", "cover.png",
    "folder.jpg", "folder.jpeg", "folder.png",
    "front.jpg", "front.jpeg", "front.png",
    "Cover.jpg", "Cover.jpeg", "Cover.png",
    "Folder.jpg", "Folder.jpeg", "Folder.png",
    "Front.jpg", "Front.jpeg", "Front.png",
    "COVER.JPG", "COVER.JPEG", "COVER.PNG",
    "FOLDER.JPG", "FOLDER.JPEG", "FOLDER.PNG",
    "FRONT.JPG", "FRONT.JPEG", "FRONT.PNG",
];

// Flat fixed POD cache (zero dynamic arrays / zero root structs).
struct CoverArtCache {
    loaded:     bool                 = false,
    uri:        u8[512]              = [0; 512],
    uri_len:    u16                  = 0,
    req_w:      i32                  = 0,
    req_h:      i32                  = 0,
    has_pixels: bool                 = false,
    width:      i32                  = 0,
    height:     i32                  = 0,
    rgba:       u8[16384]            = [0; 16384],
    tag:        kometa::TrackTagInfo = kometa::TrackTagInfo { .. },
}

var g_cover_cache: CoverArtCache = CoverArtCache { .. };

fn cover_ascii_lower(b: u8) -> u8 {
    return if b >= 'A' && b <= 'Z' { b + 32 } else { b };
}

fn cover_starts_with_ci(s: const u8[:], prefix: const u8[:]) -> bool {
    guard s.len >= prefix.len else { return false; }
    for i in prefix.len {
        if cover_ascii_lower(s[i]) != cover_ascii_lower(prefix[i]) { return false; }
    }
    return true;
}

fn cover_is_remote_or_virtual_uri(uri: const u8[:]) -> bool {
    guard uri.len > 0 else { return true; }
    return cover_starts_with_ci(uri, "http://")
        || cover_starts_with_ci(uri, "https://")
        || cover_starts_with_ci(uri, "icyx://")
        || cover_starts_with_ci(uri, "rtsp://")
        || cover_starts_with_ci(uri, "rtp://")
        || cover_starts_with_ci(uri, "mms://")
        || cover_starts_with_ci(uri, "gen://")
        || cover_starts_with_ci(uri, "pipe://")
        || cover_starts_with_ci(uri, "fd://")
        || cover_starts_with_ci(uri, "memory://");
}

// Extracts an OS local filesystem path from `uri` (supports plain paths and `file://` URIs).
fn cover_extract_local_path<B>(uri: const u8[:], out: B&) -> bool {
    out.clear();
    guard !cover_is_remote_or_virtual_uri(uri) else { return false; }

    var p = uri;
    if cover_starts_with_ci(p, "file://") {
        p = p[7..];
        if cover_starts_with_ci(p, "localhost/") {
            p = p[9..];
        }
        if p.len >= 3 && p[0] == '/' && ((p[1] >= 'A' && p[1] <= 'Z') || (p[1] >= 'a' && p[1] <= 'z')) && p[2] == ':' {
            p = p[1..];
        }
    }
    guard p.len > 0 else { return false; }
    out.append(p);
    return true;
}

fn cover_parent_dir(path: const u8[:]) -> const u8[:] {
    var last: i64 = -1;
    for b, i in path {
        if b == '/' || b == '\\' { last = i; }
    }
    if last > 0 { return path[..last]; }
    if last == 0 { return path[..1]; }
    return "";
}

fn cover_join_sibling<B>(dir: const u8[:], name: const u8[:], out: B&) {
    out.clear();
    if dir.len == 0 {
        out.append(name);
        return;
    }
    out.append(dir);
    let last = dir[dir.len - 1];
    if last != '/' && last != '\\' {
        out.push('/');
    }
    out.append(name);
}

fn cover_read_bounded(path: const u8[:], offset: i64, max_bytes: i64, out: u8[>..]&) -> bool {
    out.clear();
    let n = read_file(path, offset, max_bytes, out);
    return n > 0 && out.len > 0;
}

// Probes a local audio track via `TrackProbeSession`, issuing bounded range reads
// on `TrackProbeStatus.NeedRange` without synthetic `[ftyp][moov]` copies or extra data stacks.
fn cover_probe_local_tags<B>(
    path:      const u8[:],
    io_buf:    u8[>..]&,
    info:      kometa::TrackTagInfo&,
    cover_out: B&,
) -> bool {
    guard cover_read_bounded(path, 0, COVER_HEAD_READ_MAX, io_buf) else { return false; }

    var ps = kometa::TrackProbeSession { .. };
    let file_sz: i64 = if io_buf.len < COVER_HEAD_READ_MAX { io_buf.len } else { -1 };
    kometa::media_probe_track_tags_begin(ps, file_sz);

    let req, st = kometa::media_probe_track_tags_head(ps, io_buf[..], info, cover_out);
    if st == kometa::TrackProbeStatus.Ok {
        return true;
    }
    guard st == kometa::TrackProbeStatus.NeedRange && req.valid else {
        return info.found;
    }

    let read_max = if req.length > COVER_HEAD_READ_MAX { req.length } else { COVER_HEAD_READ_MAX };
    guard read_max <= COVER_HEAD_READ_MAX * 2 else { return info.found; }
    guard cover_read_bounded(path, req.offset, read_max, io_buf) else { return info.found; }
    return kometa::media_probe_track_tags_range(ps, io_buf[..], info, cover_out) == kometa::TrackProbeStatus.Ok;
}

fn cover_decode_into_cache(
    cache:     CoverArtCache&,
    img_bytes: const u8[:],
    req_w:     i32,
    req_h:     i32,
) -> bool {
    guard img_bytes.len > 0 else { return false; }
    var out_w: i32 = 0;
    var out_h: i32 = 0;
    let ok = native_cover_decode_rgba(img_bytes, req_w, req_h, cache.rgba[..], out_w, out_h);
    guard ok != 0 && out_w > 0 && out_h > 0 && out_w <= req_w && out_h <= req_h else {
        return false;
    }
    let px_bytes = (out_w as i64) * out_h * 4;
    guard px_bytes > 0 && px_bytes <= COVER_RGBA_CAP else { return false; }
    cache.has_pixels = true;
    cache.width = out_w;
    cache.height = out_h;
    return true;
}

fn cover_probe_sibling_files(
    cache:      CoverArtCache&,
    local_path: const u8[:],
    req_w:      i32,
    req_h:      i32,
    img_buf:    u8[>..]&,
) -> bool {
    let dir = cover_parent_dir(local_path);
    if dir.len > 0 && !is_dir(dir) { return false; }

    var cand: u8[..600] = [];
    for name in COVER_SIBLING_NAMES {
        cover_join_sibling(dir, name, cand);
        guard cand.len > 0 && file_exists(cand[..]) else { continue; }
        guard cover_read_bounded(cand[..], 0, COVER_IMAGE_MAX_SIZE + 1, img_buf) else { continue; }
        guard img_buf.len > 0 && img_buf.len <= COVER_IMAGE_MAX_SIZE else { continue; }
        if cover_decode_into_cache(cache, img_buf[..], req_w, req_h) {
            return true;
        }
    }
    return false;
}

// Ensures `cache` holds metadata and decoded `<= max_w x max_h` RGBA pixels for `uri`.
// Skips disk I/O and decoding when `uri` and target bounds match the cached entry.
fn tui_cover_ensure_loaded(
    cache: CoverArtCache&,
    uri:   const u8[:],
    max_w: i32 = COVER_MAX_DIM,
    max_h: i32 = COVER_MAX_DIM,
) -> bool {
    let req_w = clamp(max_w, 1, COVER_MAX_DIM);
    let req_h = clamp(max_h, 1, COVER_MAX_DIM);
    let cur_uri = kometa_ipc::ipc_text(cache.uri[..], cache.uri_len);
    if cache.loaded && cur_uri == uri && cache.req_w == req_w && cache.req_h == req_h {
        return cache.has_pixels;
    }

    cache.loaded = true;
    cache.has_pixels = false;
    cache.width = 0;
    cache.height = 0;
    cache.req_w = req_w;
    cache.req_h = req_h;
    cache.tag = kometa::TrackTagInfo { .. };
    kometa_ipc::ipc_set_text16(cache.uri[..], cache.uri_len, uri);

    var local_path: u8[..512] = [];
    guard cover_extract_local_path(uri, local_path) else { return false; }

    // Fixed stack buffer provides `.cap` (`1 MiB`) required by track tag extraction.
    var cover_buf: u8[..1048576] = [];

    if file_exists(local_path[..]) {
        var io_buf: u8[>..] = [];
        let _ = cover_probe_local_tags(local_path[..], io_buf, cache.tag, cover_buf);
    }

    if cache.tag.has_cover && cover_buf.len > 0 {
        if cover_decode_into_cache(cache, cover_buf[..], req_w, req_h) {
            return true;
        }
    }

    var sib_buf: u8[>..] = [];
    return cover_probe_sibling_files(cache, local_path[..], req_w, req_h, sib_buf);
}

// Returns cached `TrackTagInfo` for `uri`, loading metadata once on URI change.
fn tui_cover_get_tag(uri: const u8[:]) -> kometa::TrackTagInfo {
    let _ = tui_cover_ensure_loaded(g_cover_cache, uri, COVER_MAX_DIM, COVER_MAX_DIM);
    return g_cover_cache.tag;
}

// Invalidates the global cover art cache (for tests or explicit reloads).
fn tui_cover_reset_cache() {
    g_cover_cache = CoverArtCache { .. };
}

fn cover_fit_into(src_w: i32, src_h: i32, dst_w: i32, dst_h: i32) -> i32, i32 {
    guard src_w > 0 && src_h > 0 && dst_w > 0 && dst_h > 0 else { return 0, 0; }
    var w: i64 = 1;
    var h: i64 = 1;
    if (src_w as i64) * dst_h >= (src_h as i64) * dst_w {
        w = dst_w;
        h = ((src_h as i64) * dst_w + src_w / 2) / src_w;
    } else {
        h = dst_h;
        w = ((src_w as i64) * dst_h + src_h / 2) / src_h;
    }
    return clamp(w, 1, dst_w) as i32, clamp(h, 1, dst_h) as i32;
}

// Renders `cache.rgba` centered and aspect-fitted into `surface` using box-average resampling.
fn cover_blit_fitted(cache: const CoverArtCache&, surface: loon::Surface&) {
    let src_w = cache.width;
    let src_h = cache.height;
    let fit_w, fit_h = cover_fit_into(src_w, src_h, surface.width, surface.height);
    guard fit_w > 0 && fit_h > 0 else { return; }

    let ox = (surface.width - fit_w) / 2;
    let oy = (surface.height - fit_h) / 2;

    for dy in fit_h {
        var sy0 = (dy * src_h) / fit_h;
        var sy1 = ((dy + 1) * src_h) / fit_h;
        if sy1 <= sy0 { sy1 = sy0 + 1; }
        if sy1 > src_h { sy1 = src_h; }

        for dx in fit_w {
            var sx0 = (dx * src_w) / fit_w;
            var sx1 = ((dx + 1) * src_w) / fit_w;
            if sx1 <= sx0 { sx1 = sx0 + 1; }
            if sx1 > src_w { sx1 = src_w; }

            var sr:  i64 = 0;
            var sg:  i64 = 0;
            var sb:  i64 = 0;
            var sa:  i64 = 0;
            var cnt: i64 = 0;
            for sy in sy0..sy1 {
                for sx in sx0..sx1 {
                    let off = (sy * src_w + sx) * 4;
                    let r = cache.rgba[off] as i64;
                    let g = cache.rgba[off + 1] as i64;
                    let b = cache.rgba[off + 2] as i64;
                    let a = cache.rgba[off + 3] as i64;
                    sr += r * a;
                    sg += g * a;
                    sb += b * a;
                    sa += a;
                    cnt += 1;
                }
            }

            if cnt > 0 && sa > 0 {
                let half_a = sa / 2;
                let px = loon::Pixel {
                    red:   ((sr + half_a) / sa) as u8,
                    green: ((sg + half_a) / sa) as u8,
                    blue:  ((sb + half_a) / sa) as u8,
                    alpha: ((sa + cnt / 2) / cnt) as u8,
                };
                loon::surface_draw(surface, ox + dx, oy + dy, px);
            }
        }
    }
}

fn cover_pixel_rgb(px: loon::Pixel) -> u32 {
    return ((px.red as u32) << 16) | ((px.green as u32) << 8) | px.blue;
}

// Draws a minimalist theme-tinted vinyl disc fallback onto `surface` with subtle spindle shine rotation.
fn cover_draw_vinyl(surface: loon::Surface&, playing: bool, ui_tick: u64) {
    tui_theme_ensure_init();
    let ch = g_ui_theme.chrome;
    let pal = g_ui_theme.palette;

    let bg_rgb = if ch.bg_deck != 0 { ch.bg_deck } else { 0x0E111A };
    let rim_rgb = if ch.border_idle != 0 { ch.border_idle } else { 0x64748B };
    let shine_rgb = if ch.fg_text != 0 { ch.fg_text } else { 0xEAE6DF };
    let label_rgb = if ch.accent != 0 { ch.accent } else { 0x22D3EE };
    let label_rim = if pal.peak_rgb != 0 { pal.peak_rgb } else { 0xFDE68A };
    let vinyl_dark = tui_lerp_pixel(bg_rgb, 0x05070B, 0.72);
    let vinyl_rgb = cover_pixel_rgb(vinyl_dark);

    let cx = (surface.width as f64) * 0.5;
    let cy = (surface.height as f64) * 0.5;
    let rad = (min(surface.width, surface.height) as f64) * 0.46;
    guard rad >= 2.0 else { return; }

    let ang = if playing {
        (ui_tick % COVER_VINYL_PERIOD) * (COVER_TAU / COVER_VINYL_PERIOD)
    } else {
        0.78539816339
    };
    let ca = kometa_dsp::dsp_cos(ang);
    let sa = kometa_dsp::dsp_sin(ang);

    for y in surface.height {
        let dy = y + 0.5 - cy;
        for x in surface.width {
            let dx = x + 0.5 - cx;
            let dist = kometa_dsp::dsp_sqrt(dx * dx + dy * dy);
            let nr = dist / rad;
            if nr > 1.0 { continue; }

            var px = loon::Pixel { .. };
            if nr >= 0.93 {
                px = tui_lerp_pixel(vinyl_rgb, rim_rgb, 0.55);
            } else if nr >= 0.36 {
                let groove = 0.5 + 0.5 * kometa_dsp::dsp_sin(nr * 42.0);
                let base_px = tui_lerp_pixel(vinyl_rgb, rim_rgb, 0.08 + 0.14 * groove);
                let base_u = cover_pixel_rgb(base_px);
                let proj = (dx * ca + dy * sa) / max(1e-6, dist);
                let p2 = proj * proj;
                let sheen = p2 * p2 * 0.28;
                px = tui_lerp_pixel(base_u, shine_rgb, sheen);
            } else if nr >= 0.14 {
                if nr >= 0.30 {
                    px = tui_lerp_pixel(label_rgb, label_rim, 0.5);
                } else {
                    px = loon::pixel(label_rgb);
                }
                let ndx = dx - (rad * 0.22) * ca;
                let ndy = dy - (rad * 0.22) * sa;
                if ndx * ndx + ndy * ndy <= max(0.8, rad * rad * 0.012) {
                    px = loon::pixel(bg_rgb);
                }
            } else {
                px = loon::pixel(bg_rgb);
            }
            loon::surface_set(surface, x, y, px);
        }
    }
}

// Draws `cache` contents (or minimalist animated vinyl when unavailable) onto `frame` inside `rect`.
fn tui_cover_draw_from_cache(
    frame:   loon::Frame&,
    rect:    loon::Rect,
    cache:   const CoverArtCache&,
    playing: bool,
    ui_tick: u64,
    surface: loon::Surface&,
) {
    guard rect.width > 0 && rect.height > 0 else { return; }
    let sw, sh = loon::surface_size_for(rect, loon::SurfaceMode.HalfBlock);
    guard sw > 0 && sh > 0 && loon::surface_begin(surface, sw, sh) else { return; }

    if cache.has_pixels && cache.width > 0 && cache.height > 0 {
        cover_blit_fitted(cache, surface);
    } else {
        cover_draw_vinyl(surface, playing, ui_tick);
    }
    loon::render_surface(frame, rect, surface, loon::SurfaceMode.HalfBlock);
}

// Loads/caches album cover art for `uri` and renders it (or vinyl fallback) into `rect`.
fn tui_cover_draw(
    frame:   loon::Frame&,
    rect:    loon::Rect,
    uri:     const u8[:],
    playing: bool,
    ui_tick: u64,
    surface: loon::Surface&,
) {
    guard rect.width > 0 && rect.height > 0 else { return; }
    let _ = tui_cover_ensure_loaded(g_cover_cache, uri, COVER_MAX_DIM, COVER_MAX_DIM);
    tui_cover_draw_from_cache(frame, rect, g_cover_cache, playing, ui_tick, surface);
}

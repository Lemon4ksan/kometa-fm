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
const COVER_MAX_DIM:        i32 = 256;
const COVER_RGBA_CAP:       i64 = 262144; // 256 * 256 * 4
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
    loaded:       bool                 = false,
    uri:          u8[512]              = [0; 512],
    uri_len:      u16                  = 0,
    req_w:        i32                  = 0,
    req_h:        i32                  = 0,
    has_pixels:   bool                 = false,
    width:        i32                  = 0,
    height:       i32                  = 0,
    memory_bytes: i64                  = 0,
    tint_rgb:     u32                  = 0,
    rgba:         u8[262144]           = [0; 262144],
    tag:          kometa::TrackTagInfo = kometa::TrackTagInfo { .. },
}

fn cover_clear_pixels(cache: CoverArtCache&) {
    cache.has_pixels = false;
    cache.width = 0;
    cache.height = 0;
    cache.memory_bytes = 0;
    cache.tint_rgb = 0;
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

fn cover_is_http_uri(uri: const u8[:]) -> bool {
    return cover_starts_with_ci(uri, "https://") || cover_starts_with_ci(uri, "http://");
}

fn cover_is_remote_or_virtual_uri(uri: const u8[:]) -> bool {
    guard uri.len > 0 else { return true; }
    if cover_starts_with_ci(uri, "file://") { return false; }
    if find(uri, "://") >= 0 { return true; }
    return cover_starts_with_ci(uri, "spotify:")
        || cover_starts_with_ci(uri, "urn:")
        || cover_starts_with_ci(uri, "data:");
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

// Computes an average/dominant muted `0xRRGGBB` backdrop tint from straight RGBA pixels.
// Weights vivid opaque pixels above desaturated backgrounds and attenuates brightness
// so Focus Screen backdrop overlays retain text legibility.
fn cover_compute_muted_tint(rgba: const u8[:], width: i32, height: i32) -> u32 {
    guard width > 0 && height > 0 else { return 0; }
    let px_count = (width as i64) * height;
    guard px_count > 0 && px_count * 4 <= rgba.len else { return 0; }

    var sum_r: i64 = 0;
    var sum_g: i64 = 0;
    var sum_b: i64 = 0;
    var sum_w: i64 = 0;
    for p in px_count {
        let off = p * 4;
        let r = rgba[off] as i64;
        let g = rgba[off + 1] as i64;
        let b = rgba[off + 2] as i64;
        let a = rgba[off + 3] as i64;
        if a < 16 { continue; }
        let hi = max(r, max(g, b));
        let lo = min(r, min(g, b));
        let chroma = hi - lo;
        let w = a * (16 + chroma * 2);
        sum_r += r * w;
        sum_g += g * w;
        sum_b += b * w;
        sum_w += w;
    }
    guard sum_w > 0 else { return 0; }

    let half_w = sum_w / 2;
    let dr = (sum_r + half_w) / sum_w;
    let dg = (sum_g + half_w) / sum_w;
    let db = (sum_b + half_w) / sum_w;

    let lum = (dr * 299 + dg * 587 + db * 114) / 1000;
    let mr = (dr * 85 + lum * 15) / 100;
    let mg = (dg * 85 + lum * 15) / 100;
    let mb = (db * 85 + lum * 15) / 100;

    let tr = clamp((mr * 34 + 8 * 66) / 100, 0, 255) as u32;
    let tg = clamp((mg * 34 + 8 * 66) / 100, 0, 255) as u32;
    let tb = clamp((mb * 34 + 8 * 66) / 100, 0, 255) as u32;
    return (tr << 16) | (tg << 8) | tb;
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
    cache.memory_bytes = px_bytes;
    cache.tint_rgb = cover_compute_muted_tint(cache.rgba[..], out_w, out_h);
    return true;
}

// Decodes compressed image bytes strictly in RAM and stores them in `cache` keyed by `key_uri`
// (for example `https://i.scdn.co/...`). Performs zero disk I/O.
//
// Example:
//   let ok = kometa_tui::cover_set_memory_bytes(cache, "https://i.scdn.co/art.png", png_bytes);
fn cover_set_memory_bytes(
    cache:         CoverArtCache&,
    key_uri:       const u8[:],
    raw_img_bytes: const u8[:],
    max_w:         i32 = COVER_MAX_DIM,
    max_h:         i32 = COVER_MAX_DIM,
) -> bool {
    guard key_uri.len > 0 && raw_img_bytes.len > 0 && raw_img_bytes.len <= COVER_IMAGE_MAX_SIZE else {
        return false;
    }
    let req_w = clamp(max_w, 1, COVER_MAX_DIM);
    let req_h = clamp(max_h, 1, COVER_MAX_DIM);
    let cur_uri = kometa_ipc::ipc_text(cache.uri[..], cache.uri_len);
    if cur_uri != key_uri {
        cache.tag = kometa::TrackTagInfo { .. };
    }
    cache.loaded = true;
    cache.req_w = req_w;
    cache.req_h = req_h;
    kometa_ipc::ipc_set_text16(cache.uri[..], cache.uri_len, key_uri);
    guard cover_decode_into_cache(cache, raw_img_bytes, req_w, req_h) else {
        cover_clear_pixels(cache);
        return false;
    }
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
// Skips disk I/O and decoding when `uri` matches the cached entry, and preserves active
// RAM-cached `https://` artwork when another widget probes a non-local track URI (e.g. `spotify:track:...`).
fn tui_cover_ensure_loaded(
    cache: CoverArtCache&,
    uri:   const u8[:],
    max_w: i32 = COVER_MAX_DIM,
    max_h: i32 = COVER_MAX_DIM,
) -> bool {
    let req_w = clamp(max_w, 1, COVER_MAX_DIM);
    let req_h = clamp(max_h, 1, COVER_MAX_DIM);
    let cur_uri = kometa_ipc::ipc_text(cache.uri[..], cache.uri_len);
    let has_remote_https = cache.loaded && cache.has_pixels && cover_starts_with_ci(cur_uri, "https://");

    if cache.loaded && cur_uri == uri {
        if has_remote_https || (cache.req_w == req_w && cache.req_h == req_h) {
            return cache.has_pixels;
        }
    }

    if has_remote_https && uri.len > 0 && cover_is_remote_or_virtual_uri(uri)
        && !cover_is_http_uri(uri) && !cover_starts_with_ci(uri, "gen://")
    {
        return cache.has_pixels;
    }

    cache.loaded = true;
    cover_clear_pixels(cache);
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

// Returns `true` when `tag` contains any populated track metadata or stream properties.
fn cover_has_metadata(tag: const kometa::TrackTagInfo&) -> bool {
    return tag.found
        || tag.title_len > 0
        || tag.artist_len > 0
        || tag.album_len > 0
        || tag.year_len > 0
        || tag.track_num > 0
        || tag.sample_rate_hz > 0
        || tag.channels > 0
        || tag.bit_depth > 0
        || tag.bitrate_kbps > 0
        || tag.has_cover;
}

// Formats `"Album (Year)"`, `"Album"`, `"Year"`, or `"--"` into `out`. Returns `true` if non-empty.
fn cover_format_album_year<B>(tag: const kometa::TrackTagInfo&, out: B&) -> bool {
    out.clear();
    let alb = kometa::album_slice(tag);
    let yr = kometa::year_slice(tag);
    if alb.len > 0 && yr.len > 0 {
        out.append(alb);
        out.append(" (");
        out.append(yr);
        out.push(')');
        return true;
    }
    if alb.len > 0 {
        out.append(alb);
        return true;
    }
    if yr.len > 0 {
        out.append(yr);
        return true;
    }
    out.append("--");
    return false;
}

// Formats `"Artist - Title"` (or available half / `fallback`) into `out`.
fn cover_format_artist_title<B>(tag: const kometa::TrackTagInfo&, fallback: const u8[:], out: B&) {
    out.clear();
    let title = kometa::title_slice(tag);
    let artist = kometa::artist_slice(tag);
    if artist.len > 0 && title.len > 0 {
        out.append(artist);
        out.append(" - ");
        out.append(title);
        return;
    }
    if title.len > 0 {
        out.append(title);
        return;
    }
    if artist.len > 0 {
        out.append(artist);
        return;
    }
    out.append(fallback);
}

// Formats `"<Fmt> · <SR>kHz · <Bit>-bit · <Kbps>kbps · <Ch>ch"` using tag info with fallbacks.
fn cover_format_audio_spec<B>(
    tag:           const kometa::TrackTagInfo&,
    fmt_name:      const u8[:],
    fallback_sr:   u32,
    fallback_ch:   u8,
    fallback_bd:   u8,
    fallback_kbps: u32,
    out:           B&,
) {
    out.clear();
    let fmt = if fmt_name.len > 0 { fmt_name } else { "PCM" };
    let sr_hz = if tag.sample_rate_hz > 0 { tag.sample_rate_hz } else { fallback_sr };
    let ch_n = if tag.channels > 0 { tag.channels } else { fallback_ch };
    let bd_n = if fallback_bd > 0 { fallback_bd } else { tag.bit_depth };
    let kbps_n = if fallback_kbps > 0 { fallback_kbps } else { tag.bitrate_kbps };

    out.append(fmt);
    if sr_hz > 0 {
        let rem = (sr_hz % 1000) / 100;
        out.append(" · ");
        format_uint(out, (sr_hz / 1000) as u64, 10, 0, ' ');
        if rem != 0 {
            out.push('.');
            format_uint(out, rem as u64, 10, 0, ' ');
        }
        out.append("kHz");
    }
    if bd_n > 0 {
        out.append(" · ");
        format_uint(out, bd_n as u64, 10, 0, ' ');
        out.append("-bit");
    }
    if kbps_n > 0 {
        out.append(" · ");
        format_uint(out, kbps_n as u64, 10, 0, ' ');
        out.append("kbps");
    }
    if ch_n > 0 {
        out.append(" · ");
        format_uint(out, ch_n as u64, 10, 0, ' ');
        out.append("ch");
    }
}

// Returns a Focus-Screen backdrop style tinted by `cache.tint_rgb` when truecolor is active.
fn cover_tint_style(cache: const CoverArtCache&, fallback: loon::Style) -> loon::Style {
    tui_theme_ensure_init();
    if cache.has_pixels && cache.tint_rgb != 0 && !g_ui_theme.chrome.use_terminal_palette {
        var st = fallback;
        st.bg = loon::rgb(cache.tint_rgb);
        return st;
    }
    return fallback;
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
    guard src_w > 0 && src_h > 0 && (src_w as i64) * src_h * 4 <= COVER_RGBA_CAP else { return; }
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

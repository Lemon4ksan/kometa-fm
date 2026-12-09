// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Thin compatibility facade over `goose-etch` audio track metadata extraction
// (ID3v2/ID3v1, FLAC, Ogg, WAV/AIFF, MP4/M4A, WebM/MKV) with `frame_sync` fallback
// for raw MPEG/ADTS stream bitrate, sample-rate, and channel probing.
namespace kometa;

import std;
import etch;
import media.frame_sync;
import media.mp4;

// Image container format carried inside an embedded track cover tag.
enum TagCoverMime {
    None,
    Jpeg,
    Png,
    Webp,
    Other,
}

// Fixed-size extracted audio track metadata and technical stream parameters.
struct TrackTagInfo {
    title:          u8[128]      = [0; 128],
    title_len:      u8           = 0,
    artist:         u8[128]      = [0; 128],
    artist_len:     u8           = 0,
    album:          u8[128]      = [0; 128],
    album_len:      u8           = 0,
    year:           u8[16]       = [0; 16],
    year_len:       u8           = 0,
    track_num:      u16          = 0,
    sample_rate_hz: u32          = 0,
    channels:       u8           = 0,
    bit_depth:      u8           = 0,
    bitrate_kbps:   u32          = 0,
    cover_mime:     TagCoverMime = TagCoverMime.None,
    has_cover:      bool         = false,
    found:          bool         = false,
}

// Status returned by incremental range-aware track metadata probing.
enum TrackProbeStatus {
    Ok,
    NeedRange,
    NeedMore,
    Failed,
}

// Byte range requested when container metadata lies outside the initial head prefix.
struct TrackRangeRequest {
    offset: i64  = 0,
    length: i64  = 0,
    valid:  bool = false,
}

// Stateful probe session wrapping `etch::ProbeSession` and extracted `TagMeta`.
struct TrackProbeSession {
    inner: etch::ProbeSession = etch::ProbeSession { .. },
    meta:  etch::TagMeta      = etch::TagMeta { .. },
}

checkfree inline fn title_slice(info: const TrackTagInfo&) -> const u8[:] {
    let n: i64 = info.title_len;
    return if n >= 0 && n <= info.title.len { info.title[..n] } else { info.title[..] };
}

checkfree inline fn artist_slice(info: const TrackTagInfo&) -> const u8[:] {
    let n: i64 = info.artist_len;
    return if n >= 0 && n <= info.artist.len { info.artist[..n] } else { info.artist[..] };
}

checkfree inline fn album_slice(info: const TrackTagInfo&) -> const u8[:] {
    let n: i64 = info.album_len;
    return if n >= 0 && n <= info.album.len { info.album[..n] } else { info.album[..] };
}

checkfree inline fn year_slice(info: const TrackTagInfo&) -> const u8[:] {
    let n: i64 = info.year_len;
    return if n >= 0 && n <= info.year.len { info.year[..n] } else { info.year[..] };
}

checkfree fn tags_copy_bounded(dst: u8[:], src: const u8[:]) -> u8 {
    guard src.len > 0 && dst.len > 0 else { return 0; }
    var cut = min(src.len, dst.len);
    if cut < src.len {
        while cut > 0 && (src[cut] & 0xC0) == 0x80 {
            cut -= 1;
        }
    }
    if cut > 0 {
        dst[..cut].copy_from(src[..cut]);
    }
    return cut as! u8;
}

checkfree fn tags_map_cover_mime(mime: etch::PictureMime) -> TagCoverMime {
    return match mime {
        None => TagCoverMime.None,
        Jpeg => TagCoverMime.Jpeg,
        Png => TagCoverMime.Png,
        Webp => TagCoverMime.Webp,
        _ => TagCoverMime.Other,
    };
}

fn tags_has_prefix(src: const u8[:], off: i64, magic: const u8[:]) -> bool {
    guard off >= 0 && off <= src.len - magic.len else { return false; }
    return src[off..off + magic.len] == magic;
}

fn tags_has_known_container_magic(src: const u8[:]) -> bool {
    if tags_has_prefix(src, 0, "ID3") { return true; }
    if tags_has_prefix(src, 0, "fLaC") { return true; }
    if tags_has_prefix(src, 0, "OggS") { return true; }
    if tags_has_prefix(src, 0, "RIFF") { return true; }
    if tags_has_prefix(src, 0, "FORM") { return true; }
    if tags_has_prefix(src, 0, "\x1A\x45\xDF\xA3") { return true; }
    return mp4_probe(src);
}

fn tags_inspect_mp3_or_adts(audio_src: const u8[:], info: TrackTagInfo&) {
    let finfo, fst = frame_sync_next(audio_src, 0, FrameSyncMode.EndOfStream);
    if fst == FrameSyncStatus.Found {
        info.sample_rate_hz = finfo.sample_rate;
        info.channels = finfo.channels;
        info.bitrate_kbps = finfo.bitrate_kbps;
        info.found = true;
    }
}

fn tags_maybe_fill_mp3_adts_params(src: const u8[:], emeta: const etch::TagMeta&, info: TrackTagInfo&) {
    guard info.sample_rate_hz == 0 else { return; }
    guard emeta.container == etch::ContainerKind.Id3v2
        || emeta.container == etch::ContainerKind.Mp3Adts
        || emeta.container == etch::ContainerKind.Id3v1 else { return; }
    let tag_end = if tags_has_prefix(src, 0, "ID3") { etch::id3v2_strip(src) } else { 0 };
    let audio_end = etch::id3v1_strip_len(src);
    if tag_end >= 0 && tag_end < audio_end {
        tags_inspect_mp3_or_adts(src[tag_end..audio_end], info);
    }
}

fn tags_populate_from_etch(emeta: const etch::TagMeta&, info: TrackTagInfo&, cover_len: i64) {
    info.title_len = tags_copy_bounded(info.title[..], emeta.title_slice());
    info.artist_len = tags_copy_bounded(info.artist[..], emeta.artist_slice());
    info.album_len = tags_copy_bounded(info.album[..], emeta.album_slice());
    info.year_len = tags_copy_bounded(info.year[..], emeta.year_slice());
    info.track_num = emeta.track_num;
    info.sample_rate_hz = emeta.sample_rate_hz;
    info.channels = emeta.channels;
    info.bit_depth = emeta.bit_depth;
    info.bitrate_kbps = emeta.bitrate_kbps;
    if emeta.container == etch::ContainerKind.Wav && info.bitrate_kbps == 0
        && info.sample_rate_hz > 0 && info.channels > 0 && info.bit_depth > 0
    {
        let bps: u64 = (info.sample_rate_hz as u64) * info.channels * info.bit_depth;
        info.bitrate_kbps = (bps / 1000) as! u32;
    }
    let has_pic = emeta.has_picture && cover_len > 0 && emeta.picture_mime != etch::PictureMime.None;
    info.cover_mime = if has_pic { tags_map_cover_mime(emeta.picture_mime) } else { TagCoverMime.None };
    info.has_cover = has_pic && info.cover_mime != TagCoverMime.None;
    info.found = emeta.found
        || info.title_len > 0 || info.artist_len > 0 || info.album_len > 0 || info.year_len > 0
        || info.track_num > 0 || info.sample_rate_hz > 0 || info.has_cover;
}

// Extracts track metadata, audio format parameters, and embedded cover art from `src`.
// Safely resets `info` and `cover_out.resize(0)` at entry. Copies cover bytes and sets
// `has_cover = true` only when the full image fits inside `cover_out.cap`.
//
// Example:
//   var info = TrackTagInfo { .. };
//   var cover: u8[..65536] = [];
//   let ok = kometa::media_extract_track_tags(mp3_bytes, info, cover);
fn media_extract_track_tags<B>(src: const u8[:], info: TrackTagInfo&, cover_out: B&) -> bool {
    info = TrackTagInfo { .. };
    cover_out.resize(0);
    var committed = false;
    defer if !committed {
        info = TrackTagInfo { .. };
        cover_out.resize(0);
    }

    guard src.len >= 4 else { return false; }

    var bag = etch::TagBag {};
    var emeta = etch::TagMeta {};
    let st = etch::read_bag(src, bag, emeta, cover_out);
    if st.ok() {
        tags_populate_from_etch(emeta, info, cover_out.len);
        tags_maybe_fill_mp3_adts_params(src, emeta, info);
        guard info.found else { return false; }
        committed = true;
        return true;
    }

    if st == etch::Status.InvalidFormat && !tags_has_known_container_magic(src) {
        let audio_end = etch::id3v1_strip_len(src);
        tags_inspect_mp3_or_adts(src[..audio_end], info);
        guard info.found else { return false; }
        committed = true;
        return true;
    }
    return false;
}

// Initializes `ps` for incremental range-based probing of a track of `file_size` bytes (`-1` if unknown).
fn media_probe_track_tags_begin(ps: TrackProbeSession&, file_size: i64 = -1) {
    ps.inner.begin(file_size);
    ps.meta.clear();
}

// Probes leading track bytes `head`, extracting tags directly or returning `TrackProbeStatus.NeedRange`
// when container metadata (e.g. MP4 tail `moov`, WebM `SeekHead`, or ID3v1 footer) lies past `head.len`.
//
// Example:
//   let req, st = kometa::media_probe_track_tags_head(ps, head, info, cover);
fn media_probe_track_tags_head<B>(
    ps:        TrackProbeSession&,
    head:      const u8[:],
    info:      TrackTagInfo&,
    cover_out: B&,
) -> TrackRangeRequest, TrackProbeStatus {
    info = TrackTagInfo { .. };
    cover_out.resize(0);
    ps.meta.clear();
    guard head.len >= 4 else { return TrackRangeRequest { .. }, TrackProbeStatus.NeedMore; }

    var bag = etch::TagBag {};
    let req, st = ps.inner.feed_head(head, bag, ps.meta, cover_out);
    if st.ok() {
        tags_populate_from_etch(ps.meta, info, cover_out.len);
        tags_maybe_fill_mp3_adts_params(head, ps.meta, info);
        guard info.found else {
            info = TrackTagInfo { .. };
            cover_out.resize(0);
            return TrackRangeRequest { .. }, TrackProbeStatus.Failed;
        }
        return TrackRangeRequest { .. }, TrackProbeStatus.Ok;
    }
    if st == etch::Status.NeedRange {
        tags_populate_from_etch(ps.meta, info, cover_out.len);
        tags_maybe_fill_mp3_adts_params(head, ps.meta, info);
        return TrackRangeRequest { offset: req.offset, length: req.length, valid: req.valid }, TrackProbeStatus.NeedRange;
    }
    if st == etch::Status.InvalidFormat && !tags_has_known_container_magic(head) {
        let audio_end = etch::id3v1_strip_len(head);
        tags_inspect_mp3_or_adts(head[..audio_end], info);
        if info.found {
            ps.inner.done = true;
            return TrackRangeRequest { .. }, TrackProbeStatus.Ok;
        }
    }
    info = TrackTagInfo { .. };
    cover_out.resize(0);
    return TrackRangeRequest { .. }, if st == etch::Status.NeedMore { TrackProbeStatus.NeedMore } else { TrackProbeStatus.Failed };
}

// Feeds the byte chunk requested by `TrackProbeStatus.NeedRange` to complete probing.
fn media_probe_track_tags_range<B>(
    ps:        TrackProbeSession&,
    chunk:     const u8[:],
    info:      TrackTagInfo&,
    cover_out: B&,
) -> TrackProbeStatus {
    var bag = etch::TagBag {};
    let st = ps.inner.feed_range(chunk, bag, ps.meta, cover_out);
    if st.ok() {
        tags_populate_from_etch(ps.meta, info, cover_out.len);
        guard info.found else {
            info = TrackTagInfo { .. };
            cover_out.resize(0);
            return TrackProbeStatus.Failed;
        }
        return TrackProbeStatus.Ok;
    }
    if st == etch::Status.NeedMore {
        return TrackProbeStatus.NeedMore;
    }
    info = TrackTagInfo { .. };
    cover_out.resize(0);
    return TrackProbeStatus.Failed;
}

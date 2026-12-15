// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: tags tests ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

fn push_be16<B>(out: B&, v: u16) {
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn push_be24<B>(out: B&, v: u32) {
    out.push(((v >> 16) & 0xFF) as! u8);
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

fn push_le32<B>(out: B&, v: u32) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
}

fn push_le64<B>(out: B&, v: u64) {
    for s in 8 {
        out.push(((v >> ((s as u64) * 8)) & 0xFF) as! u8);
    }
}

fn push_syncsafe<B>(out: B&, v: u32) {
    let enc, ok = kometa::id3v2_encode_synchsafe(v);
    assert(ok);
    out.append(enc[..]);
}

fn push_zeros<B>(out: B&, n: i64) {
    for _ in n {
        out.push(0);
    }
}

fn patch_be32(buf: u8[:], off: i64, v: u32) {
    buf[off] = ((v >> 24) & 0xFF) as! u8;
    buf[off + 1] = ((v >> 16) & 0xFF) as! u8;
    buf[off + 2] = ((v >> 8) & 0xFF) as! u8;
    buf[off + 3] = (v & 0xFF) as! u8;
}

fn patch_le32(buf: u8[:], off: i64, v: u32) {
    buf[off] = (v & 0xFF) as! u8;
    buf[off + 1] = ((v >> 8) & 0xFF) as! u8;
    buf[off + 2] = ((v >> 16) & 0xFF) as! u8;
    buf[off + 3] = ((v >> 24) & 0xFF) as! u8;
}

fn b64_encode<B>(src: const u8[:], out: B&) {
    let alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var i: i64 = 0;
    while i < src.len {
        let rem = src.len - i;
        let b0: u32 = src[i];
        let b1: u32 = if rem > 1 { src[i + 1] } else { 0 };
        let b2: u32 = if rem > 2 { src[i + 2] } else { 0 };
        let trip = (b0 << 16) | (b1 << 8) | b2;
        out.push(alpha[((trip >> 18) & 0x3F) as i64]);
        out.push(alpha[((trip >> 12) & 0x3F) as i64]);
        out.push(if rem > 1 { alpha[((trip >> 6) & 0x3F) as i64] } else { '=' });
        out.push(if rem > 2 { alpha[(trip & 0x3F) as i64] } else { '=' });
        i += 3;
    }
}

fn make_png_stub() -> u8[16] {
    return [0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1, 'I', 'H', 'D', 'R'];
}

fn make_jpeg_stub() -> u8[12] {
    return [0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 'J', 'F', 'I', 'F', 0, 1];
}

fn append_flac_picture_payload<B>(
    out:      B&,
    pic_type: u32,
    mime:     const u8[:],
    desc:     const u8[:],
    img:      const u8[:],
) {
    push_be32(out, pic_type);
    push_be32(out, mime.len as! u32);
    out.append(mime);
    push_be32(out, desc.len as! u32);
    out.append(desc);
    push_be32(out, 64);
    push_be32(out, 64);
    push_be32(out, 24);
    push_be32(out, 0);
    push_be32(out, img.len as! u32);
    out.append(img);
}

fn append_ogg_page<B>(
    out:     B&,
    flags:   u8,
    serial:  u32,
    seq:     u32,
    lacing:  const u8[:],
    payload: const u8[:],
) {
    let page_off = out.len;
    out.append("OggS");
    out.push(0);
    out.push(flags);
    push_le64(out, 0);
    push_le32(out, serial);
    push_le32(out, seq);
    let crc_off = out.len;
    push_le32(out, 0);
    out.push(lacing.len as! u8);
    out.append(lacing);
    out.append(payload);
    let crc = kometa::ogg_crc32(out[page_off..]);
    patch_le32(out[..], crc_off, crc);
}

fn append_id3v2_frame<B>(
    out:     B&,
    ver:     u8,
    fid:     const u8[:],
    payload: const u8[:],
) {
    out.append(fid);
    if ver == 2 {
        push_be24(out, payload.len as! u32);
    } else if ver == 3 {
        push_be32(out, payload.len as! u32);
        push_be16(out, 0);
    } else {
        push_syncsafe(out, payload.len as! u32);
        push_be16(out, 0);
    }
    out.append(payload);
}

fn test_id3v2_encodings_and_apic() {
    // 1. ID3v2.3 with CP1251 TIT2, UTF-16LE BOM TPE1, UTF-16BE TALB, TYER, TRCK, APIC + MP3 frame.
    var body: u8[..2048] = [];
    // TIT2: enc=0 (CP1251 "Привет")
    var tit2: u8[..64] = [0, 0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2];
    append_id3v2_frame(body, 3, "TIT2", tit2[..]);
    // TPE1: enc=1 (UTF-16LE BOM "Кино")
    var tpe1: u8[..64] = [
        1, 0xFF, 0xFE, 0x1A, 0x04, 0x38, 0x04, 0x3D, 0x04, 0x3E, 0x04,
    ];
    append_id3v2_frame(body, 3, "TPE1", tpe1[..]);
    // TPE2 fallback must NOT overwrite primary TPE1
    var tpe2: u8[..64] = [3];
    tpe2.append("FallbackArtist");
    append_id3v2_frame(body, 3, "TPE2", tpe2[..]);
    // TALB: enc=2 (UTF-16BE "Звезда") -> 0417 0432 0435 0437 0434 0430
    var talb: u8[..64] = [
        2, 0x04, 0x17, 0x04, 0x32, 0x04, 0x35, 0x04, 0x37, 0x04, 0x34, 0x04, 0x30,
    ];
    append_id3v2_frame(body, 3, "TALB", talb[..]);
    var tyer: u8[..16] = [3];
    tyer.append("1988");
    append_id3v2_frame(body, 3, "TYER", tyer[..]);
    var trck: u8[..16] = [3];
    trck.append("3/11");
    append_id3v2_frame(body, 3, "TRCK", trck[..]);

    let png = make_png_stub();
    var apic: u8[..128] = [0];
    apic.append("image/png");
    apic.push(0);
    apic.push(3);
    apic.push(0);
    apic.append(png[..]);
    append_id3v2_frame(body, 3, "APIC", apic[..]);

    var mp3: u8[..4096] = [];
    mp3.append("ID3");
    mp3.push(3);
    mp3.push(0);
    mp3.push(0);
    push_syncsafe(mp3, body.len as! u32);
    mp3.append(body[..]);
    // Valid MPEG-1 Layer III frame: 0xFF 0xFB 0x90 0x00 (128 kbps, 44100 Hz, Stereo) + 413 bytes.
    mp3.push(0xFF);
    mp3.push(0xFB);
    mp3.push(0x90);
    mp3.push(0x00);
    push_zeros(mp3, 413);
    var info = kometa::TrackTagInfo { .. };
    var cover: u8[..256] = [];
    assert(kometa::media_extract_track_tags(mp3[..], info, cover));
    assert(kometa::title_slice(info) == "Привет");
    assert(kometa::artist_slice(info) == "Кино");
    assert(kometa::album_slice(info) == "Звезда");
    assert(kometa::year_slice(info) == "1988");
    assert(info.track_num == 3);
    assert(info.sample_rate_hz == 44100);
    assert(info.channels == 2);
    assert(info.bitrate_kbps == 128);
    assert(info.has_cover);
    assert(info.cover_mime == kometa::TagCoverMime.Png);
    assert(cover[..] == png[..]);

    // 2. ID3v2.2 with 3-char PIC ("JPG") and TT2/TP1/TAL/TYE/TRK.
    var body22: u8[..512] = [];
    var tt2:    u8[..64]  = [0];
    tt2.append("V22Title");
    append_id3v2_frame(body22, 2, "TT2", tt2[..]);
    var tp1: u8[..64] = [0];
    tp1.append("V22Artist");
    append_id3v2_frame(body22, 2, "TP1", tp1[..]);
    var tal: u8[..64] = [0];
    tal.append("V22Album");
    append_id3v2_frame(body22, 2, "TAL", tal[..]);
    var tye: u8[..16] = [0];
    tye.append("1999");
    append_id3v2_frame(body22, 2, "TYE", tye[..]);
    var trk: u8[..16] = [0];
    trk.append("7");
    append_id3v2_frame(body22, 2, "TRK", trk[..]);
    let jpg = make_jpeg_stub();
    var pic22: u8[..128] = [0];
    pic22.append("JPG");
    pic22.push(3);
    pic22.push(0);
    pic22.append(jpg[..]);
    append_id3v2_frame(body22, 2, "PIC", pic22[..]);

    var id22: u8[..1024] = [];
    id22.append("ID3");
    id22.push(2);
    id22.push(0);
    id22.push(0);
    push_syncsafe(id22, body22.len as! u32);
    id22.append(body22[..]);
    assert(kometa::media_extract_track_tags(id22[..], info, cover));
    assert(kometa::title_slice(info) == "V22Title");
    assert(kometa::artist_slice(info) == "V22Artist");
    assert(kometa::album_slice(info) == "V22Album");
    assert(kometa::year_slice(info) == "1999");
    assert(info.track_num == 7);
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Jpeg);
    assert(cover[..] == jpg[..]);

    // 3. ID3v2.4 with UTF-8, TDRC, front-cover priority over non-front APIC, and non-synchsafe >127 frame.
    var body24: u8[..1024] = [];
    var tit_u8: u8[..200]  = [3];
    for _ in 135 {
        tit_u8.push('A');
    }
    // Intentionally encode v2.4 frame size using non-synchsafe BE32 (e.g. 136 = 0x88 has MSB set!).
    body24.append("TIT2");
    push_be32(body24, tit_u8.len as! u32);
    push_be16(body24, 0);
    body24.append(tit_u8[..]);

    var tdrc: u8[..32] = [3];
    tdrc.append("2024-05-01");
    append_id3v2_frame(body24, 4, "TDRC", tdrc[..]);

    var apic_back: u8[..64] = [0];
    apic_back.append("image/png");
    apic_back.push(0);
    apic_back.push(4); // Back cover
    apic_back.push(0);
    apic_back.append(png[..]);
    append_id3v2_frame(body24, 4, "APIC", apic_back[..]);

    var apic_front: u8[..64] = [0];
    apic_front.append("image/jpeg");
    apic_front.push(0);
    apic_front.push(3); // Front cover must win
    apic_front.push(0);
    apic_front.append(jpg[..]);
    append_id3v2_frame(body24, 4, "APIC", apic_front[..]);

    var id24: u8[..2048] = [];
    id24.append("ID3");
    id24.push(4);
    id24.push(0);
    id24.push(0);
    push_syncsafe(id24, body24.len as! u32);
    id24.append(body24[..]);
    assert(kometa::media_extract_track_tags(id24[..], info, cover));
    assert(info.title_len == 128);
    assert(kometa::year_slice(info) == "2024-05-01");
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Jpeg);
    assert(cover[..] == jpg[..]);
}

fn test_id3v1_and_flac() {
    // 1. MP3 frame + ID3v1.1 footer with CP1251 + space-padded fields + track marker.
    var raw: u8[..1024] = [];
    raw.push(0xFF);
    raw.push(0xFB);
    raw.push(0x90);
    raw.push(0x00);
    push_zeros(raw, 413);
    raw.append("TAG");
    // Title: "Трек" in CP1251 + 26 spaces
    raw.push(0xD2);
    raw.push(0xF0);
    raw.push(0xE5);
    raw.push(0xEA);
    for _ in 26 {
        raw.push(' ');
    }
    raw.append("ArtName");
    for _ in 23 {
        raw.push(' ');
    }
    raw.append("AlbName");
    push_zeros(raw, 23);
    raw.append("1995");
    push_zeros(raw, 28);
    raw.push(0); // ID3v1.1 marker
    raw.push(9); // Track 9
    raw.push(12); // Genre

    var info = kometa::TrackTagInfo { .. };
    var cover: u8[..256] = [];
    assert(kometa::media_extract_track_tags(raw[..], info, cover));
    assert(kometa::title_slice(info) == "Трек");
    assert(kometa::artist_slice(info) == "ArtName");
    assert(kometa::album_slice(info) == "AlbName");
    assert(kometa::year_slice(info) == "1995");
    assert(info.track_num == 9);
    assert(info.sample_rate_hz == 44100 && info.channels == 2 && info.bitrate_kbps == 128);

    // 2. Native FLAC with STREAMINFO (48kHz, 2ch, 24-bit), VORBIS_COMMENT, and PICTURE.
    var vc: u8[..256] = [];
    push_le32(vc, 4);
    vc.append("libF");
    push_le32(vc, 5);
    let kv1 = "TITLE=FlacSong";
    push_le32(vc, kv1.len as! u32);
    vc.append(kv1);
    let kv2 = "ARTIST=FlacArtist";
    push_le32(vc, kv2.len as! u32);
    vc.append(kv2);
    let kv3 = "ALBUM=FlacAlbum";
    push_le32(vc, kv3.len as! u32);
    vc.append(kv3);
    let kv4 = "DATE=2021";
    push_le32(vc, kv4.len as! u32);
    vc.append(kv4);
    let kv5 = "TRACKNUMBER=12/15";
    push_le32(vc, kv5.len as! u32);
    vc.append(kv5);

    let png = make_png_stub();
    var pic_blk: u8[..128] = [];
    append_flac_picture_payload(pic_blk, 3, "image/png", "cover", png[..]);

    var flac: u8[..1024] = [];
    flac.append("fLaC");
    // Block 0: STREAMINFO (34 bytes). 48000 Hz = 0x0BB80; ch=2 (1); bps=24 (23).
    // byte 10..12 = 0x0B, 0xB8, 0x02 (ch-1=1 -> 0x02, bps_hi=(23>>4)=1 -> 0x03)
    // byte 13 = (23 & 0xF) << 4 = 0x70
    flac.push(0);
    push_be24(flac, 34);
    var si: u8[34] = [0; 34];
    si[10] = 0x0B;
    si[11] = 0xB8;
    si[12] = 0x03;
    si[13] = 0x70;
    flac.append(si[..]);
    // Block 1: VORBIS_COMMENT (type 4)
    flac.push(4);
    push_be24(flac, vc.len as! u32);
    flac.append(vc[..]);
    // Block 2: PICTURE (type 6, last=0x80)
    flac.push(0x86);
    push_be24(flac, pic_blk.len as! u32);
    flac.append(pic_blk[..]);

    assert(kometa::media_extract_track_tags(flac[..], info, cover));
    assert(info.sample_rate_hz == 48000 && info.channels == 2 && info.bit_depth == 24);
    assert(kometa::title_slice(info) == "FlacSong");
    assert(kometa::artist_slice(info) == "FlacArtist");
    assert(kometa::album_slice(info) == "FlacAlbum");
    assert(kometa::year_slice(info) == "2021");
    assert(info.track_num == 12);
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Png);
    assert(cover[..] == png[..]);
}

fn append_ogg_vc_entry<B>(out: B&, kv: const u8[:]) {
    push_le32(out, kv.len as! u32);
    out.append(kv);
}

fn test_ogg_containers() {
    // 1. Ogg Opus with multi-page OpusTags + METADATA_BLOCK_PICTURE base64 spanning page boundary.
    var opus_head: u8[..32] = [];
    opus_head.append("OpusHead");
    opus_head.push(1);
    opus_head.push(2);
    push_le16(opus_head, 312);
    push_le32(opus_head, 48000);
    push_le16(opus_head, 0);
    opus_head.push(0);

    let jpg = make_jpeg_stub();
    var pic_raw: u8[..256] = [];
    append_flac_picture_payload(
        pic_raw,
        3,
        "image/jpeg",
        "multi-page-front-cover-description-padded-for-split",
        jpg[..],
    );
    var b64: u8[..512] = [];
    b64_encode(pic_raw[..], b64);
    var pic_kv: u8[..512] = [];
    pic_kv.append("METADATA_BLOCK_PICTURE=");
    pic_kv.append(b64[..]);

    var opus_tags: u8[..1024] = [];
    opus_tags.append("OpusTags");
    push_le32(opus_tags, 4);
    opus_tags.append("opus");
    push_le32(opus_tags, 5);
    append_ogg_vc_entry(opus_tags, "TITLE=OpusTitle");
    append_ogg_vc_entry(opus_tags, "ARTIST=OpusArtist");
    append_ogg_vc_entry(opus_tags, "ALBUM=OpusAlbum");
    append_ogg_vc_entry(opus_tags, "DATE=2025");
    append_ogg_vc_entry(opus_tags, pic_kv[..]);
    assert(opus_tags.len > 255 && opus_tags.len < 510);

    var ogg_opus: u8[..1536] = [];
    let l0: u8[1] = [opus_head.len as! u8];
    append_ogg_page(ogg_opus, kometa::OGG_FLAG_BOS, 0x11223344, 0, l0[..], opus_head[..]);
    let l1: u8[1] = [255];
    append_ogg_page(ogg_opus, 0, 0x11223344, 1, l1[..], opus_tags[..255]);
    let rem_len = (opus_tags.len - 255) as! u8;
    let l2: u8[1] = [rem_len];
    append_ogg_page(ogg_opus, kometa::OGG_FLAG_CONTINUED, 0x11223344, 2, l2[..], opus_tags[255..]);

    var info = kometa::TrackTagInfo { .. };
    var cover: u8[..256] = [];
    assert(kometa::media_extract_track_tags(ogg_opus[..], info, cover));
    assert(info.sample_rate_hz == 48000 && info.channels == 2);
    assert(kometa::title_slice(info) == "OpusTitle");
    assert(kometa::artist_slice(info) == "OpusArtist");
    assert(kometa::album_slice(info) == "OpusAlbum");
    assert(kometa::year_slice(info) == "2025");
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Jpeg);
    assert(cover[..] == jpg[..]);

    // 2. Ogg Vorbis (\x01vorbis + \x03vorbis).
    var v_id: u8[30] = [0; 30];
    v_id[0] = 1;
    v_id[1] = 'v';
    v_id[2] = 'o';
    v_id[3] = 'r';
    v_id[4] = 'b';
    v_id[5] = 'i';
    v_id[6] = 's';
    v_id[11] = 2; // 2 ch
    patch_le32(v_id[..], 12, 44100);
    patch_le32(v_id[..], 20, 192000); // nominal bitrate

    var v_cmt: u8[..256] = [];
    v_cmt.append("\x03vorbis");
    push_le32(v_cmt, 3);
    v_cmt.append("xip");
    push_le32(v_cmt, 2);
    append_ogg_vc_entry(v_cmt, "TITLE=VorbisTrack");
    append_ogg_vc_entry(v_cmt, "TRACKNUMBER=4");
    v_cmt.push(1); // framing bit

    var ogg_v: u8[..1024] = [];
    let lv0: u8[1] = [30];
    append_ogg_page(ogg_v, kometa::OGG_FLAG_BOS, 0x55667788, 0, lv0[..], v_id[..]);
    let lv1: u8[1] = [v_cmt.len as! u8];
    append_ogg_page(ogg_v, 0, 0x55667788, 1, lv1[..], v_cmt[..]);
    assert(kometa::media_extract_track_tags(ogg_v[..], info, cover));
    assert(info.sample_rate_hz == 44100 && info.channels == 2 && info.bitrate_kbps == 192);
    assert(kometa::title_slice(info) == "VorbisTrack");
    assert(info.track_num == 4);
}

fn test_ogg_flac() {
    var bos: u8[..64] = [];
    bos.append("\x7fFLAC");
    bos.push(1);
    bos.push(0);
    push_be16(bos, 2); // 2 extra metadata packets
    bos.append("fLaC");
    bos.push(0);
    push_be24(bos, 34);
    var si: u8[34] = [0; 34];
    si[10] = 0x0A;
    si[11] = 0xC4;
    si[12] = 0x42; // 44100 Hz, 2ch, 16-bit (bps-1=15 -> 0xF0 in byte 13)
    si[13] = 0xF0;
    bos.append(si[..]);

    var vc_pkt: u8[..128] = [];
    vc_pkt.push(4); // VORBIS_COMMENT
    push_be24(vc_pkt, 0); // filled below
    let vc_start = vc_pkt.len;
    push_le32(vc_pkt, 2);
    vc_pkt.append("ok");
    push_le32(vc_pkt, 2);
    append_ogg_vc_entry(vc_pkt, "TITLE=OggFlacTitle");
    append_ogg_vc_entry(vc_pkt, "ARTIST=OggFlacArtist");
    let vc_len = vc_pkt.len - vc_start;
    vc_pkt[1] = ((vc_len >> 16) & 0xFF) as! u8;
    vc_pkt[2] = ((vc_len >> 8) & 0xFF) as! u8;
    vc_pkt[3] = (vc_len & 0xFF) as! u8;

    let png = make_png_stub();
    var pic_pkt: u8[..128] = [];
    pic_pkt.push(0x86); // PICTURE + is_last
    push_be24(pic_pkt, 0);
    let pic_start = pic_pkt.len;
    append_flac_picture_payload(pic_pkt, 3, "image/png", "", png[..]);
    let pic_len = pic_pkt.len - pic_start;
    pic_pkt[1] = ((pic_len >> 16) & 0xFF) as! u8;
    pic_pkt[2] = ((pic_len >> 8) & 0xFF) as! u8;
    pic_pkt[3] = (pic_len & 0xFF) as! u8;

    var ogg_f: u8[..512] = [];
    let l0: u8[1] = [bos.len as! u8];
    append_ogg_page(ogg_f, kometa::OGG_FLAG_BOS, 0x99AABBCC, 0, l0[..], bos[..]);
    let l1: u8[1] = [vc_pkt.len as! u8];
    append_ogg_page(ogg_f, 0, 0x99AABBCC, 1, l1[..], vc_pkt[..]);
    let l2: u8[1] = [pic_pkt.len as! u8];
    append_ogg_page(ogg_f, 0, 0x99AABBCC, 2, l2[..], pic_pkt[..]);

    var info = kometa::TrackTagInfo { .. };
    var cover: u8[..256] = [];
    assert(kometa::media_extract_track_tags(ogg_f[..], info, cover));
    assert(info.sample_rate_hz == 44100 && info.channels == 2 && info.bit_depth == 16);
    assert(kometa::title_slice(info) == "OggFlacTitle");
    assert(kometa::artist_slice(info) == "OggFlacArtist");
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Png);
    assert(cover[..] == png[..]);
}

fn mp4_wrap_box<B>(out: B&, tag: const u8[:], body: const u8[:]) {
    push_be32(out, (8 + body.len) as! u32);
    out.append(tag);
    out.append(body);
}

fn mp4_wrap_ilst_data<B>(out: B&, atom: const u8[:], dtype: u32, payload: const u8[:]) {
    var dbox: u8[..256] = [];
    push_be32(dbox, (16 + payload.len) as! u32);
    dbox.append("data");
    push_be32(dbox, dtype);
    push_be32(dbox, 0);
    dbox.append(payload);
    mp4_wrap_box(out, atom, dbox[..]);
}

fn build_mp4_opus_m4a<B>(out: B&) {
    var ftyp_body: u8[..16] = [];
    ftyp_body.append("M4A ");
    push_be32(ftyp_body, 0);
    ftyp_body.append("isom");
    mp4_wrap_box(out, "ftyp", ftyp_body[..]);

    // Build trak -> mdia -> hdlr("soun") + minf -> stbl -> stsd -> Opus(dOps + btrt).
    var dops_body: u8[..16] = [];
    dops_body.push(0); // ver
    dops_body.push(2); // ch
    push_be16(dops_body, 312);
    push_be32(dops_body, 48000);
    push_be16(dops_body, 0);
    dops_body.push(0);
    var dops_box: u8[..32] = [];
    mp4_wrap_box(dops_box, "dOps", dops_body[..]);

    var btrt_body: u8[..16] = [];
    push_be32(btrt_body, 4096);
    push_be32(btrt_body, 160000);
    push_be32(btrt_body, 128000);
    var btrt_box: u8[..32] = [];
    mp4_wrap_box(btrt_box, "btrt", btrt_body[..]);

    var opus_entry: u8[..128] = [];
    push_zeros(opus_entry, 6);
    push_be16(opus_entry, 1); // data ref idx
    push_zeros(opus_entry, 8); // ver=0, rev, vendor
    push_be16(opus_entry, 2); // ch
    push_be16(opus_entry, 16); // sample size
    push_zeros(opus_entry, 4); // comp/pkt
    push_be32(opus_entry, 48000 << 16);
    opus_entry.append(dops_box[..]);
    opus_entry.append(btrt_box[..]);

    var stsd_body: u8[..256] = [];
    push_be32(stsd_body, 0);
    push_be32(stsd_body, 1);
    mp4_wrap_box(stsd_body, "Opus", opus_entry[..]);

    var stbl_body: u8[..256] = [];
    mp4_wrap_box(stbl_body, "stsd", stsd_body[..]);
    var minf_body: u8[..256] = [];
    mp4_wrap_box(minf_body, "stbl", stbl_body[..]);

    var hdlr_body: u8[..32] = [];
    push_zeros(hdlr_body, 8);
    hdlr_body.append("soun");
    push_zeros(hdlr_body, 12);

    var mdia_body: u8[..320] = [];
    mp4_wrap_box(mdia_body, "hdlr", hdlr_body[..]);
    mp4_wrap_box(mdia_body, "minf", minf_body[..]);
    var trak_body: u8[..340] = [];
    mp4_wrap_box(trak_body, "mdia", mdia_body[..]);

    // Build udta -> meta (FullBox 4B) -> ilst.
    var ilst_body: u8[..512] = [];
    mp4_wrap_ilst_data(ilst_body, "\xA9nam", 1, "M4aTitle");
    mp4_wrap_ilst_data(ilst_body, "aART", 1, "AlbumArtistFallback");
    mp4_wrap_ilst_data(ilst_body, "\xA9ART", 1, "PrimaryArtist");
    mp4_wrap_ilst_data(ilst_body, "\xA9alb", 1, "M4aAlbum");
    mp4_wrap_ilst_data(ilst_body, "\xA9day", 1, "2023");
    var trkn_val: u8[8] = [0, 0, 0, 5, 0, 12, 0, 0];
    mp4_wrap_ilst_data(ilst_body, "trkn", 0, trkn_val[..]);
    let jpg = make_jpeg_stub();
    mp4_wrap_ilst_data(ilst_body, "covr", 13, jpg[..]);

    var meta_body: u8[..600] = [];
    push_be32(meta_body, 0);
    mp4_wrap_box(meta_body, "ilst", ilst_body[..]);
    var udta_body: u8[..620] = [];
    mp4_wrap_box(udta_body, "meta", meta_body[..]);

    var moov_body: u8[..1024] = [];
    mp4_wrap_box(moov_body, "trak", trak_body[..]);
    mp4_wrap_box(moov_body, "udta", udta_body[..]);
    mp4_wrap_box(out, "moov", moov_body[..]);
}

fn test_mp4_and_wav() {
    var m4a: u8[..1536] = [];
    build_mp4_opus_m4a(m4a);

    var info = kometa::TrackTagInfo { .. };
    var cover: u8[..256] = [];
    assert(kometa::media_extract_track_tags(m4a[..], info, cover));
    assert(kometa::title_slice(info) == "M4aTitle");
    assert(kometa::artist_slice(info) == "PrimaryArtist");
    assert(kometa::album_slice(info) == "M4aAlbum");
    assert(kometa::year_slice(info) == "2023");
    assert(info.track_num == 5);
    assert(info.sample_rate_hz == 48000 && info.channels == 2 && info.bitrate_kbps == 128);
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Jpeg);
    assert(cover[..] == make_jpeg_stub()[..]);

    // MP4 with FLAC `dfLa` sample entry (96kHz, 2ch, 24-bit).
    var dfla_body: u8[..64] = [];
    push_be32(dfla_body, 0); // FullBox version/flags
    dfla_body.push(0x80); // last=1, type=0 (STREAMINFO)
    push_be24(dfla_body, 34);
    var si: u8[34] = [0; 34];
    si[0] = 0x10;
    si[1] = 0x00;
    si[2] = 0x10;
    si[3] = 0x00;
    // 96000 = 0x17700 -> [0x17, 0x70, 0x03], [0x70] -> 2ch, 24-bit
    si[10] = 0x17;
    si[11] = 0x70;
    si[12] = 0x03;
    si[13] = 0x70;
    dfla_body.append(si[..]);
    var dfla_box: u8[..80] = [];
    mp4_wrap_box(dfla_box, "dfLa", dfla_body[..]);

    var flac_entry: u8[..128] = [];
    push_zeros(flac_entry, 6);
    push_be16(flac_entry, 1);
    push_zeros(flac_entry, 8);
    push_be16(flac_entry, 2);
    push_be16(flac_entry, 24);
    push_zeros(flac_entry, 4);
    push_be32(flac_entry, 0);
    flac_entry.append(dfla_box[..]);

    var stsd2: u8[..160] = [];
    push_be32(stsd2, 0);
    push_be32(stsd2, 1);
    mp4_wrap_box(stsd2, "fLaC", flac_entry[..]);
    var stbl2: u8[..180] = [];
    mp4_wrap_box(stbl2, "stsd", stsd2[..]);
    var minf2: u8[..192] = [];
    mp4_wrap_box(minf2, "stbl", stbl2[..]);
    var hdlr2: u8[..32] = [];
    push_zeros(hdlr2, 8);
    hdlr2.append("soun");
    push_zeros(hdlr2, 12);
    var mdia2: u8[..240] = [];
    mp4_wrap_box(mdia2, "hdlr", hdlr2[..]);
    mp4_wrap_box(mdia2, "minf", minf2[..]);
    var trak2: u8[..260] = [];
    mp4_wrap_box(trak2, "mdia", mdia2[..]);
    var moov2: u8[..280] = [];
    mp4_wrap_box(moov2, "trak", trak2[..]);
    var ftyp2: u8[..32] = [];
    ftyp2.append("mp42");
    push_be32(ftyp2, 0);
    var mp4_flac: u8[..350] = [];
    mp4_wrap_box(mp4_flac, "ftyp", ftyp2[..]);
    mp4_wrap_box(mp4_flac, "moov", moov2[..]);

    assert(kometa::media_extract_track_tags(mp4_flac[..], info, cover));
    assert(info.sample_rate_hz == 96000 && info.channels == 2 && info.bit_depth == 24);
}

fn append_riff_chunk<B>(out: B&, cid: const u8[:], payload: const u8[:]) {
    out.append(cid);
    push_le32(out, payload.len as! u32);
    out.append(payload);
    if (payload.len & 1) != 0 {
        out.push(0);
    }
}

fn test_wav() {
    var list_body: u8[..256] = [];
    list_body.append("INFO");
    append_riff_chunk(list_body, "INAM", "WavListTitle\x00");
    append_riff_chunk(list_body, "IART", "WavArtist\x00");
    append_riff_chunk(list_body, "IPRD", "WavAlbum\x00");
    append_riff_chunk(list_body, "ICRD", "2020\x00");
    append_riff_chunk(list_body, "ITRK", "8\x00");

    // Embedded ID3v2.3 chunk with UTF-8 TIT2 override + PNG APIC.
    var id3_body: u8[..256] = [];
    var tit2:     u8[..64]  = [3];
    tit2.append("WavId3Override");
    append_id3v2_frame(id3_body, 3, "TIT2", tit2[..]);
    let png = make_png_stub();
    var apic: u8[..64] = [0];
    apic.append("image/png");
    apic.push(0);
    apic.push(3);
    apic.push(0);
    apic.append(png[..]);
    append_id3v2_frame(id3_body, 3, "APIC", apic[..]);

    var id3_chunk: u8[..300] = [];
    id3_chunk.append("ID3");
    id3_chunk.push(3);
    id3_chunk.push(0);
    id3_chunk.push(0);
    push_syncsafe(id3_chunk, id3_body.len as! u32);
    id3_chunk.append(id3_body[..]);

    var fmt: u8[..16] = [];
    push_le16(fmt, 1); // PCM
    push_le16(fmt, 2); // 2 ch
    push_le32(fmt, 48000);
    push_le32(fmt, 192000); // byte_rate -> 1536 kbps
    push_le16(fmt, 4);
    push_le16(fmt, 16);

    var wav: u8[..1024] = [];
    wav.append("RIFF");
    let riff_sz_off = wav.len;
    push_le32(wav, 0);
    wav.append("WAVE");
    append_riff_chunk(wav, "fmt ", fmt[..]);
    append_riff_chunk(wav, "LIST", list_body[..]);
    append_riff_chunk(wav, "id3 ", id3_chunk[..]);
    patch_le32(wav[..], riff_sz_off, (wav.len - 8) as! u32);

    var info = kometa::TrackTagInfo { .. };
    var cover: u8[..256] = [];
    assert(kometa::media_extract_track_tags(wav[..], info, cover));
    assert(info.sample_rate_hz == 48000 && info.channels == 2 && info.bit_depth == 16 && info.bitrate_kbps == 1536);
    assert(kometa::title_slice(info) == "WavId3Override");
    assert(kometa::artist_slice(info) == "WavArtist");
    assert(kometa::album_slice(info) == "WavAlbum");
    assert(kometa::year_slice(info) == "2020");
    assert(info.track_num == 8);
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Png);
    assert(cover[..] == png[..]);
}

fn test_cover_cap_and_malformed() {
    // Cover exceeding cover_out.cap must NEVER clobber text/audio fields.
    var m4a: u8[..1536] = [];
    build_mp4_opus_m4a(m4a);

    var info = kometa::TrackTagInfo { .. };
    var tiny_cover: u8[..4] = [];
    assert(kometa::media_extract_track_tags(m4a[..], info, tiny_cover));
    assert(!info.has_cover);
    assert(info.cover_mime == kometa::TagCoverMime.None);
    assert(tiny_cover.len == 0);
    assert(kometa::title_slice(info) == "M4aTitle");
    assert(kometa::artist_slice(info) == "PrimaryArtist");
    assert(info.sample_rate_hz == 48000 && info.channels == 2);

    // ID3v2.3 unsync APIC (0xFF 0x00 -> 0xFF) + cover overflow on ID3v2.
    var unsync_body: u8[..256] = [];
    var utit:        u8[..32]  = [3];
    utit.append("UnsyncSong");
    append_id3v2_frame(unsync_body, 3, "TIT2", utit[..]);
    var uapic: u8[..64] = [0];
    uapic.append("image/jpeg");
    uapic.push(0);
    uapic.push(3);
    uapic.push(0);
    // Unsynced JPEG SOI+APP0: 0xFF 0x00 0xD8 0xFF 0x00 0xE0 0x00 0x10 'J' 'F' 'I' 'F' 0x00 0x01
    let raw_unsync_jpg: u8[14] = [0xFF, 0x00, 0xD8, 0xFF, 0x00, 0xE0, 0, 16, 'J', 'F', 'I', 'F', 0, 1];
    uapic.append(raw_unsync_jpg[..]);
    append_id3v2_frame(unsync_body, 3, "APIC", uapic[..]);
    var uid3: u8[..512] = [];
    uid3.append("ID3");
    uid3.push(3);
    uid3.push(0);
    uid3.push(0x80); // unsync flag
    push_syncsafe(uid3, unsync_body.len as! u32);
    uid3.append(unsync_body[..]);
    var ucov: u8[..64] = [];
    assert(kometa::media_extract_track_tags(uid3[..], info, ucov));
    assert(kometa::title_slice(info) == "UnsyncSong");
    assert(info.has_cover && info.cover_mime == kometa::TagCoverMime.Jpeg);
    assert(ucov[..] == make_jpeg_stub()[..]);
    assert(kometa::media_extract_track_tags(uid3[..], info, tiny_cover));
    assert(!info.has_cover && kometa::title_slice(info) == "UnsyncSong");

    // Truncated / malformed inputs must not panic or return true with junk.
    var cover: u8[..256] = [];
    assert(!kometa::media_extract_track_tags("", info, cover));
    assert(!info.found && !info.has_cover);

    let short3: u8[3] = ['I', 'D', '3'];
    assert(!kometa::media_extract_track_tags(short3[..], info, cover));

    let bad_magic = "NOT_AUDIO_DATA_AT_ALL_1234567890";
    assert(!kometa::media_extract_track_tags(bad_magic, info, cover));

    // Truncated ID3v2 header / truncated frame payload
    let trunc_id3: u8[14] = ['I', 'D', '3', 3, 0, 0, 0, 0, 0, 40, 'T', 'I', 'T', '2'];
    assert(!kometa::media_extract_track_tags(trunc_id3[..], info, cover));

    // Truncated FLAC block length
    let trunc_flac: u8[10] = ['f', 'L', 'a', 'C', 0, 0, 0, 34, 0, 0];
    assert(!kometa::media_extract_track_tags(trunc_flac[..], info, cover));

    // Corrupted OggS page with bad CRC
    var bad_ogg: u8[32] = [0; 32];
    bad_ogg[0] = 'O';
    bad_ogg[1] = 'g';
    bad_ogg[2] = 'g';
    bad_ogg[3] = 'S';
    assert(!kometa::media_extract_track_tags(bad_ogg[..], info, cover));

    // Truncated RIFF/WAVE chunk
    let trunc_wav: u8[16] = ['R', 'I', 'F', 'F', 100, 0, 0, 0, 'W', 'A', 'V', 'E', 'f', 'm', 't', ' '];
    assert(!kometa::media_extract_track_tags(trunc_wav[..], info, cover));
}

fn main() {
    test_id3v2_encodings_and_apic();
    test_id3v1_and_flac();
    test_ogg_containers();
    test_ogg_flac();
    test_mp4_and_wav();
    test_cover_cap_and_malformed();
    print("tags tests ok\n");
}

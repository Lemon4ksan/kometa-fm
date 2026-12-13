// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose Ogg FLAC decoder (Xiph Ogg FLAC 1.0 mapping + RFC 9639 FLAC frames).
// Zero heap allocations, zero external dependencies, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;
import .ogg_packet;
import .flac;

// Stateful zero-allocation Ogg FLAC streaming decoder.
struct OggFlacDecoder {
    ogg:            OggPacketReader = OggPacketReader { .. },
    flac:           FlacDecoder     = FlacDecoder { .. },
    header_packets: u16             = 0,
    headers_parsed: bool            = false,
}

// Resets both Ogg packet reassembly and FLAC stream state.
fn reset(dec: OggFlacDecoder&) {
    dec.ogg.reset();
    dec.flac = FlacDecoder { .. };
    dec.header_packets = 0;
    dec.headers_parsed = false;
}

// Parses the Ogg FLAC BOS mapping header (`0x7F "FLAC"`) and trailing metadata packets
// (such as VorbisComment) so subsequent calls decode audio frames directly.
//
// Example:
//   var dec = OggFlacDecoder { .. };
//   let err = dec.parse_headers(ogg_bytes);
fn parse_headers(dec: OggFlacDecoder&, src: const u8[:]) -> CodecError {
    dec.reset();
    let pkt, err = dec.ogg.next_packet(src);
    if !err.ok() {
        return err;
    }
    // Ogg FLAC 1.0 BOS packet: 0x7F "FLAC" (5) + major (1) + minor (1) + header_count (2) + "fLaC" (4) + STREAMINFO (38) = 51 bytes.
    guard pkt.len >= 51 && pkt.len <= dec.ogg.pkt_buf.len else { return CodecError.InvalidHeader; }
    let p = dec.ogg.pkt_buf[..pkt.len];
    guard p.len >= 51 else { return CodecError.InvalidHeader; }
    guard p[0] == 0x7F && p[1] == 'F' && p[2] == 'L' && p[3] == 'A' && p[4] == 'C' else {
        return CodecError.InvalidMagic;
    }
    guard p[5] == 1 && p[6] == 0 else { return CodecError.UnsupportedFormat; }
    dec.header_packets = codec_read_be_u16(p, 7);

    // Parse embedded `"fLaC" + STREAMINFO` starting at byte 9 via `FlacDecoder.parse_stream_header`.
    // Ensure the embedded STREAMINFO block is marked last-metadata for the native parser if needed.
    var hdr_copy: u8[42] = [0; 42];
    for i in 42 {
        hdr_copy[i] = p[9 + i];
    }
    hdr_copy[4] |= 0x80;
    let _, ferr = dec.flac.parse_stream_header(hdr_copy[..]);
    if !ferr.ok() {
        return ferr;
    }

    // Skip any additional metadata packets (VorbisComment, Seektable, Padding, Picture).
    var skipped: i64 = 0;
    let expected: i64 = dec.header_packets;
    loop {
        if expected > 0 && skipped >= expected {
            break;
        }
        // Peek/consume metadata packets: FLAC metadata packets never start with 0xFF 0xF8/0xF9 sync.
        let saved_byte_pos = dec.ogg.byte_pos;
        let saved_page_off = dec.ogg.page_off;
        let saved_hdr_len = dec.ogg.page_hdr_len;
        let saved_tot_len = dec.ogg.page_total_len;
        let saved_seg_cnt = dec.ogg.page_seg_count;
        let saved_seg_idx = dec.ogg.page_seg_idx;
        let saved_body_pos = dec.ogg.page_body_pos;
        let saved_flags = dec.ogg.page_flags;
        let saved_granule = dec.ogg.page_granule;
        let saved_serial = dec.ogg.page_serial;
        let saved_have = dec.ogg.have_page;

        let mpkt, merr = dec.ogg.next_packet(src);
        if !merr.ok() {
            return merr;
        }
        let mp = dec.ogg.pkt_buf[..mpkt.len];
        // If `header_packets == 0` (unspecified count) and we hit a FLAC audio sync word, rewind.
        if expected == 0 && mpkt.len >= 2 && mp[0] == 0xFF && (mp[1] & 0xFE) == 0xF8 {
            dec.ogg.byte_pos = saved_byte_pos;
            dec.ogg.page_off = saved_page_off;
            dec.ogg.page_hdr_len = saved_hdr_len;
            dec.ogg.page_total_len = saved_tot_len;
            dec.ogg.page_seg_count = saved_seg_cnt;
            dec.ogg.page_seg_idx = saved_seg_idx;
            dec.ogg.page_body_pos = saved_body_pos;
            dec.ogg.page_flags = saved_flags;
            dec.ogg.page_granule = saved_granule;
            dec.ogg.page_serial = saved_serial;
            dec.ogg.have_page = saved_have;
            break;
        }
        skipped += 1;
        let is_last = mpkt.len >= 1 && (mp[0] & 0x80) != 0;
        if expected == 0 && is_last {
            break;
        }
    }

    dec.ogg.data_start_pos = dec.ogg.safe_discard_pos();
    dec.headers_parsed = true;
    return CodecError.None;
}

// Seeks inside an Ogg FLAC stream to the Ogg page containing `target_frame`.
// Returns `(page_start_granule, err)`.
//
// Example:
//   let start_gran, err = dec.seek_to_frame(ogg_bytes, 44100);
fn seek_to_frame(dec: OggFlacDecoder&, src: const u8[:], target_frame: u64) -> u64, CodecError {
    guard dec.headers_parsed else { return 0, CodecError.InvalidHeader; }
    var target = target_frame;
    if dec.flac.stream_info.total_samples > 0 && target > dec.flac.stream_info.total_samples {
        target = dec.flac.stream_info.total_samples;
    }
    return ogg_seek_granule(dec.ogg, src, target);
}

// Returns the parsed `AudioStreamInfo` with `AudioFormat.OggFlac`.
fn to_audio_info(dec: const OggFlacDecoder&) -> AudioStreamInfo {
    var info = dec.flac.stream_info.to_audio_info();
    info.format = AudioFormat.OggFlac;
    return info;
}

// Decodes the next Ogg FLAC audio packet into interleaved `i32` samples.
fn decode_packet_i32(dec: OggFlacDecoder&, src: const u8[:], out_pcm: i32[:]) -> DecodeResult {
    guard dec.headers_parsed else { return DecodeResult { err: CodecError.InvalidHeader }; }
    let pkt, err = dec.ogg.next_packet(src);
    if !err.ok() {
        return DecodeResult { err: err };
    }
    return dec.flac.decode_frame_i32(dec.ogg.pkt_buf[..pkt.len], out_pcm);
}

// Decodes the next Ogg FLAC audio packet into normalized interleaved `f32` samples in `[-1.0, 1.0]`.
fn decode_packet_f32(dec: OggFlacDecoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard dec.headers_parsed else { return DecodeResult { err: CodecError.InvalidHeader }; }
    let pkt, err = dec.ogg.next_packet(src);
    if !err.ok() {
        return DecodeResult { err: err };
    }
    return dec.flac.decode_frame_f32(dec.ogg.pkt_buf[..pkt.len], out_pcm);
}

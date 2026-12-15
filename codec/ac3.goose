// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose ATSC A/52A (AC-3) & A/52B (E-AC-3 / Dolby Digital Plus) audio decoder.
// Freestanding (`x86_64`, `arm64`, `wasm32`): zero heap allocations, zero libm, UFCS method API.
namespace kometa_codec;

import std;
import binary;
import .types;
import .bitreader;
import .ac3_tables;

const AC3_SYNC_WORD:         u16 = 0x0B77;
const AC3_SYNC_HI:           u8  = 0x0B;
const AC3_SYNC_LO:           u8  = 0x77;
const AC3_MIN_HEADER_BYTES:  i64 = 8;
const AC3_MAX_CHANNELS:      i64 = 8;
const AC3_BLOCK_SAMPLES:     i64 = 256;
const AC3_MAX_BLOCKS:        i64 = 6;
const AC3_MAX_FRAME_SAMPLES: i64 = 1536;
const AC3_DITH_LFSR_INIT:    u32 = 0;

// E-AC-3 bitstream substream classification (`strmtyp`).
enum Ac3StreamType {
    Independent,
    Dependent,
    Ac3Convert,
    Reserved,
}

// Parsed AC-3 / E-AC-3 syncframe header metadata (`SyncInfo` + `BSI`).
struct Ac3Header {
    frame_bytes:       i64           = 0,
    words:             i64           = 0,
    sample_rate:       u32           = 0,
    channels:          u8            = 0,
    fbw_channels:      u8            = 0,
    acmod:             u8            = 0,
    lfe_on:            bool          = false,
    bsid:              u8            = 0,
    bsmod:             u8            = 0,
    stream_type:       Ac3StreamType = Ac3StreamType.Independent,
    substream_id:      u8            = 0,
    num_blocks:        i64           = 6,
    fscod:             u8            = 0,
    fscod2:            u8            = 0,
    sr_shift:          u8            = 0,
    bitrate_kbps:      u32           = 0,
    dialnorm:          i8            = -31,
    dialnorm2:         i8            = -31,
    has_compr:         bool          = false,
    compr:             u8            = 0,
    has_compr2:        bool          = false,
    compr2:            u8            = 0,
    cmixlev:           u8            = 0,
    surmixlev:         u8            = 0,
    dsurmod:           u8            = 0,
    has_channel_map:   bool          = false,
    channel_map:       u16           = 0,
    is_eac3:           bool          = false,
    eac3_expstr_ac3:   bool          = false,
    samples_per_frame: i64           = 1536,
    header_bits:       i64           = 0,
}

// Computes MSB-first ATSC A/52 CRC-16 (`0x8005` generator polynomial) over `src`.
//
// Example:
//   let crc = ac3_crc16(frame[2..frame_bytes], 0); // == 0 on valid frames
checkfree fn ac3_crc16(src: const u8[:], init: u16) -> u16 {
    var crc: u16 = init;
    let n = src.len;
    var i: i64 = 0;
    while i + 8 <= n {
        let x0: u8 = ((crc >> 8) as! u8) ^ src[i];
        let x1: u8 = (crc as! u8) ^ src[i + 1];
        crc = AC3_CRC16_T7[x0] ^ AC3_CRC16_T6[x1] ^ AC3_CRC16_T5[src[i + 2]] ^ AC3_CRC16_T4[src[i + 3]] ^
              AC3_CRC16_T3[src[i + 4]] ^ AC3_CRC16_T2[src[i + 5]] ^ AC3_CRC16_T1[src[i + 6]] ^ AC3_CRC16_TAB[src[i + 7]];
        i += 8;
    }
    while i + 4 <= n {
        let x0: u8 = ((crc >> 8) as! u8) ^ src[i];
        let x1: u8 = (crc as! u8) ^ src[i + 1];
        crc = AC3_CRC16_T3[x0] ^ AC3_CRC16_T2[x1] ^ AC3_CRC16_T1[src[i + 2]] ^ AC3_CRC16_TAB[src[i + 3]];
        i += 4;
    }
    while i < n {
        let hi:  u8 = (crc >> 8) as! u8;
        let idx: u8 = hi ^ src[i];
        crc = (crc << 8) ^ AC3_CRC16_TAB[idx];
        i += 1;
    }
    return crc;
}

// Verifies AC-3 (`crc1` + `crc2`) or E-AC-3 (`crc2`) syncframe integrity over `frame`.
fn ac3_verify_crc(frame: const u8[:], hdr: const Ac3Header&) -> bool {
    guard hdr.frame_bytes >= AC3_MIN_HEADER_BYTES && frame.len >= hdr.frame_bytes else {
        return false;
    }
    var off: i64 = 2;
    if !hdr.is_eac3 {
        let c1_words = (hdr.words >> 1) + (hdr.words >> 3);
        let c1_bytes = c1_words * 2;
        if c1_bytes > 2 && c1_bytes <= hdr.frame_bytes {
            if ac3_crc16(frame[2..c1_bytes], 0) != 0 {
                return false;
            }
            off = c1_bytes;
        }
    }
    guard off >= 0 && off <= hdr.frame_bytes else { return false; }
    return ac3_crc16(frame[off..hdr.frame_bytes], 0) == 0;
}

inline fn br_bit_pos(r: const BitReader&) -> i64 {
    return r.byte_pos * 8 - r.bit_count;
}

// Reads `n` bits (`1 <= n < 32`) MSB-first inlined, returning `-1` on stream underflow.
inline fn ac3_read_bits(br: BitReader&, src: const u8[:], n: i32) -> i32 {
    guard n > 0 && n < 32 else { return -1; }
    if br.bit_count < n {
        br.refill(src);
        if br.bit_count < n {
            return -1;
        }
    }
    let val = (br.bit_buf >> ((64 - n) as! u64)) as! i32;
    br.bit_buf <<= (n as! u64);
    br.bit_count -= n;
    return val;
}

// Skips `n` bits (`0 <= n <= 65536`) in `r`, returning false on stream underflow.
fn br_skip_bits(r: BitReader&, src: const u8[:], n: i64) -> bool {
    var rem = n;
    guard rem >= 0 else { return false; }
    while rem > 32 {
        let _, ok = r.read_u32(src, 32);
        guard ok else { return false; }
        rem -= 32;
    }
    if rem > 0 {
        let _, ok = r.read_u32(src, rem as! i32);
        guard ok else { return false; }
    }
    return true;
}

// Parses one AC-3 (`bsid <= 10`) or E-AC-3 (`11 <= bsid <= 16`) syncframe header + BSI.
// Advances only a temporary BitReader and never touches decoder state on error.
//
// Example:
//   let hdr, err = ac3_parse_header(src);
fn ac3_parse_header_with_br(src: const u8[:], out_br: BitReader&) -> Ac3Header, CodecError {
    guard src.len >= AC3_MIN_HEADER_BYTES else {
        return Ac3Header { .. }, CodecError.NeedMoreInput;
    }
    guard src[0] == AC3_SYNC_HI && src[1] == AC3_SYNC_LO else {
        return Ac3Header { .. }, CodecError.InvalidMagic;
    }

    var br = BitReader {};
    guard ac3_read_bits(br, src, 16) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }

    let bsid_peek: u8 = src[5] >> 3;
    var hdr = Ac3Header { bsid: bsid_peek };

    if bsid_peek <= 10 {
        let crc1 = ac3_read_bits(br, src, 16);
        let fscod = ac3_read_bits(br, src, 2);
        let frmsizecod = ac3_read_bits(br, src, 6);
        let bsid = ac3_read_bits(br, src, 5);
        let bsmod = ac3_read_bits(br, src, 3);
        let acmod = ac3_read_bits(br, src, 3);
        guard crc1 >= 0 && fscod >= 0 && frmsizecod >= 0 && bsid >= 0 && bsmod >= 0 && acmod >= 0 else {
            return Ac3Header { .. }, CodecError.NeedMoreInput;
        }
        guard fscod < 3 else { return Ac3Header { .. }, CodecError.UnsupportedSampleRate; }
        guard frmsizecod < 38 else { return Ac3Header { .. }, CodecError.InvalidHeader; }

        let words:    i64 = AC3_FRAME_SIZE_TAB[(frmsizecod as i64) * 3 + fscod];
        let sr_shift: u8  = if bsid > 8 { (bsid - 8) as! u8 } else { 0 };
        let sr = AC3_SAMPLE_RATES[fscod] >> sr_shift;
        let br_idx: i64 = frmsizecod >> 1;
        let kbps = (AC3_BITRATES_KBPS[br_idx] as u32) >> sr_shift;

        var cmix: u8 = 0;
        var smix: u8 = 0;
        var dsur: u8 = 0;
        if (acmod & 1) != 0 && acmod != 1 {
            let v = ac3_read_bits(br, src, 2);
            guard v >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            cmix = v as! u8;
        }
        if (acmod & 4) != 0 {
            let v = ac3_read_bits(br, src, 2);
            guard v >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            smix = v as! u8;
        }
        if acmod == 2 {
            let v = ac3_read_bits(br, src, 2);
            guard v >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            dsur = v as! u8;
        }
        let lfe = ac3_read_bits(br, src, 1);
        let dn1 = ac3_read_bits(br, src, 5);
        guard lfe >= 0 && dn1 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }

        var has_c1 = false;
        var c1: u8 = 0;
        let ce1 = ac3_read_bits(br, src, 1);
        guard ce1 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if ce1 != 0 {
            let v = ac3_read_bits(br, src, 8);
            guard v >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            has_c1 = true;
            c1 = v as! u8;
        }
        let le1 = ac3_read_bits(br, src, 1);
        guard le1 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if le1 != 0 {
            guard ac3_read_bits(br, src, 8) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }
        let ae1 = ac3_read_bits(br, src, 1);
        guard ae1 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if ae1 != 0 {
            guard ac3_read_bits(br, src, 7) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }

        var dn2: i32 = dn1;
        var has_c2 = false;
        var c2: u8 = 0;
        if acmod == 0 {
            let vdn = ac3_read_bits(br, src, 5);
            let ce2 = ac3_read_bits(br, src, 1);
            guard vdn >= 0 && ce2 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            dn2 = vdn;
            if ce2 != 0 {
                let v = ac3_read_bits(br, src, 8);
                guard v >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                has_c2 = true;
                c2 = v as! u8;
            }
            let le2 = ac3_read_bits(br, src, 1);
            guard le2 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if le2 != 0 {
                guard ac3_read_bits(br, src, 8) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            }
            let ae2 = ac3_read_bits(br, src, 1);
            guard ae2 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if ae2 != 0 {
                guard ac3_read_bits(br, src, 7) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            }
        }
        guard ac3_read_bits(br, src, 2) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; } // copy/orig
        let tc1e = ac3_read_bits(br, src, 1);
        guard tc1e >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if tc1e != 0 {
            guard ac3_read_bits(br, src, 14) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }
        let tc2e = ac3_read_bits(br, src, 1);
        guard tc2e >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if tc2e != 0 {
            guard ac3_read_bits(br, src, 14) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }
        let addbsie = ac3_read_bits(br, src, 1);
        guard addbsie >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if addbsie != 0 {
            let ablen = ac3_read_bits(br, src, 6);
            guard ablen >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            guard br_skip_bits(br, src, ((ablen as i64) + 1) * 8) else {
                return Ac3Header { .. }, CodecError.NeedMoreInput;
            }
        }

        let fbw = AC3_NFCHANS[acmod & 7];
        hdr.frame_bytes = words * 2;
        hdr.words = words;
        hdr.sample_rate = sr;
        hdr.fbw_channels = fbw;
        hdr.channels = fbw + (lfe as! u8);
        hdr.acmod = acmod as! u8;
        hdr.lfe_on = lfe != 0;
        hdr.bsid = bsid as! u8;
        hdr.bsmod = bsmod as! u8;
        hdr.stream_type = Ac3StreamType.Independent;
        hdr.num_blocks = 6;
        hdr.fscod = fscod as! u8;
        hdr.sr_shift = sr_shift;
        hdr.bitrate_kbps = kbps;
        hdr.dialnorm = -(dn1 as! i8);
        hdr.dialnorm2 = -(dn2 as! i8);
        hdr.has_compr = has_c1;
        hdr.compr = c1;
        hdr.has_compr2 = has_c2;
        hdr.compr2 = c2;
        hdr.cmixlev = cmix;
        hdr.surmixlev = smix;
        hdr.dsurmod = dsur;
        hdr.is_eac3 = false;
        hdr.samples_per_frame = 1536;
        hdr.header_bits = br_bit_pos(br);
        out_br = br;
        return hdr, CodecError.None;
    }

    guard bsid_peek >= 11 && bsid_peek <= 16 else {
        return Ac3Header { .. }, CodecError.UnsupportedFormat;
    }

    // E-AC-3 (A/52B) header + BSI parsing
    let strmtyp = ac3_read_bits(br, src, 2);
    let sub_id = ac3_read_bits(br, src, 3);
    let frmsiz = ac3_read_bits(br, src, 11);
    let fscod = ac3_read_bits(br, src, 2);
    guard strmtyp >= 0 && sub_id >= 0 && frmsiz >= 0 && fscod >= 0 else {
        return Ac3Header { .. }, CodecError.NeedMoreInput;
    }
    guard strmtyp != 3 else { return Ac3Header { .. }, CodecError.ReservedField; }

    var numblkscod: i32 = 3;
    var fscod2:     i32 = 0;
    var sr:         u32 = 0;
    var sr_shift:   u8  = 0;
    var eff_fscod:  u8  = fscod as! u8;
    if fscod == 3 {
        let f2 = ac3_read_bits(br, src, 2);
        guard f2 >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        guard f2 < 3 else { return Ac3Header { .. }, CodecError.UnsupportedSampleRate; }
        fscod2 = f2;
        sr = EAC3_HALF_RATES[f2];
        sr_shift = 1;
        eff_fscod = f2 as! u8;
    } else {
        let nb = ac3_read_bits(br, src, 2);
        guard nb >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        numblkscod = nb;
        sr = AC3_SAMPLE_RATES[fscod & 3];
    }

    let acmod = ac3_read_bits(br, src, 3);
    let lfe = ac3_read_bits(br, src, 1);
    let bsid = ac3_read_bits(br, src, 5);
    guard acmod >= 0 && lfe >= 0 && bsid >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }

    let num_blks: i64 = EAC3_NUM_BLOCKS[numblkscod & 3];
    let n_dn:     i64 = if acmod == 0 { 2 } else { 1 };
    var dn1: i32 = 31;
    var dn2: i32 = 31;
    var has_c1 = false;
    var c1: u8 = 0;
    var has_c2 = false;
    var c2: u8 = 0;
    for i in n_dn {
        let dn = ac3_read_bits(br, src, 5);
        let ce = ac3_read_bits(br, src, 1);
        guard dn >= 0 && ce >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if i == 0 { dn1 = dn; } else { dn2 = dn; }
        if ce != 0 {
            let cv = ac3_read_bits(br, src, 8);
            guard cv >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if i == 0 { has_c1 = true; c1 = cv as! u8; } else { has_c2 = true; c2 = cv as! u8; }
        }
    }

    var has_cmap = false;
    var cmap: u16 = 0;
    if strmtyp == 1 {
        let cme = ac3_read_bits(br, src, 1);
        guard cme >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if cme != 0 {
            let cmv = ac3_read_bits(br, src, 16);
            guard cmv >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            has_cmap = true;
            cmap = cmv as! u16;
        }
    }

    // ATSC A/52 Annex E Table E.2 defaults when `mixmdate == 0`: Lo/Ro center = -4.5 dB (5), surround = -6.0 dB (6).
    var cmix: u8 = 5;
    var smix: u8 = 6;
    let mixe = ac3_read_bits(br, src, 1);
    guard mixe >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
    if mixe != 0 {
        if acmod > 2 {
            guard ac3_read_bits(br, src, 2) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if (acmod & 1) != 0 {
                let d0 = ac3_read_bits(br, src, 3);
                let cl = ac3_read_bits(br, src, 3);
                guard d0 >= 0 && cl >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                cmix = cl as! u8;
            }
            if (acmod & 4) != 0 {
                let d0 = ac3_read_bits(br, src, 3);
                let sl = ac3_read_bits(br, src, 3);
                guard d0 >= 0 && sl >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                smix = sl as! u8;
            }
        }
        if lfe != 0 {
            let lm = ac3_read_bits(br, src, 1);
            guard lm >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if lm != 0 {
                guard ac3_read_bits(br, src, 5) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            }
        }
        if strmtyp == 0 {
            for _ in n_dn {
                let pg = ac3_read_bits(br, src, 1);
                guard pg >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                if pg != 0 {
                    guard ac3_read_bits(br, src, 6) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                }
            }
            let epg = ac3_read_bits(br, src, 1);
            guard epg >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if epg != 0 {
                guard ac3_read_bits(br, src, 6) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            }
            let md = ac3_read_bits(br, src, 2);
            guard md >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if md == 1 {
                guard ac3_read_bits(br, src, 5) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            } else if md == 2 {
                guard ac3_read_bits(br, src, 12) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            } else if md == 3 {
                let mlen = ac3_read_bits(br, src, 5);
                guard mlen >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                guard br_skip_bits(br, src, ((mlen as i64) + 2) * 8) else {
                    return Ac3Header { .. }, CodecError.NeedMoreInput;
                }
            }
            if acmod < 2 {
                for _ in n_dn {
                    let pe = ac3_read_bits(br, src, 1);
                    guard pe >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                    if pe != 0 {
                        guard ac3_read_bits(br, src, 14) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                    }
                }
            }
            let fmc = ac3_read_bits(br, src, 1);
            guard fmc >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if fmc != 0 {
                for _ in num_blks {
                    var has_cfg = num_blks == 1;
                    if !has_cfg {
                        let bcfg = ac3_read_bits(br, src, 1);
                        guard bcfg >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                        has_cfg = bcfg != 0;
                    }
                    if has_cfg {
                        guard ac3_read_bits(br, src, 5) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
                    }
                }
            }
        }
    }

    var bsmod: u8 = 0;
    var dsur:  u8 = 0;
    let infe = ac3_read_bits(br, src, 1);
    guard infe >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
    if infe != 0 {
        let bm = ac3_read_bits(br, src, 3);
        guard bm >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        bsmod = bm as! u8;
        guard ac3_read_bits(br, src, 2) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        if acmod == 2 {
            let ds = ac3_read_bits(br, src, 2);
            guard ds >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            dsur = ds as! u8;
            guard ac3_read_bits(br, src, 2) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }
        if acmod >= 6 {
            guard ac3_read_bits(br, src, 2) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }
        for _ in n_dn {
            let ae = ac3_read_bits(br, src, 1);
            guard ae >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            if ae != 0 {
                guard ac3_read_bits(br, src, 8) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            }
        }
        if fscod != 3 {
            guard ac3_read_bits(br, src, 1) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }
    }
    if strmtyp == 0 && num_blks != 6 {
        guard ac3_read_bits(br, src, 1) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
    }
    if strmtyp == 2 {
        var skip_fs = num_blks == 6;
        if !skip_fs {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
            skip_fs = fl != 0;
        }
        if skip_fs {
            guard ac3_read_bits(br, src, 6) >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        }
    }
    let addbsie = ac3_read_bits(br, src, 1);
    guard addbsie >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
    if addbsie != 0 {
        let ablen = ac3_read_bits(br, src, 6);
        guard ablen >= 0 else { return Ac3Header { .. }, CodecError.NeedMoreInput; }
        guard br_skip_bits(br, src, ((ablen as i64) + 1) * 8) else {
            return Ac3Header { .. }, CodecError.NeedMoreInput;
        }
    }

    let st: Ac3StreamType = match strmtyp {
        0 => Ac3StreamType.Independent,
        1 => Ac3StreamType.Dependent,
        2 => Ac3StreamType.Ac3Convert,
        _ => Ac3StreamType.Reserved,
    };
    let words = (frmsiz as i64) + 1;
    guard words >= 4 else { return Ac3Header { .. }, CodecError.InvalidHeader; }
    let fbytes = words * 2;
    let fbw = AC3_NFCHANS[(acmod as i64) & 7];
    let spf = num_blks * AC3_BLOCK_SAMPLES;
    let kbps: u32 = if spf > 0 { (((fbytes as u64) * 8 * sr) / ((spf as u64) * 1000)) as! u32 } else { 0 };

    hdr.frame_bytes = fbytes;
    hdr.words = words;
    hdr.sample_rate = sr;
    hdr.fbw_channels = fbw;
    hdr.channels = fbw + (lfe as! u8);
    hdr.acmod = acmod as! u8;
    hdr.lfe_on = lfe != 0;
    hdr.bsid = bsid as! u8;
    hdr.bsmod = bsmod;
    hdr.stream_type = st;
    hdr.substream_id = sub_id as! u8;
    hdr.num_blocks = num_blks;
    hdr.fscod = eff_fscod;
    hdr.fscod2 = fscod2 as! u8;
    hdr.sr_shift = sr_shift;
    hdr.bitrate_kbps = kbps;
    hdr.dialnorm = -(dn1 as! i8);
    hdr.dialnorm2 = -(dn2 as! i8);
    hdr.has_compr = has_c1;
    hdr.compr = c1;
    hdr.has_compr2 = has_c2;
    hdr.compr2 = c2;
    hdr.cmixlev = cmix;
    hdr.surmixlev = smix;
    hdr.dsurmod = dsur;
    hdr.has_channel_map = has_cmap;
    hdr.channel_map = cmap;
    hdr.is_eac3 = true;
    hdr.samples_per_frame = spf;
    hdr.header_bits = br_bit_pos(br);
    if src.len >= hdr.frame_bytes {
        guard hdr.header_bits <= hdr.frame_bytes * 8 else {
            return Ac3Header { .. }, CodecError.CorruptedBitstream;
        }
    }
    out_br = br;
    return hdr, CodecError.None;
}

fn ac3_parse_header(src: const u8[:]) -> Ac3Header, CodecError {
    var br = BitReader {};
    return ac3_parse_header_with_br(src, br);
}

// Scans `src[start..]` for the next valid `0x0B77` AC-3 / E-AC-3 syncframe header.
// When the full syncframe is available in `src`, also verifies CRC-16 to reject false syncs.
// Returns `(byte_offset, hdr, true)` when found, or `(src.len, Ac3Header{}, false)`.
//
// Example:
//   let off, hdr, ok = ac3_find_sync(stream, 0);
fn ac3_find_sync(src: const u8[:], start: i64) -> i64, Ac3Header, bool {
    let slen = src.len;
    var pos: i64 = if start > 0 { start } else { 0 };
    while pos + AC3_MIN_HEADER_BYTES <= slen {
        if src[pos] == AC3_SYNC_HI && src[pos + 1] == AC3_SYNC_LO {
            let hdr, err = ac3_parse_header(src[pos..]);
            if err.ok() {
                if pos + hdr.frame_bytes <= slen {
                    if ac3_verify_crc(src[pos..], hdr) {
                        return pos, hdr, true;
                    }
                } else {
                    return pos, hdr, true;
                }
            }
        }
        pos += 1;
    }
    return slen, Ac3Header { .. }, false;
}

// Pre-allocated bit-allocation working buffers hoisted into `Ac3Decoder`.
struct Ac3BitAllocScratch {
    psd:     i16[256] = [0; 256],
    bndpsd:  i16[50]  = [0; 50],
    mask:    i16[50]  = [0; 50],
    dba_off: u8[8]    = [0; 8],
    dba_len: u8[8]    = [0; 8],
    dba_val: u8[8]    = [0; 8],
}

// Stateful zero-allocation AC-3 (A/52A) and E-AC-3 (A/52B) decoder (up to 7.1 / 8 ch).
// Pass by reference (`Ac3Decoder&`) and call `decode_frame_f32`, `decode_packet_f32`, or `flush`.
struct Ac3Decoder {
    sample_rate:     u32  = 0,
    channels:        u8   = 0,
    output_channels: u8   = 0,
    acmod:           u8   = 0,
    lfe_on:          bool = false,
    is_eac3:         bool = false,
    downmix_stereo:  bool = false,
    apply_drc:       bool = true,
    cmixlev:         u8   = 0,
    surmixlev:       u8   = 0,
    dsurmod:         u8   = 0,
    dialnorm:        i8   = -31,
    channel_mask:    u32  = 0,
    initialized:     bool = false,
    frames_seen:     u64  = 0,
    total_frames:    u64  = 0,
    dith_lfsr:       u32  = AC3_DITH_LFSR_INIT,
    ola_is_4ch:      bool = false,
    // Persistent OLA state (up to 8 ch * 256 samples)
    ola: f32[2048] = [0.0; 2048],
    // Per-frame / per-block reusable working buffers (zero heap, zero extra data stacks)
    pre_mant:       i32[10752]         = [0; 10752],
    specs:          f32[2048]          = [0.0; 2048],
    time_tmp:       f32[512]           = [0.0; 512],
    fft_re:         f32[128]           = [0.0; 128],
    fft_im:         f32[128]           = [0.0; 128],
    blk_pcm:        f32[2048]          = [0.0; 2048],
    dep_pcm:        f32[12288]         = [0.0; 12288],
    ch_exps:        i8[2048]           = [0; 2048],
    ch_bap:         u8[2048]           = [0; 2048],
    cpl_aht_bap:    u8[256]            = [0; 256],
    gaq_tmp:        u8[256]            = [0; 256],
    spx_noise:      f32[136]           = [0.0; 136],
    spx_sig:        f32[136]           = [0.0; 136],
    cpl_coord:      f32[144]           = [0.0; 144],
    cpl_bnd_struct: u8[25]             = [0; 25],
    spx_bnd_struct: u8[25]             = [0; 25],
    cpl_bnd_sz:     u8[22]             = [0; 22],
    spx_bnd_sz:     u8[22]             = [0; 22],
    dba_off:        u8[64]             = [0; 64],
    dba_len:        u8[64]             = [0; 64],
    dba_val:        u8[64]             = [0; 64],
    dba_mode:       u8[8]              = [2; 8],
    dba_nsegs:      u8[8]              = [0; 8],
    blk_planar:     f32[1536]          = [0.0; 1536],
    ba:             Ac3BitAllocScratch = Ac3BitAllocScratch {},
}

// Clears overlap-add delay buffers (call on seek/stream discontinuity) while keeping configuration.
fn flush(dec: Ac3Decoder&) {
    for i in 2048 {
        dec.ola[i] = 0.0;
    }
    dec.dith_lfsr = AC3_DITH_LFSR_INIT;
    dec.ola_is_4ch = false;
}

// Compact persistent-state snapshot of `Ac3Decoder` (excludes ~120 KiB per-frame scratch arrays).
struct Ac3PersistentSnapshot {
    sample_rate:     u32       = 0,
    channels:        u8        = 0,
    output_channels: u8        = 0,
    acmod:           u8        = 0,
    lfe_on:          bool      = false,
    is_eac3:         bool      = false,
    cmixlev:         u8        = 0,
    surmixlev:       u8        = 0,
    dsurmod:         u8        = 0,
    dialnorm:        i8        = -31,
    channel_mask:    u32       = 0,
    initialized:     bool      = false,
    frames_seen:     u64       = 0,
    total_frames:    u64       = 0,
    dith_lfsr:       u32       = AC3_DITH_LFSR_INIT,
    ola_is_4ch:      bool      = false,
    ola:             f32[2048] = [0.0; 2048],
}

// Saves persistent stream metadata, LFSR state, and 2048-sample OLA tail from `dec`.
fn ac3_save_persistent(dec: const Ac3Decoder&) -> Ac3PersistentSnapshot {
    var snap = Ac3PersistentSnapshot {
        sample_rate:     dec.sample_rate,
        channels:        dec.channels,
        output_channels: dec.output_channels,
        acmod:           dec.acmod,
        lfe_on:          dec.lfe_on,
        is_eac3:         dec.is_eac3,
        cmixlev:         dec.cmixlev,
        surmixlev:       dec.surmixlev,
        dsurmod:         dec.dsurmod,
        dialnorm:        dec.dialnorm,
        channel_mask:    dec.channel_mask,
        initialized:     dec.initialized,
        frames_seen:     dec.frames_seen,
        total_frames:    dec.total_frames,
        dith_lfsr:       dec.dith_lfsr,
        ola_is_4ch:      dec.ola_is_4ch,
    };
    snap.ola.copy_from(dec.ola);
    return snap;
}

// Restores persistent stream metadata, LFSR state, and 2048-sample OLA tail into `dec`.
fn ac3_restore_persistent(dec: Ac3Decoder&, snap: const Ac3PersistentSnapshot&) {
    dec.sample_rate = snap.sample_rate;
    dec.channels = snap.channels;
    dec.output_channels = snap.output_channels;
    dec.acmod = snap.acmod;
    dec.lfe_on = snap.lfe_on;
    dec.is_eac3 = snap.is_eac3;
    dec.cmixlev = snap.cmixlev;
    dec.surmixlev = snap.surmixlev;
    dec.dsurmod = snap.dsurmod;
    dec.dialnorm = snap.dialnorm;
    dec.channel_mask = snap.channel_mask;
    dec.initialized = snap.initialized;
    dec.frames_seen = snap.frames_seen;
    dec.total_frames = snap.total_frames;
    dec.dith_lfsr = snap.dith_lfsr;
    dec.ola_is_4ch = snap.ola_is_4ch;
    dec.ola.copy_from(snap.ola);
}

// Resets all AC-3 / E-AC-3 decoder state to uninitialized defaults.
fn reset(dec: Ac3Decoder&) {
    dec.flush();
    dec.sample_rate = 0;
    dec.channels = 0;
    dec.output_channels = 0;
    dec.acmod = 0;
    dec.lfe_on = false;
    dec.is_eac3 = false;
    dec.cmixlev = 0;
    dec.surmixlev = 0;
    dec.dsurmod = 0;
    dec.dialnorm = -31;
    dec.channel_mask = 0;
    dec.initialized = false;
    dec.frames_seen = 0;
    dec.total_frames = 0;
}

// Enables or disables automatic ITU/ATSC stereo downmix on multi-channel decode calls.
inline fn set_downmix_stereo(dec: Ac3Decoder&, enabled: bool) {
    dec.downmix_stereo = enabled;
    if dec.initialized {
        dec.output_channels = if enabled && dec.channels > 2 { 2 } else { dec.channels };
    }
}

// Returns unified `AudioStreamInfo` descriptor for the currently decoded AC-3 / E-AC-3 stream.
fn to_audio_info(dec: const Ac3Decoder&) -> AudioStreamInfo {
    let ch: u8 = if dec.downmix_stereo && dec.channels > 2 { 2 } else { dec.output_channels };
    return AudioStreamInfo {
        format:          AudioFormat.Unknown,
        sample_rate:     dec.sample_rate,
        channels:        ch,
        bits_per_sample: 32,
        total_frames:    dec.total_frames,
    };
}

// Returns canonical WAV/SMPTE channel mask for ATSC `acmod` + `lfe_on` (+ optional 7.1 surround pair).
inline fn ac3_canon_channel_mask(acmod: u8, lfe_on: bool, total_ch: i64) -> u32 {
    var mask: u32 = match acmod {
        1 => 0x0004,
        3 => 0x0007,
        4 => 0x0103,
        5 => 0x0107,
        6 => 0x0033,
        7 => 0x0037,
        _ => 0x0003,
    };
    if lfe_on {
        mask |= 0x0008;
    }
    if total_ch >= 8 {
        mask |= 0x0600;
    }
    return mask;
}

// Maps ATSC coded channel order (`c = 0..n-1`) to canonical SMPTE/WAV output slot (`FL, FR, C, LFE, Ls, Rs`).
inline fn ac3_canon_slot(acmod: u8, lfe_on: bool, coded_idx: i64) -> i64 {
    let fbw: i64 = AC3_NFCHANS[(acmod as i64) & 7];
    if lfe_on && coded_idx == fbw {
        return match acmod {
            1 => 1,
            2 => 2,
            3 => 3,
            4 => 2,
            5 => 3,
            6 => 2,
            _ => 3,
        };
    }
    return match acmod {
        0 => coded_idx,
        1 => 0,
        2 => coded_idx,
        3 => match coded_idx { 0 => 0, 1 => 2, _ => 1 },
        4 => if lfe_on && coded_idx == 2 { 3 } else { coded_idx },
        5 => match coded_idx {
            0 => 0,
            1 => 2,
            2 => 1,
            _ => if lfe_on { 4 } else { 3 },
        },
        6 => if coded_idx >= 2 && lfe_on { coded_idx + 1 } else { coded_idx },
        _ => match coded_idx {
            0 => 0,
            1 => 2,
            2 => 1,
            3 => if lfe_on { 4 } else { 3 },
            _ => if lfe_on { 5 } else { 4 },
        },
    };
}

// Computes an IEEE float32 square root using fast bit-level seed + 3 Newton-Raphson iterations.
inline fn ac3_sqrt_f32(x: f32) -> f32 {
    guard (x - x) == 0.0 && x > 0.0 else { return 0.0; }
    var xv = x;
    var post_scale: f64 = 1.0;
    let bits0 = binary::bits_of_f32(xv);
    if bits0 < 0x0080_0000 {
        xv *= 16777216.0;
        post_scale = 0.000244140625;
    }
    let bits = binary::bits_of_f32(xv);
    let y0: f64 = binary::f32_of_bits(0x5F37_5A86 - (bits >> 1));
    let hx: f64 = 0.5 * xv;
    var y = y0 * (1.5 - hx * y0 * y0);
    y = y * (1.5 - hx * y * y);
    y = y * (1.5 - hx * y * y);
    return ((xv * y) * post_scale) as f32;
}

// Returns next precomputed ATSC A/52A LFSR dither sample scaled by `1/sqrt(2)` (`[-0.707, +0.707]`).
inline fn ac3_dither_next(lfsr: u32&) -> f32 {
    let raw: i64 = lfsr;
    let idx = raw & AC3_DITH_MASK;
    lfsr = ((idx + 1) & AC3_DITH_MASK) as! u32;
    return AC3_DITH_F32[idx];
}

// ATSC A/52A Section 7.2.2.1 log-addition of two PSD values (`AC3_LATAB`, branchless via `AC3_LATAB[259] == 0`).
inline fn ac3_logadd_i32(a: i32, b: i32) -> i32 {
    let a64: i64 = a;
    let b64: i64 = b;
    let ad = if a64 >= b64 { a64 - b64 } else { b64 - a64 };
    var idx = ad >> 1;
    if idx < 0 { idx = 0; }
    if idx > 259 { idx = 259; }
    let mx = if a >= b { a } else { b };
    guard idx >= 0 && idx < AC3_LATAB.len else { return mx; }
    return mx + AC3_LATAB[idx];
}

// ATSC A/52A Section 7.2.2.2 low-frequency compensation helper.
inline fn ac3_calc_lowcomp1(a: i16, b0: i16, b1: i16, bnd: i64) -> i16 {
    let c: i16 = if bnd < 7 { 384 } else { 320 };
    if bnd < 20 {
        if (b0 + 256) == b1 {
            return c;
        }
        if b0 > b1 {
            let dec = a - 64;
            return if dec > 0 { dec } else { 0 };
        }
        return a;
    }
    let dec = a - 128;
    return if dec > 0 { dec } else { 0 };
}

// Downmixes interleaved canonical multi-channel PCM (`in_ch`: 1..8) into interleaved 2ch stereo `out_stereo`.
// Shared `checkfree` ATSC Lo/Ro stereo downmix kernel with explicit linear center & surround gains.
checkfree fn ac3_mix_pcm_stereo(
    in_pcm: const f32[:],
    in_ch:  i64,
    frames: i64,
    c_lvl:  f32,
    s_lvl:  f32,
    acmod:  u8,
    lfe_on: bool,
    out_st: f32[:],
) {
    guard frames > 0 && in_ch >= 1 && in_ch <= AC3_MAX_CHANNELS else { return; }
    guard in_pcm.len >= frames * in_ch && out_st.len >= frames * 2 else { return; }

    var base:  i64 = 0;
    var obase: i64 = 0;
    for _ in frames {
        guard base >= 0 && base < in_pcm.len && obase >= 0 && obase + 1 < out_st.len else { break; }
        var l: f32 = in_pcm[base];
        var r: f32 = if in_ch >= 2 && acmod != 1 && base + 1 < in_pcm.len { in_pcm[base + 1] } else { l };
        if in_ch >= 3 {
            let lfe_off: i64 = if lfe_on { 1 } else { 0 };
            if (acmod == 3 || acmod == 5 || acmod == 7) && base + 2 < in_pcm.len {
                let cv = in_pcm[base + 2] * c_lvl;
                l += cv;
                r += cv;
            }
            if acmod == 4 || acmod == 5 {
                let s_idx = base + (if acmod == 4 { 2 + lfe_off } else { 3 + lfe_off });
                if s_idx >= 0 && s_idx < in_pcm.len {
                    let sv = in_pcm[s_idx] * s_lvl * 0.70710678;
                    l += sv;
                    r += sv;
                }
            } else if acmod == 6 || acmod == 7 {
                let ls_idx = base + (if acmod == 6 { 2 } else { 3 }) + lfe_off;
                if ls_idx >= 0 && ls_idx + 1 < in_pcm.len {
                    l += in_pcm[ls_idx] * s_lvl;
                    r += in_pcm[ls_idx + 1] * s_lvl;
                }
            }
            // Fold optional 7.1 back surrounds (`Lrs`, `Rrs` at canonical slots 6, 7)
            if in_ch >= 8 && base + 7 < in_pcm.len {
                l += in_pcm[base + 6] * s_lvl;
                r += in_pcm[base + 7] * s_lvl;
            }
        }
        out_st[obase] = l;
        out_st[obase + 1] = r;
        base += in_ch;
        obase += 2;
    }
}

// Applies ATSC A/52A `cmixlev` & `surmixlev` Lo/Ro matrix with LFE excluded and optional surround-back (`7.1`) fold.
//
// Example:
//   ac3_downmix_to_stereo(pcm_51, 6, 1536, 0, 0, 7, true, stereo_out);
checkfree fn ac3_downmix_to_stereo(
    in_pcm:    const f32[:],
    in_ch:     i64,
    frames:    i64,
    cmixlev:   u8,
    surmixlev: u8,
    acmod:     u8,
    lfe_on:    bool,
    out_st:    f32[:],
) {
    let c_lvl: f32 = AC3_CMIX_LEVELS[(cmixlev & 3) as i64];
    let s_lvl: f32 = AC3_SMIX_LEVELS[(surmixlev & 3) as i64];
    ac3_mix_pcm_stereo(in_pcm, in_ch, frames, c_lvl, s_lvl, acmod, lfe_on, out_st);
}

// Applies E-AC-3 (ATSC A/52 Annex E) 3-bit `lorocmixlev` & `lorosurmixlev` Lo/Ro matrix.
//
// Example:
//   eac3_downmix_to_stereo(pcm_51, 6, 1536, 5, 6, 7, true, stereo_out);
checkfree fn eac3_downmix_to_stereo(
    in_pcm:    const f32[:],
    in_ch:     i64,
    frames:    i64,
    cmixlev:   u8,
    surmixlev: u8,
    acmod:     u8,
    lfe_on:    bool,
    out_st:    f32[:],
) {
    let ci: i64 = if cmixlev < 7 { cmixlev } else { 7 };
    let si: i64 = if surmixlev < 7 { surmixlev } else { 7 };
    guard ci >= 0 && ci < EAC3_GAIN_LEVELS.len && si >= 0 && si < EAC3_GAIN_LEVELS.len else { return; }
    let c_lvl: f32 = EAC3_GAIN_LEVELS[ci];
    let s_lvl: f32 = EAC3_GAIN_LEVELS[si];
    ac3_mix_pcm_stereo(in_pcm, in_ch, frames, c_lvl, s_lvl, acmod, lfe_on, out_st);
}

// In-place radix-4/radix-2 DIT unscaled IFFT of length `m` (`64` or `128`) assuming bit-reversed input.
checkfree fn ac3_dit_ifft_r2(re: f32[:], im: f32[:], m: i64) {
    guard (m == 64 || m == 128) && re.len >= m && im.len >= m else { return; }
    var r4_base: i64 = 0;
    while r4_base + 3 < m {
        guard r4_base >= 0 else { break; }
        let x0r = re[r4_base];     let x0i = im[r4_base];
        let x1r = re[r4_base + 1]; let x1i = im[r4_base + 1];
        let x2r = re[r4_base + 2]; let x2i = im[r4_base + 2];
        let x3r = re[r4_base + 3]; let x3i = im[r4_base + 3];
        let a0r = x0r + x1r; let a0i = x0i + x1i;
        let a1r = x0r - x1r; let a1i = x0i - x1i;
        let a2r = x2r + x3r; let a2i = x2i + x3i;
        let a3r = x2r - x3r; let a3i = x2i - x3i;
        re[r4_base] = a0r + a2r; im[r4_base] = a0i + a2i;
        re[r4_base + 1] = a1r - a3i; im[r4_base + 1] = a1i + a3r;
        re[r4_base + 2] = a0r - a2r; im[r4_base + 2] = a0i - a2i;
        re[r4_base + 3] = a1r + a3i; im[r4_base + 3] = a1i - a3r;
        r4_base += 4;
    }

    // Stage 3+4: radix-4 (`half = 4`, `size = 16`, `s = 8`).
    var b16: i64 = 0;
    while b16 >= 0 && b16 + 16 <= m {
        let re_b = re[b16..b16 + 16];
        let im_b = im[b16..b16 + 16];
        for k in 4 {
            let tw1 = k * 8;
            let tw2 = k * 16;
            let tw3 = k * 24;
            let w1r = AC3_IFFT_COS_128[tw1]; let w1i = AC3_IFFT_SIN_128[tw1];
            let w2r = AC3_IFFT_COS_128[tw2]; let w2i = AC3_IFFT_SIN_128[tw2];
            let w3r = AC3_IFFT_COS_128[tw3]; let w3i = AC3_IFFT_SIN_128[tw3];
            let i1 = k + 4;
            let i2 = k + 8;
            let i3 = k + 12;
            let u0r = re_b[k];  let u0i = im_b[k];
            let v1r = re_b[i1]; let v1i = im_b[i1];
            let v2r = re_b[i2]; let v2i = im_b[i2];
            let v3r = re_b[i3]; let v3i = im_b[i3];
            let t2r = w2r * v1r - w2i * v1i; let t2i = w2r * v1i + w2i * v1r;
            let t1r = w1r * v2r - w1i * v2i; let t1i = w1r * v2i + w1i * v2r;
            let t3r = w3r * v3r - w3i * v3i; let t3i = w3r * v3i + w3i * v3r;
            let c0r = u0r + t2r; let c0i = u0i + t2i;
            let c1r = u0r - t2r; let c1i = u0i - t2i;
            let c2r = t1r + t3r; let c2i = t1i + t3i;
            let c3r = t1r - t3r; let c3i = t1i - t3i;
            re_b[k] = c0r + c2r; im_b[k] = c0i + c2i;
            re_b[i2] = c0r - c2r; im_b[i2] = c0i - c2i;
            re_b[i1] = c1r - c3i; im_b[i1] = c1i + c3r;
            re_b[i3] = c1r + c3i; im_b[i3] = c1i - c3r;
        }
        b16 += 16;
    }

    // Stage 5+6: radix-4 (`half = 16`, `size = 64`, `s = 2`).
    var b64: i64 = 0;
    while b64 >= 0 && b64 + 64 <= m {
        let re_b = re[b64..b64 + 64];
        let im_b = im[b64..b64 + 64];
        for k in 16 {
            let tw1 = k * 2;
            let tw2 = k * 4;
            let tw3 = k * 6;
            let w1r = AC3_IFFT_COS_128[tw1]; let w1i = AC3_IFFT_SIN_128[tw1];
            let w2r = AC3_IFFT_COS_128[tw2]; let w2i = AC3_IFFT_SIN_128[tw2];
            let w3r = AC3_IFFT_COS_128[tw3]; let w3i = AC3_IFFT_SIN_128[tw3];
            let i1 = k + 16;
            let i2 = k + 32;
            let i3 = k + 48;
            let u0r = re_b[k];  let u0i = im_b[k];
            let v1r = re_b[i1]; let v1i = im_b[i1];
            let v2r = re_b[i2]; let v2i = im_b[i2];
            let v3r = re_b[i3]; let v3i = im_b[i3];
            let t2r = w2r * v1r - w2i * v1i; let t2i = w2r * v1i + w2i * v1r;
            let t1r = w1r * v2r - w1i * v2i; let t1i = w1r * v2i + w1i * v2r;
            let t3r = w3r * v3r - w3i * v3i; let t3i = w3r * v3i + w3i * v3r;
            let c0r = u0r + t2r; let c0i = u0i + t2i;
            let c1r = u0r - t2r; let c1i = u0i - t2i;
            let c2r = t1r + t3r; let c2i = t1i + t3i;
            let c3r = t1r - t3r; let c3i = t1i - t3i;
            re_b[k] = c0r + c2r; im_b[k] = c0i + c2i;
            re_b[i2] = c0r - c2r; im_b[i2] = c0i - c2i;
            re_b[i1] = c1r - c3i; im_b[i1] = c1i + c3r;
            re_b[i3] = c1r + c3i; im_b[i3] = c1i - c3r;
        }
        b64 += 64;
    }

    // Stage 7: radix-2 (`half = 64`, `size = 128`) when `m == 128`.
    if m == 128 {
        for k in 64 {
            let wr = AC3_IFFT_COS_128[k];
            let wi = AC3_IFFT_SIN_128[k];
            let i1 = k + 64;
            let ur = re[k];  let ui = im[k];
            let vr = re[i1]; let vi = im[i1];
            let tr = vr * wr - vi * wi;
            let ti = vr * wi + vi * wr;
            re[k] = ur + tr; im[k] = ui + ti;
            re[i1] = ur - tr; im[i1] = ui - ti;
        }
    }
}

// Helper computing one 256-point IMDCT into `out_256[0..256]` for even (`odd = 0`) or odd (`odd = 1`) bins.
checkfree fn ac3_imdct_256_half(
    spec:    const f32[:],
    odd:     i64,
    fft_re:  f32[:],
    fft_im:  f32[:],
    out_256: f32[:],
) {
    guard spec.len >= 256 && fft_re.len >= 64 && fft_im.len >= 64 && out_256.len >= 256 else {
        return;
    }
    for j in 64 {
        let r: i64 = AC3_BITREV_64[j];
        guard r >= 0 && r < 64 else { return; }
        let idx_a = r * 4 + odd;
        let idx_b = (127 - r * 2) * 2 + odd;
        guard idx_a >= 0 && idx_a < 256 && idx_b >= 0 && idx_b < 256 else { return; }
        let xr = spec[idx_a];
        let xi = -spec[idx_b];
        let tr = AC3_TW_RE_64[r];
        let ti = AC3_TW_IM_64[r];
        fft_re[j] = xr * tr - xi * ti;
        fft_im[j] = xr * ti + xi * tr;
    }
    ac3_dit_ifft_r2(fft_re, fft_im, 64);

    let scale: f32 = -2.0;
    for r in 32 {
        let tr = AC3_TW_RE_64[r];
        let ti = AC3_TW_IM_64[r];
        let cr = (fft_re[r] * tr - fft_im[r] * ti) * scale;
        let ci = (fft_re[r] * ti + fft_im[r] * tr) * scale;
        let r2 = r * 2;
        let rev = 63 - r2;
        out_256[192 + r2] = -cr;
        out_256[128 + rev] = -cr;
        out_256[rev] = ci;
        out_256[64 + r2] = -ci;
    }
    for j in 32 {
        let r = 32 + j;
        let tr = AC3_TW_RE_64[r];
        let ti = AC3_TW_IM_64[r];
        let cr = (fft_re[r] * tr - fft_im[r] * ti) * scale;
        let ci = (fft_re[r] * ti + fft_im[r] * tr) * scale;
        let idx = j * 2;
        let rev = 63 - idx;
        out_256[idx] = cr;
        out_256[64 + rev] = -cr;
        out_256[192 + rev] = -ci;
        out_256[128 + idx] = -ci;
    }
}

// Computes block-switched (`blksw == 1`) dual 256-point AC-3 IMDCT mapped to `out_512[0..512]`.
checkfree fn ac3_imdct_256(
    spec:    const f32[:],
    fft_re:  f32[:],
    fft_im:  f32[:],
    out_512: f32[:],
) {
    guard spec.len >= 256 && fft_re.len >= 128 && fft_im.len >= 128 && out_512.len >= 512 else {
        return;
    }
    // Temporarily render x0 into out_512[256..512] and x1 into out_512[0..256], then fold halves in-place.
    ac3_imdct_256_half(spec, 0, fft_re, fft_im, out_512[256..512]);
    for i in 128 {
        out_512[i] = -out_512[256 + 191 - i];
        out_512[128 + i] = out_512[256 + 64 + i];
    }
    // Use fft_re[64..128] & fft_im[64..128] or render x1 directly?
    // Wait: ac3_imdct_256_half uses fft_re[0..64], fft_im[0..64], writes out_512[256..512] -> x1 fits in out_512[256..512] safely!
    ac3_imdct_256_half(spec, 1, fft_re, fft_im, out_512[256..512]);
    // Fold x1[64..191] into out_512[256..512] via fft_re[0..128] staging:
    for i in 128 {
        fft_re[i] = out_512[256 + 64 + i];
    }
    for i in 128 {
        out_512[256 + i] = fft_re[i];
        out_512[384 + i] = fft_re[127 - i];
    }
}

// Bit-exact 7-bin LFE 512-point AC-3 IMDCT + KBD window + OLA using quarter-wave symmetry (`checkfree` SSE2).
checkfree fn ac3_imdct_512_lfe_ola(spec: const f32[:], ola_256: f32[:], out_256: f32[:]) {
    guard spec.len >= 7 && ola_256.len >= 256 && out_256.len >= 256 else { return; }
    guard AC3_LFE_T0.len >= 896 && AC3_LFE_T1.len >= 896 else { return; }
    let w_tab = AC3_WIN_256_NEG2[..];
    let w_rev = AC3_WIN_256_NEG2_REV[..];
    guard w_tab.len >= 256 && w_rev.len >= 256 else { return; }
    let s0 = spec[0]; let s1 = spec[1]; let s2 = spec[2]; let s3 = spec[3];
    let s4 = spec[4]; let s5 = spec[5]; let s6 = spec[6];
    let l0 = AC3_LFE_T0[0..128];   let l1 = AC3_LFE_T0[128..256];
    let l2 = AC3_LFE_T0[256..384]; let l3 = AC3_LFE_T0[384..512];
    let l4 = AC3_LFE_T0[512..640]; let l5 = AC3_LFE_T0[640..768];
    let l6 = AC3_LFE_T0[768..896];
    let r0 = AC3_LFE_T1[0..128];   let r1 = AC3_LFE_T1[128..256];
    let r2 = AC3_LFE_T1[256..384]; let r3 = AC3_LFE_T1[384..512];
    let r4 = AC3_LFE_T1[512..640]; let r5 = AC3_LFE_T1[640..768];
    let r6 = AC3_LFE_T1[768..896];
    guard l0.len == 128 && l1.len == 128 && l2.len == 128 && l3.len == 128 &&
          l4.len == 128 && l5.len == 128 && l6.len == 128 else { return; }
    guard r0.len == 128 && r1.len == 128 && r2.len == 128 && r3.len == 128 &&
          r4.len == 128 && r5.len == 128 && r6.len == 128 else { return; }
    var tmp: f32[128] = [0.0; 128];
    for i in 128 {
        tmp[i] = s0 * l0[i] + s1 * l1[i] + s2 * l2[i] + s3 * l3[i] + s4 * l4[i] + s5 * l5[i] + s6 * l6[i];
    }
    for i in 128 {
        out_256[i] = ola_256[i] + tmp[i] * w_tab[i];
    }
    for i in 128 {
        out_256[128 + i] = ola_256[128 + i] - tmp[127 - i] * w_tab[128 + i];
    }
    for i in 128 {
        tmp[i] = s0 * r0[i] + s1 * r1[i] + s2 * r2[i] + s3 * r3[i] + s4 * r4[i] + s5 * r5[i] + s6 * r6[i];
    }
    for i in 128 {
        ola_256[i] = tmp[i] * w_rev[i];
    }
    for i in 128 {
        ola_256[128 + i] = tmp[127 - i] * w_rev[128 + i];
    }
}

// Fuses 512-point AC-3 IMDCT + KBD window + OLA directly into `ola_256` and `out_pcm` (`checkfree`, single `fft_buf[256]`).
checkfree fn ac3_imdct_512_ola(
    spec:       const f32[:],
    fft_buf:    f32[:],
    time_tmp:   f32[:],
    ola_256:    f32[:],
    out_pcm:    f32[:],
    ch_slot:    i64,
    out_ch:     i64,
    post_scale: f32,
) {
    guard spec.len >= 256 && fft_buf.len >= 256 && time_tmp.len >= 256 && ola_256.len >= 256 else {
        return;
    }
    guard out_ch > 0 && ch_slot >= 0 && ch_slot < out_ch && out_pcm.len >= 256 * out_ch else { return; }

    for j in 128 {
        let r: i64 = (AC3_BITREV_128[j] as i64) & 127;
        let r2 = r << 1;
        fft_buf[j] = spec[r2];
        fft_buf[128 + j] = -spec[(255 - r2) & 255];
    }
    for j in 128 {
        let xr = fft_buf[j];
        let xi = fft_buf[128 + j];
        let tr = AC3_TW_RE_128_BR[j];
        let ti = AC3_TW_IM_128_BR[j];
        fft_buf[j] = xr * tr - xi * ti;
        fft_buf[128 + j] = xr * ti + xi * tr;
    }
    for grp in 32 {
        let j = grp * 4;
        let ij = 128 + j;
        let x0r = fft_buf[j];     let x0i = fft_buf[ij];
        let x1r = fft_buf[j + 1]; let x1i = fft_buf[ij + 1];
        let x2r = fft_buf[j + 2]; let x2i = fft_buf[ij + 2];
        let x3r = fft_buf[j + 3]; let x3i = fft_buf[ij + 3];
        let a0r = x0r + x1r; let a0i = x0i + x1i;
        let a1r = x0r - x1r; let a1i = x0i - x1i;
        let a2r = x2r + x3r; let a2i = x2i + x3i;
        let a3r = x2r - x3r; let a3i = x2i - x3i;
        fft_buf[j] = a0r + a2r;     fft_buf[ij] = a0i + a2i;
        fft_buf[j + 1] = a1r - a3i; fft_buf[ij + 1] = a1i + a3r;
        fft_buf[j + 2] = a0r - a2r; fft_buf[ij + 2] = a0i - a2i;
        fft_buf[j + 3] = a1r + a3i; fft_buf[ij + 3] = a1i - a3r;
    }

    // Inline Stage 3+4 (`half = 4, grp = 16`): 8 blocks x 4 contiguous lanes.
    for blk in 8 {
        let b16 = blk * 16;
        for k in 4 {
            let w1r = AC3_S34_W1R[k]; let w1i = AC3_S34_W1I[k];
            let w2r = AC3_S34_W2R[k]; let w2i = AC3_S34_W2I[k];
            let w3r = AC3_S34_W3R[k]; let w3i = AC3_S34_W3I[k];
            let i0 = b16 + k; let m0 = 128 + i0;
            let i1 = i0 + 4;  let m1 = m0 + 4;
            let i2 = i0 + 8;  let m2 = m0 + 8;
            let i3 = i0 + 12; let m3 = m0 + 12;
            let u0r = fft_buf[i0]; let u0i = fft_buf[m0];
            let v1r = fft_buf[i1]; let v1i = fft_buf[m1];
            let v2r = fft_buf[i2]; let v2i = fft_buf[m2];
            let v3r = fft_buf[i3]; let v3i = fft_buf[m3];
            let t2r = w2r * v1r - w2i * v1i; let t2i = w2r * v1i + w2i * v1r;
            let t1r = w1r * v2r - w1i * v2i; let t1i = w1r * v2i + w1i * v2r;
            let t3r = w3r * v3r - w3i * v3i; let t3i = w3r * v3i + w3i * v3r;
            let c0r = u0r + t2r; let c0i = u0i + t2i;
            let c1r = u0r - t2r; let c1i = u0i - t2i;
            let c2r = t1r + t3r; let c2i = t1i + t3i;
            let c3r = t1r - t3r; let c3i = t1i - t3i;
            fft_buf[i0] = c0r + c2r; fft_buf[m0] = c0i + c2i;
            fft_buf[i2] = c0r - c2r; fft_buf[m2] = c0i - c2i;
            fft_buf[i1] = c1r - c3i; fft_buf[m1] = c1i + c3r;
            fft_buf[i3] = c1r + c3i; fft_buf[m3] = c1i - c3r;
        }
    }

    // Inline Stage 5+6 (`half = 16, grp = 64`): 2 blocks x 16 contiguous lanes.
    for blk in 2 {
        let base = blk * 64;
        for k in 16 {
            let w1r = AC3_R4_TW64[k];      let w1i = AC3_R4_TW64[16 + k];
            let w2r = AC3_R4_TW64[32 + k]; let w2i = AC3_R4_TW64[48 + k];
            let w3r = AC3_R4_TW64[64 + k]; let w3i = AC3_R4_TW64[80 + k];
            let i0 = base + k; let m0 = 128 + i0;
            let i1 = i0 + 16;  let m1 = m0 + 16;
            let i2 = i0 + 32;  let m2 = m0 + 32;
            let i3 = i0 + 48;  let m3 = m0 + 48;
            let u0r = fft_buf[i0]; let u0i = fft_buf[m0];
            let v1r = fft_buf[i1]; let v1i = fft_buf[m1];
            let v2r = fft_buf[i2]; let v2i = fft_buf[m2];
            let v3r = fft_buf[i3]; let v3i = fft_buf[m3];
            let t2r = w2r * v1r - w2i * v1i; let t2i = w2r * v1i + w2i * v1r;
            let t1r = w1r * v2r - w1i * v2i; let t1i = w1r * v2i + w1i * v2r;
            let t3r = w3r * v3r - w3i * v3i; let t3i = w3r * v3i + w3i * v3r;
            let c0r = u0r + t2r; let c0i = u0i + t2i;
            let c1r = u0r - t2r; let c1i = u0i - t2i;
            let c2r = t1r + t3r; let c2i = t1i + t3i;
            let c3r = t1r - t3r; let c3i = t1i - t3i;
            fft_buf[i0] = c0r + c2r; fft_buf[m0] = c0i + c2i;
            fft_buf[i2] = c0r - c2r; fft_buf[m2] = c0i - c2i;
            fft_buf[i1] = c1r - c3i; fft_buf[m1] = c1i + c3r;
            fft_buf[i3] = c1r + c3i; fft_buf[m3] = c1i - c3r;
        }
    }

    // Decoupled unit-stride Stage 7 + Post-Twiddle (`for r in 64` -> 16x 4-wide SSE2 vectors).
    if post_scale != -2.0 {
        let sc = -0.5 * post_scale;
        for i in 256 {
            fft_buf[i] *= sc;
        }
    }
    let u_re = fft_buf[0..64];
    let v_re = fft_buf[64..128];
    let u_im = fft_buf[128..192];
    let v_im = fft_buf[192..256];
    let w_tab = AC3_WIN_256_NEG2[..];
    let w_rev = AC3_WIN_256_NEG2_REV[..];
    guard w_tab.len >= 256 && w_rev.len >= 256 else { return; }

    for r in 64 {
        let wr = AC3_IFFT_COS_128[r];
        let wi = AC3_IFFT_SIN_128[r];
        let ur = u_re[r];
        let ui = u_im[r];
        let vr = v_re[r];
        let vi = v_im[r];
        let sr = vr * wr - vi * wi;
        let si = vr * wi + vi * wr;
        let a0r = ur + sr;
        let a0i = ui + si;
        let a1r = ur - sr;
        let a1i = ui - si;
        let tr0 = AC3_TW_RE_128[r];
        let ti0 = AC3_TW_IM_128[r];
        let tr1 = AC3_TW_RE_128[r + 64];
        let ti1 = AC3_TW_IM_128[r + 64];
        u_re[r] = a0r * tr0 - a0i * ti0;
        u_im[r] = a0r * ti0 + a0i * tr0;
        v_re[r] = a1r * tr1 - a1i * ti1;
        v_im[r] = a1r * ti1 + a1i * tr1;
    }

    if out_ch == 1 {
        guard out_pcm.len >= 256 else { return; }
        for r in 64 {
            let r2 = (r << 1) & 126;
            let k = (63 - r) & 63;
            out_pcm[r2] = v_re[r];
            out_pcm[r2 + 1] = u_im[k];
            out_pcm[128 + r2] = -u_im[r];
            out_pcm[128 + r2 + 1] = -v_re[k];
        }
        for i in 256 {
            out_pcm[i] = ola_256[i] + out_pcm[i] * w_tab[i];
        }
    } else {
        for r in 64 {
            let r2 = (r << 1) & 126;
            let k = (63 - r) & 63;
            time_tmp[r2] = v_re[r];
            time_tmp[r2 + 1] = u_im[k];
            time_tmp[128 + r2] = -u_im[r];
            time_tmp[128 + r2 + 1] = -v_re[k];
        }
        for i in 256 {
            time_tmp[i] = ola_256[i] + time_tmp[i] * w_tab[i];
        }
        if out_ch == 2 {
            guard (ch_slot == 0 || ch_slot == 1) && out_pcm.len >= 512 else { return; }
            let dst = out_pcm[ch_slot..];
            guard dst.len >= 511 else { return; }
            for i in 256 {
                dst[(i << 1) & 510] = time_tmp[i];
            }
        } else {
            for i in 256 {
                let d = i * out_ch + ch_slot;
                guard d >= 0 && d < out_pcm.len else { break; }
                out_pcm[d] = time_tmp[i];
            }
        }
    }

    for r in 64 {
        let r2 = (r << 1) & 126;
        let k = (63 - r) & 63;
        ola_256[r2] = -v_im[r];
        ola_256[r2 + 1] = -u_re[k];
        ola_256[128 + r2] = -u_re[r];
        ola_256[128 + r2 + 1] = -v_im[k];
    }
    for i in 256 {
        ola_256[i] *= w_rev[i];
    }
}

// 4-channel SIMD AoSoA (`[128][4]`) batched 512-point AC-3 IMDCT + KBD window + OLA (`post_scale == -2.0`).
// 128-point 4-channel SIMD AoSoA (`work[k*8 + c]` re, `work[k*8 + 4 + c]` im) radix-4/2 IFFT core (`checkfree`).
checkfree fn ac3_imdct_512_4ch_fft(work: f32[:]) {
    guard work.len >= 1024 else { return; }

    for grp in 32 {
        let j0 = grp * 32;
        let j1 = j0 + 32;
        guard j0 >= 0 && j1 <= work.len else { break; }
        let w = work[j0..j1];
        guard w.len >= 32 else { break; }
        for c in 4 {
            let x0r = w[c];      let x0i = w[4 + c];
            let x1r = w[8 + c];  let x1i = w[12 + c];
            let x2r = w[16 + c]; let x2i = w[20 + c];
            let x3r = w[24 + c]; let x3i = w[28 + c];
            let a0r = x0r + x1r; let a0i = x0i + x1i;
            let a1r = x0r - x1r; let a1i = x0i - x1i;
            let a2r = x2r + x3r; let a2i = x2i + x3i;
            let a3r = x2r - x3r; let a3i = x2i - x3i;
            w[c] = a0r + a2r;      w[4 + c] = a0i + a2i;
            w[16 + c] = a0r - a2r; w[20 + c] = a0i - a2i;
            w[8 + c] = a1r - a3i;  w[12 + c] = a1i + a3r;
            w[24 + c] = a1r + a3i; w[28 + c] = a1i - a3r;
        }
    }

    for blk in 8 {
        let b16 = blk * 128;
        for k in 4 {
            let w1r = AC3_S34_W1R[k]; let w1i = AC3_S34_W1I[k];
            let w2r = AC3_S34_W2R[k]; let w2i = AC3_S34_W2I[k];
            let w3r = AC3_S34_W3R[k]; let w3i = AC3_S34_W3I[k];
            let off = b16 + k * 8;
            let end_o = off + 104;
            guard off >= 0 && end_o <= work.len else { break; }
            let w = work[off..end_o];
            guard w.len >= 104 else { break; }
            for c in 4 {
                let u0r = w[c];      let u0i = w[4 + c];
                let v1r = w[32 + c]; let v1i = w[36 + c];
                let v2r = w[64 + c]; let v2i = w[68 + c];
                let v3r = w[96 + c]; let v3i = w[100 + c];
                let t2r = w2r * v1r - w2i * v1i; let t2i = w2r * v1i + w2i * v1r;
                let t1r = w1r * v2r - w1i * v2i; let t1i = w1r * v2i + w1i * v2r;
                let t3r = w3r * v3r - w3i * v3i; let t3i = w3r * v3i + w3i * v3r;
                let c0r = u0r + t2r; let c0i = u0i + t2i;
                let c1r = u0r - t2r; let c1i = u0i - t2i;
                let c2r = t1r + t3r; let c2i = t1i + t3i;
                let c3r = t1r - t3r; let c3i = t1i - t3i;
                w[c] = c0r + c2r;      w[4 + c] = c0i + c2i;
                w[64 + c] = c0r - c2r; w[68 + c] = c0i - c2i;
                w[32 + c] = c1r - c3i; w[36 + c] = c1i + c3r;
                w[96 + c] = c1r + c3i; w[100 + c] = c1i - c3r;
            }
        }
    }

    for blk in 2 {
        let base = blk * 512;
        for k in 16 {
            let w1r = AC3_R4_TW64[k];      let w1i = AC3_R4_TW64[16 + k];
            let w2r = AC3_R4_TW64[32 + k]; let w2i = AC3_R4_TW64[48 + k];
            let w3r = AC3_R4_TW64[64 + k]; let w3i = AC3_R4_TW64[80 + k];
            let off = base + k * 8;
            let end_o = off + 392;
            guard off >= 0 && end_o <= work.len else { break; }
            let w = work[off..end_o];
            guard w.len >= 392 else { break; }
            for c in 4 {
                let u0r = w[c];       let u0i = w[4 + c];
                let v1r = w[128 + c]; let v1i = w[132 + c];
                let v2r = w[256 + c]; let v2i = w[260 + c];
                let v3r = w[384 + c]; let v3i = w[388 + c];
                let t2r = w2r * v1r - w2i * v1i; let t2i = w2r * v1i + w2i * v1r;
                let t1r = w1r * v2r - w1i * v2i; let t1i = w1r * v2i + w1i * v2r;
                let t3r = w3r * v3r - w3i * v3i; let t3i = w3r * v3i + w3i * v3r;
                let c0r = u0r + t2r; let c0i = u0i + t2i;
                let c1r = u0r - t2r; let c1i = u0i - t2i;
                let c2r = t1r + t3r; let c2i = t1i + t3i;
                let c3r = t1r - t3r; let c3i = t1i - t3i;
                w[c] = c0r + c2r;       w[4 + c] = c0i + c2i;
                w[256 + c] = c0r - c2r; w[260 + c] = c0i - c2i;
                w[128 + c] = c1r - c3i; w[132 + c] = c1i + c3r;
                w[384 + c] = c1r + c3i; w[388 + c] = c1i - c3r;
            }
        }
    }

    for r in 64 {
        let wr = AC3_IFFT_COS_128[r];
        let wi = AC3_IFFT_SIN_128[r];
        let tr0 = AC3_TW_RE_128[r];
        let ti0 = AC3_TW_IM_128[r];
        let tr1 = AC3_TW_RE_128[r + 64];
        let ti1 = AC3_TW_IM_128[r + 64];
        let r8 = r * 8;
        let r8_end = r8 + 520;
        guard r8 >= 0 && r8_end <= work.len else { break; }
        let w = work[r8..r8_end];
        guard w.len >= 520 else { break; }
        for c in 4 {
            let ur = w[c];       let ui = w[4 + c];
            let vr = w[512 + c]; let vi = w[516 + c];
            let sr = vr * wr - vi * wi;
            let si = vr * wi + vi * wr;
            let a0r = ur + sr; let a0i = ui + si;
            let a1r = ur - sr; let a1i = ui - si;
            w[c] = a0r * tr0 - a0i * ti0;
            w[4 + c] = a0r * ti0 + a0i * tr0;
            w[512 + c] = a1r * tr1 - a1i * ti1;
            w[516 + c] = a1r * ti1 + a1i * tr1;
        }
    }
}

// 4-channel SIMD AoSoA (`[128][4]`) batched 512-point AC-3 IMDCT + KBD window + OLA (`post_scale == -2.0`).
checkfree fn ac3_imdct_512_ola_4ch(
    specs4: const f32[:],
    ola4:   f32[:],
    planar: f32[:],
    d0:     i64,
    d1:     i64,
    d2:     i64,
    d3:     i64,
    work:   f32[:],
) {
    guard specs4.len >= 1024 && ola4.len >= 1024 && planar.len >= 1536 && work.len >= 1024 else { return; }
    let d0e = d0 + 256;
    let d1e = d1 + 256;
    let d2e = d2 + 256;
    let d3e = d3 + 256;
    guard d0 >= 0 && d0 <= d0e && d0e <= 1536 && d1 >= 0 && d1 <= d1e && d1e <= 1536 else { return; }
    guard d2 >= 0 && d2 <= d2e && d2e <= 1536 && d3 >= 0 && d3 <= d3e && d3e <= 1536 else { return; }
    let sp0 = specs4[0..256];
    let sp1 = specs4[256..512];
    let sp2 = specs4[512..768];
    let sp3 = specs4[768..1024];
    guard sp0.len >= 256 && sp1.len >= 256 && sp2.len >= 256 && sp3.len >= 256 else { return; }

    for j in 128 {
        let r: i64 = (AC3_BITREV_128[j] as i64) & 127;
        let r2 = r << 1;
        let ri = (255 - r2) & 255;
        let tr = AC3_TW_RE_128_BR[j];
        let ti = AC3_TW_IM_128_BR[j];
        let xr: f32[4] = [sp0[r2], sp1[r2], sp2[r2], sp3[r2]];
        let xi: f32[4] = [-sp0[ri], -sp1[ri], -sp2[ri], -sp3[ri]];
        let j8 = j * 8;
        let j8_e = j8 + 8;
        guard j8 >= 0 && j8 <= j8_e && j8_e <= work.len else { break; }
        let w = work[j8..j8_e];
        guard w.len >= 8 else { break; }
        for c in 4 {
            w[c] = xr[c] * tr - xi[c] * ti;
            w[4 + c] = xr[c] * ti + xi[c] * tr;
        }
    }

    ac3_imdct_512_4ch_fft(work);

    let out0 = planar[d0..d0e];
    let out1 = planar[d1..d1e];
    let out2 = planar[d2..d2e];
    let out3 = planar[d3..d3e];
    let ola0 = ola4[0..256];
    let ola1 = ola4[256..512];
    let ola2 = ola4[512..768];
    let ola3 = ola4[768..1024];
    guard out0.len >= 256 && out1.len >= 256 && out2.len >= 256 && out3.len >= 256 else { return; }
    guard ola0.len >= 256 && ola1.len >= 256 && ola2.len >= 256 && ola3.len >= 256 else { return; }

    let w_tab = AC3_WIN_256_NEG2[..];
    let w_rev = AC3_WIN_256_NEG2_REV[..];
    guard w_tab.len >= 256 && w_rev.len >= 256 else { return; }

    for r in 64 {
        let r2 = (r << 1) & 126;
        let i = 128 + r2;
        let i1 = i + 1;
        let k = (63 - r) & 63;
        let ur = r * 8;
        let vr = (64 + r) * 8;
        let uk = k * 8;
        let vk = (64 + k) * 8;
        guard r2 >= 0 && r2 < 255 && i >= 0 && i1 >= 0 && i1 < 256 else { break; }
        guard ur >= 0 && ur + 8 <= work.len && vr >= 0 && vr + 8 <= work.len else { break; }
        guard uk >= 0 && uk + 8 <= work.len && vk >= 0 && vk + 8 <= work.len else { break; }

        let a0 = work[vr];     let b0 = work[uk + 4]; let c0 = -work[ur + 4]; let e0 = -work[vk];
        let a1 = work[vr + 1]; let b1 = work[uk + 5]; let c1 = -work[ur + 5]; let e1 = -work[vk + 1];
        let a2 = work[vr + 2]; let b2 = work[uk + 6]; let c2 = -work[ur + 6]; let e2 = -work[vk + 2];
        let a3 = work[vr + 3]; let b3 = work[uk + 7]; let c3 = -work[ur + 7]; let e3 = -work[vk + 3];
        out0[r2] = a0; out0[r2 + 1] = b0; out0[i] = c0; out0[i1] = e0;
        out1[r2] = a1; out1[r2 + 1] = b1; out1[i] = c1; out1[i1] = e1;
        out2[r2] = a2; out2[r2 + 1] = b2; out2[i] = c2; out2[i1] = e2;
        out3[r2] = a3; out3[r2 + 1] = b3; out3[i] = c3; out3[i1] = e3;
    }
    for i in 256 {
        out0[i] = ola0[i] + out0[i] * w_tab[i];
    }
    for i in 256 {
        out1[i] = ola1[i] + out1[i] * w_tab[i];
    }
    for i in 256 {
        out2[i] = ola2[i] + out2[i] * w_tab[i];
    }
    for i in 256 {
        out3[i] = ola3[i] + out3[i] * w_tab[i];
    }
    for r in 64 {
        let r2 = (r << 1) & 126;
        let i = 128 + r2;
        let i1 = i + 1;
        let k = (63 - r) & 63;
        let ur = r * 8;
        let vr = (64 + r) * 8;
        let uk = k * 8;
        let vk = (64 + k) * 8;
        guard r2 >= 0 && r2 < 255 && i >= 0 && i1 >= 0 && i1 < 256 else { break; }
        guard ur >= 0 && ur + 8 <= work.len && vr >= 0 && vr + 8 <= work.len else { break; }
        guard uk >= 0 && uk + 8 <= work.len && vk >= 0 && vk + 8 <= work.len else { break; }

        let a0 = -work[vr + 4]; let b0 = -work[uk];     let c0 = -work[ur];     let e0 = -work[vk + 4];
        let a1 = -work[vr + 5]; let b1 = -work[uk + 1]; let c1 = -work[ur + 1]; let e1 = -work[vk + 5];
        let a2 = -work[vr + 6]; let b2 = -work[uk + 2]; let c2 = -work[ur + 2]; let e2 = -work[vk + 6];
        let a3 = -work[vr + 7]; let b3 = -work[uk + 3]; let c3 = -work[ur + 3]; let e3 = -work[vk + 7];
        ola0[r2] = a0; ola0[r2 + 1] = b0; ola0[i] = c0; ola0[i1] = e0;
        ola1[r2] = a1; ola1[r2 + 1] = b1; ola1[i] = c1; ola1[i1] = e1;
        ola2[r2] = a2; ola2[r2 + 1] = b2; ola2[i] = c2; ola2[i1] = e2;
        ola3[r2] = a3; ola3[r2 + 1] = b3; ola3[i] = c3; ola3[i1] = e3;
    }
    for i in 256 {
        ola0[i] *= w_rev[i];
    }
    for i in 256 {
        ola1[i] *= w_rev[i];
    }
    for i in 256 {
        ola2[i] *= w_rev[i];
    }
    for i in 256 {
        ola3[i] *= w_rev[i];
    }
}

// Transposes `ola[0..1024]` between planar `[L, C, R, Ls]` and AoSoA `[256][4]` (`[L, R, C, Ls]`) layout.
checkfree fn ac3_ola_to_4ch(ola: f32[:], tmp: f32[:]) {
    guard ola.len >= 1024 && tmp.len >= 1024 else { return; }
    let o0 = ola[0..256];
    let o1 = ola[256..512];
    let o2 = ola[512..768];
    let o3 = ola[768..1024];
    for i in 256 {
        let d = (i << 2) & 1020;
        tmp[d] = o0[i];
        tmp[d + 1] = o2[i];
        tmp[d + 2] = o1[i];
        tmp[d + 3] = o3[i];
    }
    for i in 1024 {
        ola[i] = tmp[i];
    }
}

checkfree fn ac3_ola_to_planar(ola: f32[:], tmp: f32[:]) {
    guard ola.len >= 1024 && tmp.len >= 1024 else { return; }
    for i in 1024 {
        tmp[i] = ola[i];
    }
    let o0 = ola[0..256];
    let o1 = ola[256..512];
    let o2 = ola[512..768];
    let o3 = ola[768..1024];
    for i in 256 {
        let s = (i << 2) & 1020;
        o0[i] = tmp[s];
        o2[i] = tmp[s + 1];
        o1[i] = tmp[s + 2];
        o3[i] = tmp[s + 3];
    }
}

// 4-channel AoSoA (`[L, R, C, Ls]`) 512-pt IMDCT + KBD OLA directly interleaved with ch5 and LFE into canonical 5.1 `out_pcm`.
checkfree fn ac3_imdct_512_ola_4ch_direct_51(
    specs4:     const f32[:],
    ola4_aosoa: f32[:],
    planar:     f32[:],
    out_pcm:    f32[:],
    work:       f32[:],
) {
    guard specs4.len >= 1024 && ola4_aosoa.len >= 1024 && planar.len >= 1536 &&
          out_pcm.len >= 1536 && work.len >= 1024 else {
        return;
    }
    let sp0 = specs4[0..256];
    let sp1 = specs4[256..512];
    let sp2 = specs4[512..768];
    let sp3 = specs4[768..1024];
    guard sp0.len >= 256 && sp1.len >= 256 && sp2.len >= 256 && sp3.len >= 256 else { return; }

    for j in 128 {
        let r: i64 = (AC3_BITREV_128[j] as i64) & 127;
        let r2 = r << 1;
        let ri = (255 - r2) & 255;
        let tr = AC3_TW_RE_128_BR[j];
        let ti = AC3_TW_IM_128_BR[j];
        let xr: f32[4] = [sp0[r2], sp2[r2], sp1[r2], sp3[r2]];
        let xi: f32[4] = [-sp0[ri], -sp2[ri], -sp1[ri], -sp3[ri]];
        let j8 = j * 8;
        let j8_e = j8 + 8;
        guard j8 >= 0 && j8 <= j8_e && j8_e <= work.len else { break; }
        let w = work[j8..j8_e];
        guard w.len >= 8 else { break; }
        for c in 4 {
            w[c] = xr[c] * tr - xi[c] * ti;
            w[4 + c] = xr[c] * ti + xi[c] * tr;
        }
    }

    ac3_imdct_512_4ch_fft(work);

    let w_tab = AC3_WIN_256_NEG2[..];
    let w_rev = AC3_WIN_256_NEG2_REV[..];
    let ch5 = planar[0..256];
    let lfe = planar[256..512];
    let out4 = planar[512..1536];
    guard w_tab.len >= 256 && w_rev.len >= 256 && ch5.len >= 256 && lfe.len >= 256 && out4.len >= 1024 else {
        return;
    }

    for r in 64 {
        let idx0 = (r << 1) & 126;
        let idx1 = idx0 + 1;
        let idx2 = 128 + idx0;
        let idx3 = 129 + idx0;
        let k = (63 - r) & 63;
        let ur = r * 8;
        let vr = (64 + r) * 8;
        let uk = k * 8;
        let vk = (64 + k) * 8;
        let o0 = idx0 * 4;
        let o2 = idx2 * 4;
        let o0_e = o0 + 8;
        let o2_e = o2 + 8;
        guard idx0 >= 0 && idx1 < 256 && idx2 >= 0 && idx3 < 256 else { break; }
        guard o0 >= 0 && o0 <= o0_e && o0_e <= 1024 && o2 >= 0 && o2 <= o2_e && o2_e <= 1024 else { break; }
        guard ur >= 0 && ur + 8 <= work.len && vr >= 0 && vr + 8 <= work.len else { break; }
        guard uk >= 0 && uk + 8 <= work.len && vk >= 0 && vk + 8 <= work.len else { break; }

        let w_ur = work[ur..ur + 8];
        let w_vr = work[vr..vr + 8];
        let w_uk = work[uk..uk + 8];
        let w_vk = work[vk..vk + 8];
        let a0 = ola4_aosoa[o0..o0_e];
        let a2 = ola4_aosoa[o2..o2_e];
        let b0 = out4[o0..o0_e];
        let b2 = out4[o2..o2_e];
        guard w_ur.len >= 8 && w_vr.len >= 8 && w_uk.len >= 8 && w_vk.len >= 8 else { break; }
        guard a0.len >= 8 && a2.len >= 8 && b0.len >= 8 && b2.len >= 8 else { break; }

        let av0: f32[4] = [a0[0], a0[1], a0[2], a0[3]];
        let ov0: f32[4] = [w_vr[0], w_vr[1], w_vr[2], w_vr[3]];
        let nv0: f32[4] = [w_vr[4], w_vr[5], w_vr[6], w_vr[7]];
        let wo0 = w_tab[idx0];
        let wr0 = -w_rev[idx0];
        var p0: f32[4] = [0.0; 4];
        var q0: f32[4] = [0.0; 4];
        for c in 4 {
            p0[c] = av0[c] + ov0[c] * wo0;
            q0[c] = nv0[c] * wr0;
        }
        b0[0] = p0[0]; b0[1] = p0[1]; b0[2] = p0[2]; b0[3] = p0[3];
        a0[0] = q0[0]; a0[1] = q0[1]; a0[2] = q0[2]; a0[3] = q0[3];

        let av1: f32[4] = [a0[4], a0[5], a0[6], a0[7]];
        let ov1: f32[4] = [w_uk[4], w_uk[5], w_uk[6], w_uk[7]];
        let nv1: f32[4] = [w_uk[0], w_uk[1], w_uk[2], w_uk[3]];
        let wo1 = w_tab[idx1];
        let wr1 = -w_rev[idx1];
        var p1: f32[4] = [0.0; 4];
        var q1: f32[4] = [0.0; 4];
        for c in 4 {
            p1[c] = av1[c] + ov1[c] * wo1;
            q1[c] = nv1[c] * wr1;
        }
        b0[4] = p1[0]; b0[5] = p1[1]; b0[6] = p1[2]; b0[7] = p1[3];
        a0[4] = q1[0]; a0[5] = q1[1]; a0[6] = q1[2]; a0[7] = q1[3];

        let av2: f32[4] = [a2[0], a2[1], a2[2], a2[3]];
        let ov2: f32[4] = [w_ur[4], w_ur[5], w_ur[6], w_ur[7]];
        let nv2: f32[4] = [w_ur[0], w_ur[1], w_ur[2], w_ur[3]];
        let wo2 = -w_tab[idx2];
        let wr2 = -w_rev[idx2];
        var p2: f32[4] = [0.0; 4];
        var q2: f32[4] = [0.0; 4];
        for c in 4 {
            p2[c] = av2[c] + ov2[c] * wo2;
            q2[c] = nv2[c] * wr2;
        }
        b2[0] = p2[0]; b2[1] = p2[1]; b2[2] = p2[2]; b2[3] = p2[3];
        a2[0] = q2[0]; a2[1] = q2[1]; a2[2] = q2[2]; a2[3] = q2[3];

        let av3: f32[4] = [a2[4], a2[5], a2[6], a2[7]];
        let ov3: f32[4] = [w_vk[0], w_vk[1], w_vk[2], w_vk[3]];
        let nv3: f32[4] = [w_vk[4], w_vk[5], w_vk[6], w_vk[7]];
        let wo3 = -w_tab[idx3];
        let wr3 = -w_rev[idx3];
        var p3: f32[4] = [0.0; 4];
        var q3: f32[4] = [0.0; 4];
        for c in 4 {
            p3[c] = av3[c] + ov3[c] * wo3;
            q3[c] = nv3[c] * wr3;
        }
        b2[4] = p3[0]; b2[5] = p3[1]; b2[6] = p3[2]; b2[7] = p3[3];
        a2[4] = q3[0]; a2[5] = q3[1]; a2[6] = q3[2]; a2[7] = q3[3];
    }

    for g in 64 {
        let i = g * 4;
        let s = i * 4;
        let d = g * 24;
        guard i >= 0 && i + 3 < 256 && s >= 0 && s + 15 < 1024 && d >= 0 && d + 23 < 1536 else { break; }
        out_pcm[d] = out4[s];           out_pcm[d + 1] = out4[s + 1];   out_pcm[d + 2] = out4[s + 2];
        out_pcm[d + 3] = lfe[i];        out_pcm[d + 4] = out4[s + 3];   out_pcm[d + 5] = ch5[i];
        out_pcm[d + 6] = out4[s + 4];   out_pcm[d + 7] = out4[s + 5];   out_pcm[d + 8] = out4[s + 6];
        out_pcm[d + 9] = lfe[i + 1];    out_pcm[d + 10] = out4[s + 7];  out_pcm[d + 11] = ch5[i + 1];
        out_pcm[d + 12] = out4[s + 8];  out_pcm[d + 13] = out4[s + 9];  out_pcm[d + 14] = out4[s + 10];
        out_pcm[d + 15] = lfe[i + 2];   out_pcm[d + 16] = out4[s + 11]; out_pcm[d + 17] = ch5[i + 2];
        out_pcm[d + 18] = out4[s + 12]; out_pcm[d + 19] = out4[s + 13]; out_pcm[d + 20] = out4[s + 14];
        out_pcm[d + 21] = lfe[i + 3];   out_pcm[d + 22] = out4[s + 15]; out_pcm[d + 23] = ch5[i + 3];
    }
}

// 4x-unrolled checkfree planar-to-interleaved 6-channel PCM gather for AC-3/E-AC-3 5.1 (`256` frames).
checkfree fn ac3_interleave_6ch(planar: const f32[:], out_pcm: f32[:]) {
    guard planar.len >= 1536 && out_pcm.len >= 1536 else { return; }
    let c0 = planar[0..256];
    let c1 = planar[256..512];
    let c2 = planar[512..768];
    let c3 = planar[768..1024];
    let c4 = planar[1024..1280];
    let c5 = planar[1280..1536];
    for g in 64 {
        let i = g * 4;
        let d = g * 24;
        guard i >= 0 && i + 3 < 256 && d >= 0 && d + 23 < 1536 else { break; }
        out_pcm[d] = c0[i];      out_pcm[d + 1] = c1[i];      out_pcm[d + 2] = c2[i];
        out_pcm[d + 3] = c3[i];  out_pcm[d + 4] = c4[i];      out_pcm[d + 5] = c5[i];
        out_pcm[d + 6] = c0[i + 1];  out_pcm[d + 7] = c1[i + 1];  out_pcm[d + 8] = c2[i + 1];
        out_pcm[d + 9] = c3[i + 1];  out_pcm[d + 10] = c4[i + 1]; out_pcm[d + 11] = c5[i + 1];
        out_pcm[d + 12] = c0[i + 2]; out_pcm[d + 13] = c1[i + 2]; out_pcm[d + 14] = c2[i + 2];
        out_pcm[d + 15] = c3[i + 2]; out_pcm[d + 16] = c4[i + 2]; out_pcm[d + 17] = c5[i + 2];
        out_pcm[d + 18] = c0[i + 3]; out_pcm[d + 19] = c1[i + 3]; out_pcm[d + 20] = c2[i + 3];
        out_pcm[d + 21] = c3[i + 3]; out_pcm[d + 22] = c4[i + 3]; out_pcm[d + 23] = c5[i + 3];
    }
}

// Applies the 256-sample KBD overlap-add window to `time_512[0..512]`, writing 256 PCM samples into `out_pcm` at `ch_slot` stride `out_ch`.
checkfree fn ac3_window_ola_channel(
    time_512: const f32[:],
    ola_256:  f32[:],
    out_pcm:  f32[:],
    ch_slot:  i64,
    out_ch:   i64,
) {
    guard time_512.len >= 512 && ola_256.len >= 256 else { return; }
    guard out_ch > 0 && ch_slot >= 0 && ch_slot < out_ch && out_pcm.len >= 256 * out_ch else { return; }
    if out_ch == 2 {
        guard (ch_slot == 0 || ch_slot == 1) && out_pcm.len >= 512 else { return; }
        let dst = out_pcm[ch_slot..];
        guard dst.len >= 511 else { return; }
        for i in 256 {
            let pcm = time_512[i] * AC3_WIN_256[i] + ola_256[i];
            ola_256[i] = time_512[256 + i] * AC3_WIN_256[255 - i];
            dst[(i << 1) & 510] = pcm;
        }
        return;
    }
    if out_ch == 1 {
        guard out_pcm.len >= 256 else { return; }
        for i in 256 {
            let pcm = time_512[i] * AC3_WIN_256[i] + ola_256[i];
            ola_256[i] = time_512[256 + i] * AC3_WIN_256[255 - i];
            out_pcm[i] = pcm;
        }
        return;
    }
    for i in 256 {
        let pcm = time_512[i] * AC3_WIN_256[i] + ola_256[i];
        ola_256[i] = time_512[256 + i] * AC3_WIN_256[255 - i];
        let dst_idx = i * out_ch + ch_slot;
        guard dst_idx >= 0 && dst_idx < out_pcm.len else { break; }
        out_pcm[dst_idx] = pcm;
    }
}

// Unpacks `num_grps` 7-bit differential exponent triples (`EXP_UNPACK`) using strategy `exp_str` (`1=D15, 2=D25, 3=D45`).
//
// Example:
//   // D15 (`rep = 1`): code 62 -> deltas [0, 0, 0] -> 3 exponents unchanged
checkfree fn ac3_decode_exponents(
    br:       BitReader&,
    src:      const u8[:],
    exp_str:  i64,
    num_grps: i64,
    abs_exp:  i8,
    dst:      i8[:],
    start:    i64,
) -> CodecError {
    guard exp_str >= 1 && exp_str <= 3 && num_grps >= 0 && start >= 0 else {
        return CodecError.CorruptedBitstream;
    }
    let rep: i64 = 1 << ((exp_str - 1) as! u64);
    var prev: i32 = abs_exp;
    guard prev >= 0 && prev <= 24 else { return CodecError.CorruptedBitstream; }
    var idx: i64 = start;
    var bpos = br.byte_pos;
    var bbuf = br.bit_buf;
    var bcnt = br.bit_count;
    defer {
        br.byte_pos = bpos;
        br.bit_buf = bbuf;
        br.bit_count = bcnt;
    }

    for _ in num_grps {
        if bcnt < 7 {
            ac3_leaf_refill(bpos, bbuf, bcnt, src);
            guard bcnt >= 7 else { return CodecError.NeedMoreInput; }
        }
        let code: i64 = (bbuf >> 57) as! i64;
        bbuf <<= 7;
        bcnt -= 7;
        guard code >= 0 && code < 125 else { return CodecError.CorruptedBitstream; }
        let base = code * 3;
        guard base >= 0 && base < AC3_EXP_UNPACK.len - 2 else { return CodecError.CorruptedBitstream; }
        let d0 = prev + AC3_EXP_UNPACK[base];
        let d1 = d0 + AC3_EXP_UNPACK[base + 1];
        let d2 = d1 + AC3_EXP_UNPACK[base + 2];
        guard d0 >= 0 && d0 <= 24 && d1 >= 0 && d1 <= 24 && d2 >= 0 && d2 <= 24 else {
            return CodecError.CorruptedBitstream;
        }
        prev = d2;
        let p0 = d0 as! i8;
        let p1 = d1 as! i8;
        let p2 = d2 as! i8;
        let di = idx;
        if di >= 0 && rep == 1 && di < dst.len - 2 {
            dst[di] = p0;
            dst[di + 1] = p1;
            dst[di + 2] = p2;
            idx = di + 3;
        } else if di >= 0 && rep == 2 && di < dst.len - 5 {
            dst[di] = p0; dst[di + 1] = p0;
            dst[di + 2] = p1; dst[di + 3] = p1;
            dst[di + 4] = p2; dst[di + 5] = p2;
            idx = di + 6;
        } else if di >= 0 && rep == 4 && di < dst.len - 11 {
            dst[di] = p0; dst[di + 1] = p0; dst[di + 2] = p0; dst[di + 3] = p0;
            dst[di + 4] = p1; dst[di + 5] = p1; dst[di + 6] = p1; dst[di + 7] = p1;
            dst[di + 8] = p2; dst[di + 9] = p2; dst[di + 10] = p2; dst[di + 11] = p2;
            idx = di + 12;
        } else {
            for _ in rep {
                if idx >= 0 && idx < dst.len { dst[idx] = p0; }
                idx += 1;
            }
            for _ in rep {
                if idx >= 0 && idx < dst.len { dst[idx] = p1; }
                idx += 1;
            }
            for _ in rep {
                if idx >= 0 && idx < dst.len { dst[idx] = p2; }
                idx += 1;
            }
        }
    }
    return CodecError.None;
}

// Decodes AC-3 / E-AC-3 coupling or spectral-extension band structure into `n_bands` and `bnd_sz`.
fn ac3_decode_band_structure(
    br:         BitReader&,
    src:        const u8[:],
    blk:        i64,
    is_eac3:    bool,
    start_sb:   i64,
    end_sb:     i64,
    def_struct: const u8[:],
    bnd_struct: u8[:],
    bnd_sz:     u8[:],
) -> i64, CodecError {
    let n_sb = end_sb - start_sb;
    guard start_sb >= 0 && n_sb >= 1 && n_sb <= 22 && start_sb + n_sb <= bnd_struct.len && bnd_sz.len >= n_sb else {
        return 0, CodecError.InvalidHeader;
    }
    if blk == 0 {
        for i in bnd_struct.len {
            bnd_struct[i] = if i < def_struct.len { def_struct[i] } else { 0 };
        }
    }
    var read_bits = !is_eac3;
    if is_eac3 {
        let fl, ok = br.read_u32(src, 1);
        guard ok else { return 0, CodecError.NeedMoreInput; }
        read_bits = fl != 0;
    }
    if read_bits {
        for s in 0..(n_sb - 1) {
            let v, ok = br.read_u32(src, 1);
            guard ok else { return 0, CodecError.NeedMoreInput; }
            bnd_struct[start_sb + 1 + s] = v as! u8;
        }
    }
    var n_bands = n_sb;
    var bnd: i64 = 0;
    bnd_sz[0] = 12;
    for s in 1..n_sb {
        if bnd_struct[start_sb + s] != 0 {
            n_bands -= 1;
            bnd_sz[bnd] += 12;
        } else {
            bnd += 1;
            bnd_sz[bnd] = 12;
        }
    }
    return n_bands, CodecError.None;
}

inline fn ac3_finalize_mask(ex: i16, bp: i16, dbknee: i16, hth: i16) -> i16 {
    let e_adj: i16 = if bp < dbknee { ex + ((dbknee - bp) >> 2) } else { ex };
    return if e_adj > hth { e_adj } else { hth };
}

struct Ac3BitAllocCfg {
    fscod:    i64  = 0,
    sr_shift: u8   = 0,
    start:    i64  = 0,
    end_bin:  i64  = 0,
    fgain:    i16  = 0,
    snroffst: i32  = 0,
    sdecay:   i16  = 0,
    fdecay:   i16  = 0,
    sgain:    i16  = 0,
    dbknee:   i16  = 0,
    floor:    i16  = 0,
    dba_mode: u8   = 2,
    dba_nseg: u8   = 0,
    is_lfe:   bool = false,
    is_cpl:   bool = false,
    cplfleak: i32  = 0,
    cplsleak: i32  = 0,
    is_aht:   bool = false,
}

// Runs ATSC A/52A/B Section 7.2 bit allocation (PSD, masking curve, DBA, BAP/HEBAP lookup).
checkfree fn ac3_bit_alloc(
    cfg:  const Ac3BitAllocCfg&,
    exps: const i8[:],
    bap:  u8[:],
    ba:   Ac3BitAllocScratch&,
) {
    let fscod = cfg.fscod;
    let start = cfg.start;
    let end_bin = cfg.end_bin;
    guard fscod >= 0 && fscod < 3 else { return; }
    guard start >= 0 && end_bin > start && end_bin <= 253 else { return; }

    let psd = ba.psd[..];
    let bndpsd = ba.bndpsd[..];
    let mask = ba.mask[..];
    guard exps.len >= 256 && bap.len >= 256 && psd.len >= 256 && bndpsd.len >= 50 && mask.len >= 50 else { return; }

    let snroffst = cfg.snroffst;
    let dba_mode = cfg.dba_mode;
    if snroffst == -960 && dba_mode != 1 {
        for k in start..end_bin {
            bap[k] = 0;
        }
        return;
    }

    for k in start..end_bin {
        psd[k] = 3072 - ((exps[k] as i16) << 7);
    }

    let bnd_start: i64 = AC3_BIN_TO_BAND[start];
    let bnd_end:   i64 = (AC3_BIN_TO_BAND[end_bin - 1] as i64) + 1;
    let hth_base = fscod * 50;
    guard bnd_start >= 0 && bnd_start <= bnd_end && bnd_end <= 50 else { return; }
    guard hth_base >= 0 && hth_base + bnd_end <= AC3_HTH_TAB.len else { return; }
    let lim28 = if start == 0 { min(bnd_end, 28) } else { bnd_start };
    if start == 0 {
        guard lim28 >= 0 && lim28 <= bndpsd.len && lim28 <= psd.len else { return; }
        for bnd in lim28 {
            bndpsd[bnd] = psd[bnd];
        }
    }
    guard lim28 >= 0 && lim28 <= bnd_end else { return; }
    for bnd in lim28..bnd_end {
        let b_s: i64 = AC3_BAND_START[bnd];
        let b_e: i64 = AC3_BAND_START[bnd + 1];
        let k0 = max(start, b_s);
        let k1 = min(end_bin, b_e);
        guard k0 >= 0 && k0 < k1 && k1 <= 256 else { continue; }
        var v: i32 = psd[k0];
        for k in (k0 + 1)..k1 {
            v = ac3_logadd_i32(v, psd[k]);
        }
        bndpsd[bnd] = v as! i16;
    }

    let sr_shift = cfg.sr_shift;
    let fgain = cfg.fgain;
    let sgain = cfg.sgain;
    let dbknee = cfg.dbknee;
    let is_lfe = cfg.is_lfe;
    let eff_fdecay: i16 = cfg.fdecay >> sr_shift;
    let eff_sdecay: i16 = cfg.sdecay >> sr_shift;
    var fastleak: i16 = 0;
    var slowleak: i16 = 0;
    var lc:       i16 = 0;
    var bnd_i:    i64 = bnd_start;

    if start == 0 {
        guard bnd_end >= 1 else { return; }
        let bp0 = bndpsd[0];
        let next0 = if bnd_end > 1 { bndpsd[1] } else { 0 };
        lc = ac3_calc_lowcomp1(0, bp0, next0, 0);
        mask[0] = ac3_finalize_mask(bp0 - fgain - lc, bp0, dbknee, AC3_HTH_TAB[hth_base]);
        if bnd_end > 1 {
            let bp1 = bndpsd[1];
            let next1 = if bnd_end > 2 { bndpsd[2] } else { 0 };
            lc = ac3_calc_lowcomp1(lc, bp1, next1, 1);
            mask[1] = ac3_finalize_mask(bp1 - fgain - lc, bp1, dbknee, AC3_HTH_TAB[hth_base + 1]);
        }
        let begin = min(bnd_end, 7);
        guard begin >= 0 && begin <= bndpsd.len && bnd_end <= bndpsd.len else { return; }
        var stop_bnd = begin;
        for bnd in 2..begin {
            let bp = bndpsd[bnd];
            if !(is_lfe && bnd == 6) {
                let nb = if bnd + 1 < bnd_end { bndpsd[bnd + 1] } else { 0 };
                lc = ac3_calc_lowcomp1(lc, bp, nb, bnd);
            }
            fastleak = bp - fgain;
            slowleak = bp - sgain;
            mask[bnd] = ac3_finalize_mask(fastleak - lc, bp, dbknee, AC3_HTH_TAB[hth_base + bnd]);
            if !(is_lfe && bnd == 6) && bnd + 1 < bnd_end && bp <= bndpsd[bnd + 1] {
                stop_bnd = bnd + 1;
                break;
            }
        }
        bnd_i = stop_bnd;
    } else if cfg.is_cpl {
        fastleak = ((cfg.cplfleak << 8) + 768) as! i16;
        slowleak = ((cfg.cplsleak << 8) + 768) as! i16;
    } else {
        guard bnd_i >= 0 && bnd_i < bndpsd.len else { return; }
        fastleak = bndpsd[bnd_i] - fgain;
        slowleak = bndpsd[bnd_i] - sgain;
    }

    let end1 = min(bnd_end, 22);
    if bnd_i < end1 {
        guard bnd_i >= 0 && end1 <= bndpsd.len else { return; }
        for bnd in bnd_i..end1 {
            let bp = bndpsd[bnd];
            if is_lfe && bnd == 7 {
                mask[bnd] = ac3_finalize_mask(bp - fgain, bp, dbknee, AC3_HTH_TAB[hth_base + bnd]);
                continue;
            }
            if !(is_lfe && bnd == 6) {
                let nb = if bnd + 1 < bnd_end { bndpsd[bnd + 1] } else { 0 };
                lc = ac3_calc_lowcomp1(lc, bp, nb, bnd);
            }
            fastleak = max(fastleak - eff_fdecay, bp - fgain);
            slowleak = max(slowleak - eff_sdecay, bp - sgain);
            let ex = max(fastleak - lc, slowleak);
            mask[bnd] = ac3_finalize_mask(ex, bp, dbknee, AC3_HTH_TAB[hth_base + bnd]);
        }
    }

    let start22 = max(bnd_start, 22);
    guard start22 >= 0 else { return; }
    for bnd in start22..bnd_end {
        let bp = bndpsd[bnd];
        fastleak = max(fastleak - eff_fdecay, bp - fgain);
        slowleak = max(slowleak - eff_sdecay, bp - sgain);
        let ex = max(fastleak, slowleak);
        mask[bnd] = ac3_finalize_mask(ex, bp, dbknee, AC3_HTH_TAB[hth_base + bnd]);
    }

    if dba_mode == 0 || dba_mode == 1 {
        let dba_off = ba.dba_off[..];
        let dba_len = ba.dba_len[..];
        let dba_val = ba.dba_val[..];
        var bnd = bnd_start;
        let nseg_raw: i64 = cfg.dba_nseg;
        let nseg = min(nseg_raw, 8);
        guard nseg >= 0 && nseg <= dba_off.len && nseg <= dba_val.len && nseg <= dba_len.len else { return; }
        for s in nseg {
            bnd += dba_off[s];
            if bnd >= 50 { break; }
            let dv:    i16 = dba_val[s];
            let delta: i16 = if dv < 4 { (dv - 4) * 128 } else { (dv - 3) * 128 };
            let slen:  i64 = dba_len[s];
            for _ in slen {
                if bnd >= 0 && bnd < 50 {
                    mask[bnd] += delta;
                }
                bnd += 1;
            }
        }
    }

    let floor = cfg.floor;
    let bap_tab = if !cfg.is_aht { AC3_BAP_TAB[..] } else { EAC3_HEBAP_TAB[..] };
    guard bap_tab.len >= 64 else { return; }
    if start == 0 {
        guard lim28 >= 0 && lim28 <= mask.len && lim28 <= psd.len && lim28 <= bap.len else { return; }
        for bnd in lim28 {
            let mv = max(mask[bnd] - snroffst - floor, 0);
            let qm: i32 = (mv & 0x1FE0) + floor;
            var addr: i64 = (psd[bnd] - qm) >> 5;
            if addr < 0 { addr = 0; }
            if addr > 63 { addr = 63; }
            bap[bnd] = bap_tab[addr & 63];
        }
    }
    for bnd in lim28..bnd_end {
        let b_s: i64 = AC3_BAND_START[bnd];
        let b_e: i64 = AC3_BAND_START[bnd + 1];
        let k0 = max(start, b_s);
        let k1 = min(end_bin, b_e);
        guard k0 >= 0 && k0 <= k1 && k1 <= 256 else { continue; }
        let mv = max(mask[bnd] - snroffst - floor, 0);
        let qm: i32 = (mv & 0x1FE0) + floor;
        for k in k0..k1 {
            var addr: i64 = (psd[k] - qm) >> 5;
            if addr < 0 { addr = 0; }
            if addr > 63 { addr = 63; }
            bap[k] = bap_tab[addr & 63];
        }
    }
}

// Grouped quantized mantissa reservoir shared across channels within one audio block (`bap = 1, 2, 4`).
struct Ac3MantGroups {
    b1_cnt: i32 = 0,
    b2_cnt: i32 = 0,
    b4_cnt: i32 = 0,
    b1_f0:  f32 = 0.0,
    b1_f1:  f32 = 0.0,
    b2_f0:  f32 = 0.0,
    b2_f1:  f32 = 0.0,
    b4_f0:  f32 = 0.0,
}

// Reads one AC-3 quantized mantissa for `bap` (`1..15`), returning `[-1.0, 1.0)` float scalar.
fn ac3_read_mant(br: BitReader&, src: const u8[:], mg: Ac3MantGroups&, bap: u8) -> f32, CodecError {
    if bap == 1 {
        if mg.b1_cnt == 0 {
            let v, ok = br.read_u32(src, 5);
            guard ok else { return 0.0, CodecError.NeedMoreInput; }
            guard v < 27 else { return 0.0, CodecError.CorruptedBitstream; }
            let vi: i64 = v;
            mg.b1_f0 = AC3_BAP1_1[vi];
            mg.b1_f1 = AC3_BAP1_2[vi];
            mg.b1_cnt = 2;
            return AC3_BAP1_0[vi], CodecError.None;
        }
        mg.b1_cnt -= 1;
        return if mg.b1_cnt == 1 { mg.b1_f0 } else { mg.b1_f1 }, CodecError.None;
    }
    if bap == 2 {
        if mg.b2_cnt == 0 {
            let v, ok = br.read_u32(src, 7);
            guard ok else { return 0.0, CodecError.NeedMoreInput; }
            guard v < 125 else { return 0.0, CodecError.CorruptedBitstream; }
            let vi: i64 = v;
            mg.b2_f0 = AC3_BAP2_1[vi];
            mg.b2_f1 = AC3_BAP2_2[vi];
            mg.b2_cnt = 2;
            return AC3_BAP2_0[vi], CodecError.None;
        }
        mg.b2_cnt -= 1;
        return if mg.b2_cnt == 1 { mg.b2_f0 } else { mg.b2_f1 }, CodecError.None;
    }
    if bap == 3 {
        let v, ok = br.read_u32(src, 3);
        guard ok else { return 0.0, CodecError.NeedMoreInput; }
        guard v < 7 else { return 0.0, CodecError.CorruptedBitstream; }
        return AC3_QNT_7[v as i64], CodecError.None;
    }
    if bap == 4 {
        if mg.b4_cnt == 0 {
            let v, ok = br.read_u32(src, 7);
            guard ok else { return 0.0, CodecError.NeedMoreInput; }
            guard v < 121 else { return 0.0, CodecError.CorruptedBitstream; }
            let vi: i64 = v;
            mg.b4_f0 = AC3_BAP4_1[vi];
            mg.b4_cnt = 1;
            return AC3_BAP4_0[vi], CodecError.None;
        }
        mg.b4_cnt = 0;
        return mg.b4_f0, CodecError.None;
    }
    if bap == 5 {
        let v, ok = br.read_u32(src, 4);
        guard ok else { return 0.0, CodecError.NeedMoreInput; }
        guard v < 15 else { return 0.0, CodecError.CorruptedBitstream; }
        return AC3_QNT_15[v as i64], CodecError.None;
    }
    guard bap >= 6 && bap <= 15 else { return 0.0, CodecError.CorruptedBitstream; }
    let bits: i32 = AC3_QNT_BITS[bap as i64];
    let sval, ok = br.read_i32_signed(src, bits);
    guard ok else { return 0.0, CodecError.NeedMoreInput; }
    let denom = ((1 as i32) << ((bits - 1) as! u32)) as f32;
    return sval / denom, CodecError.None;
}

// Cold EOF byte-by-byte refill helper extracted without loops so GCC cannot vectorize the caller.
checkfree inline fn ac3_leaf_refill_tail(bpos: i64&, bbuf: u64&, bcnt: i32&, src: const u8[:]) {
    var bp2 = bpos;
    if bp2 >= 0 && bp2 < src.len && bcnt <= 56 {
        bbuf |= (src[bp2] as u64) << ((56 - bcnt) as! u64);
        bcnt += 8;
        bp2 += 1;
        if bp2 < src.len && bcnt <= 56 {
            bbuf |= (src[bp2] as u64) << ((56 - bcnt) as! u64);
            bcnt += 8;
            bp2 += 1;
            if bp2 < src.len && bcnt <= 56 {
                bbuf |= (src[bp2] as u64) << ((56 - bcnt) as! u64);
                bcnt += 8;
                bp2 += 1;
            }
        }
    }
    bpos = bp2;
}

// Inline zero-call MSB-first refill helper for leaf mantissa/exponent loops.
checkfree inline fn ac3_leaf_refill(bpos: i64&, bbuf: u64&, bcnt: i32&, src: const u8[:]) {
    let bp = bpos;
    if bp >= 0 && bp < src.len - 3 {
        let w: u64 = ((src[bp] as u64) << 24) | ((src[bp + 1] as u64) << 16) |
            ((src[bp + 2] as u64) << 8) | src[bp + 3];
        bbuf |= w << ((32 - bcnt) as! u64);
        bcnt += 32;
        bpos = bp + 4;
    } else {
        ac3_leaf_refill_tail(bpos, bbuf, bcnt, src);
    }
}

// Decodes standard AC-3 transform coefficients for one channel (`bap`, `exps`) into `specs`.
checkfree fn ac3_decode_mantissas_ch(
    bap:       const u8[:],
    exps:      const i8[:],
    specs:     f32[:],
    br:        BitReader&,
    src:       const u8[:],
    mg:        Ac3MantGroups&,
    dith_lfsr: u32&,
    start:     i64,
    end_bin:   i64,
    dither:    bool,
) -> CodecError {
    guard start >= 0 && start <= end_bin && end_bin <= 256 else { return CodecError.CorruptedBitstream; }
    guard bap.len >= 256 && exps.len >= 256 && specs.len >= 256 else { return CodecError.InvalidHeader; }
    let dtab = AC3_DITH_F32[..];
    let ipow2 = AC3_INV_POW2[..];
    let mpow2 = AC3_MANT_POW2[..];
    let qbits = AC3_QNT_BITS[..];
    guard dtab.len >= 1028 && ipow2.len >= 32 && mpow2.len >= 64 && qbits.len >= 16 else {
        return CodecError.InvalidHeader;
    }

    var bpos = br.byte_pos;
    var bbuf = br.bit_buf;
    var bcnt = br.bit_count;
    var b1_c = mg.b1_cnt;
    var b2_c = mg.b2_cnt;
    var b4_c = mg.b4_cnt;
    var didx: i64 = dith_lfsr;
    didx &= AC3_DITH_MASK;

    defer {
        br.byte_pos = bpos;
        br.bit_buf = bbuf;
        br.bit_count = bcnt;
        mg.b1_cnt = b1_c;
        mg.b2_cnt = b2_c;
        mg.b4_cnt = b4_c;
        dith_lfsr = ((didx + 1) & AC3_DITH_MASK) as! u32;
    }

    var k = start;
    while k < end_bin {
        guard k >= 0 && k < 256 else { break; }
        let b = bap[k];
        if b == 0 {
            if !dither {
                while k < end_bin && k >= 0 && k < 256 && bap[k] == 0 {
                    specs[k] = 0.0;
                    k += 1;
                }
            } else {
                while k >= 0 && k + 3 < end_bin && k < 253 {
                    if (bap[k] | bap[k + 1] | bap[k + 2] | bap[k + 3]) != 0 {
                        break;
                    }
                    let di = didx & AC3_DITH_MASK;
                    let dv: f32[4] = [dtab[di], dtab[di + 1], dtab[di + 2], dtab[di + 3]];
                    let e0 = exps[k];
                    let e1 = exps[k + 1];
                    let e2 = exps[k + 2];
                    let e3 = exps[k + 3];
                    if e0 == e1 && e0 == e2 && e0 == e3 {
                        let sc = ipow2[(e0 as i64) & 31];
                        var sv: f32[4] = [0.0; 4];
                        for c in 4 {
                            sv[c] = dv[c] * sc;
                        }
                        specs[k] = sv[0];
                        specs[k + 1] = sv[1];
                        specs[k + 2] = sv[2];
                        specs[k + 3] = sv[3];
                    } else {
                        specs[k] = dv[0] * ipow2[(e0 as i64) & 31];
                        specs[k + 1] = dv[1] * ipow2[(e1 as i64) & 31];
                        specs[k + 2] = dv[2] * ipow2[(e2 as i64) & 31];
                        specs[k + 3] = dv[3] * ipow2[(e3 as i64) & 31];
                    }
                    didx = (di + 4) & AC3_DITH_MASK;
                    k += 4;
                }
                while k < end_bin && k >= 0 && k < 256 && bap[k] == 0 {
                    let di = didx & AC3_DITH_MASK;
                    specs[k] = dtab[di] * ipow2[(exps[k] as i64) & 31];
                    didx = (di + 1) & AC3_DITH_MASK;
                    k += 1;
                }
            }
            continue;
        }
        if b >= 6 {
            while k < end_bin {
                guard k >= 0 && k < 256 else { break; }
                let b_i64: i64 = bap[k];
                if b_i64 < 6 { break; }
                guard b_i64 <= 15 else { return CodecError.CorruptedBitstream; }
                if bcnt < 16 {
                    ac3_leaf_refill(bpos, bbuf, bcnt, src);
                }
                let bits: i32 = qbits[b_i64];
                guard bcnt >= bits else { return CodecError.NeedMoreInput; }
                let sval = ((bbuf as! i64) >> ((64 - bits) as! u64)) as! i32;
                bbuf <<= (bits as! u64);
                bcnt -= bits;
                let e: i64 = exps[k];
                specs[k] = sval * mpow2[(e + bits - 1) & 63];
                k += 1;
            }
            continue;
        }
        if bcnt < 16 {
            ac3_leaf_refill(bpos, bbuf, bcnt, src);
        }
        match b {
            1 => {
                if b1_c == 0 && k + 2 < end_bin && k + 2 < 256 && bap[k + 1] == 1 && bap[k + 2] == 1 {
                    while k >= 0 && k + 2 < end_bin && k < 254 && bap[k] == 1 && bap[k + 1] == 1 && bap[k + 2] == 1 {
                        if bcnt < 5 {
                            ac3_leaf_refill(bpos, bbuf, bcnt, src);
                        }
                        guard bcnt >= 5 else { return CodecError.NeedMoreInput; }
                        let v: i64 = (bbuf >> 59) as! i64;
                        bbuf <<= 5;
                        bcnt -= 5;
                        guard v >= 0 && v < 27 else { return CodecError.CorruptedBitstream; }
                        specs[k] = AC3_BAP1_0[v] * ipow2[(exps[k] as i64) & 31];
                        specs[k + 1] = AC3_BAP1_1[v] * ipow2[(exps[k + 1] as i64) & 31];
                        specs[k + 2] = AC3_BAP1_2[v] * ipow2[(exps[k + 2] as i64) & 31];
                        k += 3;
                    }
                    continue;
                }
                var m: f32 = 0.0;
                if b1_c == 0 {
                    guard bcnt >= 5 else { return CodecError.NeedMoreInput; }
                    let v: i64 = (bbuf >> 59) as! i64;
                    bbuf <<= 5;
                    bcnt -= 5;
                    guard v >= 0 && v < 27 else { return CodecError.CorruptedBitstream; }
                    b1_c = 2;
                    mg.b1_f0 = AC3_BAP1_1[v];
                    mg.b1_f1 = AC3_BAP1_2[v];
                    m = AC3_BAP1_0[v];
                } else if b1_c == 2 {
                    b1_c = 1;
                    m = mg.b1_f0;
                } else {
                    b1_c = 0;
                    m = mg.b1_f1;
                }
                specs[k] = m * ipow2[(exps[k] as i64) & 31];
                k += 1;
            },
            2 => {
                if b2_c == 0 && k + 2 < end_bin && k + 2 < 256 && bap[k + 1] == 2 && bap[k + 2] == 2 {
                    while k >= 0 && k + 2 < end_bin && k < 254 && bap[k] == 2 && bap[k + 1] == 2 && bap[k + 2] == 2 {
                        if bcnt < 7 {
                            ac3_leaf_refill(bpos, bbuf, bcnt, src);
                        }
                        guard bcnt >= 7 else { return CodecError.NeedMoreInput; }
                        let v: i64 = (bbuf >> 57) as! i64;
                        bbuf <<= 7;
                        bcnt -= 7;
                        guard v >= 0 && v < 125 else { return CodecError.CorruptedBitstream; }
                        specs[k] = AC3_BAP2_0[v] * ipow2[(exps[k] as i64) & 31];
                        specs[k + 1] = AC3_BAP2_1[v] * ipow2[(exps[k + 1] as i64) & 31];
                        specs[k + 2] = AC3_BAP2_2[v] * ipow2[(exps[k + 2] as i64) & 31];
                        k += 3;
                    }
                    continue;
                }
                var m: f32 = 0.0;
                if b2_c == 0 {
                    guard bcnt >= 7 else { return CodecError.NeedMoreInput; }
                    let v: i64 = (bbuf >> 57) as! i64;
                    bbuf <<= 7;
                    bcnt -= 7;
                    guard v >= 0 && v < 125 else { return CodecError.CorruptedBitstream; }
                    b2_c = 2;
                    mg.b2_f0 = AC3_BAP2_1[v];
                    mg.b2_f1 = AC3_BAP2_2[v];
                    m = AC3_BAP2_0[v];
                } else if b2_c == 2 {
                    b2_c = 1;
                    m = mg.b2_f0;
                } else {
                    b2_c = 0;
                    m = mg.b2_f1;
                }
                specs[k] = m * ipow2[(exps[k] as i64) & 31];
                k += 1;
            },
            3 => {
                guard bcnt >= 3 else { return CodecError.NeedMoreInput; }
                let v: i64 = (bbuf >> 61) as! i64;
                bbuf <<= 3;
                bcnt -= 3;
                guard v >= 0 && v < 7 else { return CodecError.CorruptedBitstream; }
                specs[k] = AC3_QNT_7[v] * ipow2[(exps[k] as i64) & 31];
                k += 1;
            },
            4 => {
                if b4_c == 0 && k + 1 < end_bin && k + 1 < 256 && bap[k + 1] == 4 {
                    guard bcnt >= 7 else { return CodecError.NeedMoreInput; }
                    let v: i64 = (bbuf >> 57) as! i64;
                    bbuf <<= 7;
                    bcnt -= 7;
                    guard v >= 0 && v < 121 else { return CodecError.CorruptedBitstream; }
                    specs[k] = AC3_BAP4_0[v] * ipow2[(exps[k] as i64) & 31];
                    specs[k + 1] = AC3_BAP4_1[v] * ipow2[(exps[k + 1] as i64) & 31];
                    k += 2;
                    continue;
                }
                var m: f32 = 0.0;
                if b4_c == 0 {
                    guard bcnt >= 7 else { return CodecError.NeedMoreInput; }
                    let v: i64 = (bbuf >> 57) as! i64;
                    bbuf <<= 7;
                    bcnt -= 7;
                    guard v >= 0 && v < 121 else { return CodecError.CorruptedBitstream; }
                    b4_c = 1;
                    mg.b4_f0 = AC3_BAP4_1[v];
                    m = AC3_BAP4_0[v];
                } else {
                    b4_c = 0;
                    m = mg.b4_f0;
                }
                specs[k] = m * ipow2[(exps[k] as i64) & 31];
                k += 1;
            },
            _ => {
                guard bcnt >= 4 else { return CodecError.NeedMoreInput; }
                let v: i64 = (bbuf >> 60) as! i64;
                bbuf <<= 4;
                bcnt -= 4;
                guard v >= 0 && v < 15 else { return CodecError.CorruptedBitstream; }
                specs[k] = AC3_QNT_15[v] * ipow2[(exps[k] as i64) & 31];
                k += 1;
            },
        }
    }
    return CodecError.None;
}

// In-place 6-point E-AC-3 AHT IDCT (ATSC A/52B Section E.3.3, 24-bit fixed-point).
checkfree fn eac3_idct6(pm: i32[:]) {
    guard pm.len >= 6 else { return; }
    let C0: i64 = 10273905;
    let C1: i64 = 11863283;
    let C2: i64 = 3070444;

    let odd1:   i32 = pm[1] - pm[3] - pm[5];
    let even2:  i32 = ((pm[2] * C0) >> 23) as! i32;
    let tmp1:   i32 = ((pm[4] * C1) >> 23) as! i32;
    let odd0_t: i32 = (((pm[1] + pm[5]) * C2) >> 23) as! i32;

    var even0: i32 = pm[0] + (tmp1 >> 1);
    let even1: i32 = pm[0] - tmp1;
    let tmp2 = even0;
    even0 = tmp2 + even2;
    let even2_f: i32 = tmp2 - even2;

    let odd0: i32 = odd0_t + pm[1] + pm[3];
    let odd2: i32 = odd0_t + pm[5] - pm[3];

    pm[0] = even0 + odd0;
    pm[1] = even1 + odd1;
    pm[2] = even2_f + odd2;
    pm[3] = even2_f - odd2;
    pm[4] = even1 - odd1;
    pm[5] = even0 - odd0;
}

// Decodes E-AC-3 Adaptive Hybrid Transform (AHT) 6-block pre-mantissas for `ch_slot` (`0=CPL, 1..6`).
fn eac3_decode_aht_ch(
    dec:       Ac3Decoder&,
    br:        BitReader&,
    src:       const u8[:],
    ch_slot:   i64,
    start:     i64,
    end_bin:   i64,
    nfchans:   i64,
    ch_in_cpl: const u8[:],
) -> CodecError {
    guard ch_slot >= 0 && ch_slot < 7 && start >= 0 && end_bin <= 253 else {
        return CodecError.InvalidHeader;
    }
    let ch_off = ch_slot * 256;
    if ch_slot == 0 {
        for k in 256 {
            dec.cpl_aht_bap[k] = dec.ch_bap[k];
        }
    }

    let gaq_mode, okm = br.read_u32(src, 2);
    guard okm else { return CodecError.NeedMoreInput; }
    let end_bap: u8 = if gaq_mode < 2 { 12 } else { 17 };

    var gs: i64 = 0;
    if gaq_mode == 1 || gaq_mode == 2 {
        let sh: u8 = (gaq_mode - 1) as! u8;
        for k in start..end_bin {
            let hb = dec.ch_bap[ch_off + k];
            if hb > 7 && hb < end_bap {
                let b, ok = br.read_u32(src, 1);
                guard ok else { return CodecError.NeedMoreInput; }
                guard gs < 256 else { return CodecError.CorruptedBitstream; }
                dec.gaq_tmp[gs] = (b as! u8) << sh;
                gs += 1;
            }
        }
    } else if gaq_mode == 3 {
        var gc: i32 = 2;
        for k in start..end_bin {
            let hb = dec.ch_bap[ch_off + k];
            if hb > 7 && hb < 17 {
                if gc == 2 {
                    let gcode, ok = br.read_u32(src, 5);
                    guard ok else { return CodecError.NeedMoreInput; }
                    let ci: i64 = if gcode > 26 { 26 } else { gcode };
                    let u_off = ci * 3;
                    guard gs >= 0 && gs + 3 <= 256 && u_off >= 0 && u_off + 3 <= EAC3_GAQ_UNGROUP.len else {
                        return CodecError.CorruptedBitstream;
                    }
                    dec.gaq_tmp[gs] = EAC3_GAQ_UNGROUP[u_off];
                    dec.gaq_tmp[gs + 1] = EAC3_GAQ_UNGROUP[u_off + 1];
                    dec.gaq_tmp[gs + 2] = EAC3_GAQ_UNGROUP[u_off + 2];
                    gs += 3;
                    gc = 0;
                } else {
                    gc += 1;
                }
            }
        }
    }

    gs = 0;
    for k in start..end_bin {
        let hb: i64 = dec.ch_bap[ch_off + k];
        guard hb >= 0 && hb < 20 else { return CodecError.CorruptedBitstream; }
        let bits: i32 = EAC3_BITS_VS_HEBAP[hb];
        let pm_off = (ch_slot * 256 + k) * 6;
        if hb == 0 {
            if ch_slot == 0 {
                for cc in 1..(nfchans + 1) {
                    if ch_in_cpl[cc] != 0 {
                        let c_pm = (cc * 256 + k) * 6;
                        for b in 6 {
                            let rnd = (((ac3_dither_next(dec.dith_lfsr) * (8388608.0 / 0.70710678)) as! i32));
                            dec.pre_mant[c_pm + b] = rnd;
                        }
                        eac3_idct6(dec.pre_mant[c_pm..c_pm + 6]);
                    }
                }
            } else {
                for b in 6 {
                    dec.pre_mant[pm_off + b] = (ac3_dither_next(dec.dith_lfsr) * (8388608.0 / 0.70710678)) as! i32;
                }
                eac3_idct6(dec.pre_mant[pm_off..pm_off + 6]);
            }
            continue;
        }
        if hb < 8 {
            let v, ok = br.read_u32(src, bits);
            guard ok else { return CodecError.NeedMoreInput; }
            let base = EAC3_VQ_OFF[hb] + (v as i64) * 6;
            let end_off: i64 = EAC3_VQ_OFF[hb + 1];
            guard base >= 0 && base + 6 <= end_off && base + 6 <= EAC3_VQ_DATA.len else { return CodecError.CorruptedBitstream; }
            for b in 6 {
                dec.pre_mant[pm_off + b] = (EAC3_VQ_DATA[base + b] as i32) * 256;
            }
        } else {
            var lg: i32 = 0;
            if gaq_mode != 0 && hb < end_bap {
                guard gs < 256 else { return CodecError.CorruptedBitstream; }
                lg = dec.gaq_tmp[gs];
                gs += 1;
            }
            let gb: i32 = bits - lg;
            guard gb >= 1 && gb <= 16 else { return CodecError.CorruptedBitstream; }
            for b in 6 {
                var m, ok = br.read_i32_signed(src, gb);
                guard ok else { return CodecError.NeedMoreInput; }
                let thresh: i32 = -((1 as i32) << ((gb - 1) as! u32));
                if lg > 0 && m == thresh {
                    let mb: i32 = bits - (2 - lg);
                    guard mb >= 1 && mb <= 16 && hb >= 8 && hb < 20 && lg >= 1 && lg <= 2 else {
                        return CodecError.CorruptedBitstream;
                    }
                    let m2, ok2 = br.read_i32_signed(src, mb);
                    guard ok2 else { return CodecError.NeedMoreInput; }
                    var m_full: i32 = ((m2 as! u32) << ((24 - mb) as! u32)) as! i32;
                    let r_idx = (hb - 8) * 2 + (lg - 1);
                    guard r_idx >= 0 && r_idx < EAC3_GAQ_REMAP_24_B.len && r_idx < EAC3_GAQ_REMAP_24_A.len else {
                        return CodecError.CorruptedBitstream;
                    }
                    let bb: i32 = if m_full >= 0 {
                        (1 as i32) << ((23 - lg) as! u32)
                    } else {
                        (EAC3_GAQ_REMAP_24_B[r_idx] as i32) * 256
                    };
                    let a_c: i64 = EAC3_GAQ_REMAP_24_A[r_idx];
                    m_full += ((a_c * m_full) >> 15) as! i32;
                    m_full += bb;
                    dec.pre_mant[pm_off + b] = m_full;
                } else {
                    var m_full: i32 = ((m as! u32) << ((24 - bits) as! u32)) as! i32;
                    if lg == 0 {
                        let a_c: i64 = EAC3_GAQ_REMAP_1[hb - 8];
                        m_full += ((a_c * m_full) >> 15) as! i32;
                    }
                    dec.pre_mant[pm_off + b] = m_full;
                }
            }
        }
        eac3_idct6(dec.pre_mant[pm_off..pm_off + 6]);
    }
    return CodecError.None;
}

// Reconstructs coupled channel coefficients (`ch = 1..nfchans`) from decoded `CPL` channel (`dec.specs[0..256]`).
checkfree fn ac3_uncouple_block(
    dec:        Ac3Decoder&,
    nfchans:    i64,
    acmod:      u8,
    blk:        i64,
    cpl_start:  i64,
    n_cpl_bnds: i64,
    ch_in_cpl:  const u8[:],
    phsflg:     const u8[:],
    dithflag:   const u8[:],
    cpl_aht:    bool,
) {
    guard nfchans >= 0 && nfchans <= 5 && blk >= 0 && blk < 6 else { return; }
    guard cpl_start >= 0 && n_cpl_bnds >= 0 && n_cpl_bnds <= 18 else { return; }
    guard ch_in_cpl.len >= nfchans + 1 && dithflag.len >= nfchans + 1 && phsflg.len >= n_cpl_bnds else { return; }
    guard dec.specs.len >= 1536 && dec.ch_bap.len >= 256 && dec.ch_exps.len >= 256 && dec.cpl_aht_bap.len >= 256 && dec.gaq_tmp.len >= 256 else { return; }
    let cpl_specs = dec.specs[0..256];
    let cpl_bap = dec.ch_bap[0..256];
    let cpl_exps = dec.ch_exps[0..256];
    let aht_bap = dec.cpl_aht_bap[0..256];
    let z_idx = dec.gaq_tmp[0..256];
    let dtab = AC3_DITH_F32[..];
    let ptab = AC3_INV_POW2[..];
    guard dtab.len >= 1028 && ptab.len >= 32 else { return; }
    var didx: i64 = dec.dith_lfsr;
    didx &= AC3_DITH_MASK;
    defer {
        dec.dith_lfsr = didx as! u32;
    }

    var k = cpl_start;
    for bnd in n_cpl_bnds {
        let bsz: i64 = dec.cpl_bnd_sz[bnd];
        let k_end = k + bsz;
        guard k >= 0 && k_end >= k && k_end <= 256 else { break; }
        var zero_cnt: i64 = 0;
        if !cpl_aht {
            for kk in k..k_end {
                if cpl_bap[kk] == 0 {
                    guard zero_cnt >= 0 && zero_cnt < 256 else { break; }
                    z_idx[zero_cnt] = kk as! u8;
                    zero_cnt += 1;
                }
            }
        }
        let len_b = k_end - k;
        let c_src = cpl_specs[k..k_end];
        guard c_src.len >= len_b else { break; }
        for cc in 1..(nfchans + 1) {
            if ch_in_cpl[cc] == 0 { continue; }
            let ch_off = cc * 256;
            let ch_specs = dec.specs[ch_off..ch_off + 256];
            let coord = dec.cpl_coord[cc * 18 + bnd];
            let flip = acmod == 2 && cc == 2 && phsflg[bnd] != 0;
            let eff_coord = if flip { -coord } else { coord };
            if !cpl_aht {
                let c_dst = ch_specs[k..k_end];
                guard c_dst.len >= len_b else { break; }
                if zero_cnt == 0 || dithflag[cc] == 0 {
                    for idx in len_b {
                        c_dst[idx] = c_src[idx] * eff_coord;
                    }
                } else if zero_cnt == len_b {
                    var kk = k;
                    while kk >= 0 && kk + 3 < k_end && kk < 253 {
                        let di = didx & AC3_DITH_MASK;
                        let dv: f32[4] = [dtab[di], dtab[di + 1], dtab[di + 2], dtab[di + 3]];
                        let e0 = cpl_exps[kk];
                        let e1 = cpl_exps[kk + 1];
                        let e2 = cpl_exps[kk + 2];
                        let e3 = cpl_exps[kk + 3];
                        if e0 == e1 && e0 == e2 && e0 == e3 {
                            let sc = ptab[(e0 as i64) & 31] * eff_coord;
                            var sv: f32[4] = [0.0; 4];
                            for c in 4 {
                                sv[c] = dv[c] * sc;
                            }
                            ch_specs[kk] = sv[0];
                            ch_specs[kk + 1] = sv[1];
                            ch_specs[kk + 2] = sv[2];
                            ch_specs[kk + 3] = sv[3];
                        } else {
                            ch_specs[kk] = (dv[0] * ptab[(e0 as i64) & 31]) * eff_coord;
                            ch_specs[kk + 1] = (dv[1] * ptab[(e1 as i64) & 31]) * eff_coord;
                            ch_specs[kk + 2] = (dv[2] * ptab[(e2 as i64) & 31]) * eff_coord;
                            ch_specs[kk + 3] = (dv[3] * ptab[(e3 as i64) & 31]) * eff_coord;
                        }
                        didx = (di + 4) & AC3_DITH_MASK;
                        kk += 4;
                    }
                    while kk < k_end {
                        guard kk >= 0 && kk < 256 else { break; }
                        let di = didx & AC3_DITH_MASK;
                        ch_specs[kk] = (dtab[di] * ptab[(cpl_exps[kk] as i64) & 31]) * eff_coord;
                        didx = (di + 1) & AC3_DITH_MASK;
                        kk += 1;
                    }
                } else {
                    for idx in len_b {
                        c_dst[idx] = c_src[idx] * eff_coord;
                    }
                    guard zero_cnt >= 0 && zero_cnt <= 256 else { break; }
                    var zi: i64 = 0;
                    while zi >= 0 && zi + 3 < zero_cnt && zi < 253 {
                        let di = didx & AC3_DITH_MASK;
                        let dv:  f32[4] = [dtab[di], dtab[di + 1], dtab[di + 2], dtab[di + 3]];
                        let kk0: i64    = (z_idx[zi] as i64) & 255;
                        let kk1: i64    = (z_idx[zi + 1] as i64) & 255;
                        let kk2: i64    = (z_idx[zi + 2] as i64) & 255;
                        let kk3: i64    = (z_idx[zi + 3] as i64) & 255;
                        ch_specs[kk0] = (dv[0] * ptab[(cpl_exps[kk0] as i64) & 31]) * eff_coord;
                        ch_specs[kk1] = (dv[1] * ptab[(cpl_exps[kk1] as i64) & 31]) * eff_coord;
                        ch_specs[kk2] = (dv[2] * ptab[(cpl_exps[kk2] as i64) & 31]) * eff_coord;
                        ch_specs[kk3] = (dv[3] * ptab[(cpl_exps[kk3] as i64) & 31]) * eff_coord;
                        didx = (di + 4) & AC3_DITH_MASK;
                        zi += 4;
                    }
                    while zi < zero_cnt {
                        guard zi >= 0 && zi < 256 else { break; }
                        let di = didx & AC3_DITH_MASK;
                        let kk: i64 = (z_idx[zi] as i64) & 255;
                        ch_specs[kk] = (dtab[di] * ptab[(cpl_exps[kk] as i64) & 31]) * eff_coord;
                        didx = (di + 1) & AC3_DITH_MASK;
                        zi += 1;
                    }
                }
            } else {
                for kk in k..k_end {
                    var c_val = cpl_specs[kk];
                    let bap = aht_bap[kk];
                    if bap == 0 {
                        let sc: f32 = AC3_INV_POW2[(cpl_exps[kk] as i64) & 31];
                        if dithflag[cc] == 0 {
                            c_val = 0.0;
                        } else {
                            let pm_idx = (ch_off + kk) * 6 + blk;
                            guard pm_idx >= 0 && pm_idx < dec.pre_mant.len else { break; }
                            let pm = dec.pre_mant[pm_idx];
                            c_val = (pm * (1.0 / 8388608.0)) * sc;
                        }
                    }
                    var v = c_val * coord;
                    if flip && (bap != 0 || dithflag[2] != 0) {
                        v = -v;
                    }
                    ch_specs[kk] = v;
                }
            }
        }
        k = k_end;
    }
}

// Applies E-AC-3 spectral extension (`SPX`) copy, wrap notch filter, and noise/signal blending.
fn eac3_apply_spx(
    dec:           Ac3Decoder&,
    nfchans:       i64,
    spx_dst_start: i64,
    spx_src_start: i64,
    n_spx_bands:   i64,
    spx_ch:        const u8[:],
    spx_atten:     const i8[:],
) {
    var copy_sz: i64[22] = [0; 22];
    var wrapflg: u8[22]  = [0; 22];
    wrapflg[0] = 1;
    var n_copies: i64 = 0;
    var bin = spx_dst_start;
    let span = spx_src_start - spx_dst_start;
    guard span > 0 && n_spx_bands > 0 && n_spx_bands <= 17 else { return; }

    for bnd in n_spx_bands {
        let bsz: i64 = dec.spx_bnd_sz[bnd];
        if bin + bsz > spx_src_start {
            if n_copies < 22 { copy_sz[n_copies] = bin - spx_dst_start; n_copies += 1; }
            bin = spx_dst_start;
            wrapflg[bnd] = 1;
        }
        var rem = bsz;
        while rem > 0 {
            if bin == spx_src_start {
                if n_copies < 22 { copy_sz[n_copies] = bin - spx_dst_start; n_copies += 1; }
                bin = spx_dst_start;
            }
            let step = if rem < (spx_src_start - bin) { rem } else { spx_src_start - bin };
            bin += step;
            rem -= step;
        }
    }
    if n_copies < 22 { copy_sz[n_copies] = bin - spx_dst_start; n_copies += 1; }

    var rms_buf: f32[17] = [0.0; 17];
    guard nfchans >= 0 && nfchans <= 5 && n_copies >= 0 && n_copies <= copy_sz.len && spx_dst_start >= 0 && spx_src_start >= 0 else {
        return;
    }
    for ch in 1..(nfchans + 1) {
        if spx_ch[ch] == 0 { continue; }
        let ch_off = ch * 256;
        guard ch_off + 256 <= dec.specs.len else { return; }
        var dst = spx_src_start;
        for ci in n_copies {
            let csz = copy_sz[ci];
            for i in csz {
                if dst + i >= 0 && dst + i < 256 && spx_dst_start + i >= 0 && spx_dst_start + i < 256 {
                    dec.specs[ch_off + dst + i] = dec.specs[ch_off + spx_dst_start + i];
                }
            }
            dst += csz;
        }
        var bp = spx_src_start;
        for bnd in n_spx_bands {
            let bsz: i64 = dec.spx_bnd_sz[bnd];
            var acc: f32 = 0.0;
            for _ in bsz {
                if bp >= 0 && bp < 256 {
                    let cv = dec.specs[ch_off + bp];
                    acc += cv * cv;
                }
                bp += 1;
            }
            rms_buf[bnd] = ac3_sqrt_f32(acc / bsz);
        }
        let att_c = spx_atten[ch] as i64;
        if att_c >= 0 && att_c < 32 {
            let a0 = EAC3_SPX_ATTEN_TAB[att_c * 3];
            let a1 = EAC3_SPX_ATTEN_TAB[att_c * 3 + 1];
            let a2 = EAC3_SPX_ATTEN_TAB[att_c * 3 + 2];
            bp = spx_src_start - 2;
            for bnd in n_spx_bands {
                if wrapflg[bnd] != 0 && bp >= 0 && bp + 4 < 256 {
                    dec.specs[ch_off + bp] *= a0;
                    dec.specs[ch_off + bp + 1] *= a1;
                    dec.specs[ch_off + bp + 2] *= a2;
                    dec.specs[ch_off + bp + 3] *= a1;
                    dec.specs[ch_off + bp + 4] *= a0;
                }
                bp += dec.spx_bnd_sz[bnd];
            }
        }
        bp = spx_src_start;
        for bnd in n_spx_bands {
            let bsz: i64 = dec.spx_bnd_sz[bnd];
            let nsc = dec.spx_noise[ch * 17 + bnd] * rms_buf[bnd];
            let ssc = dec.spx_sig[ch * 17 + bnd];
            for _ in bsz {
                if bp >= 0 && bp < 256 {
                    let noise = ac3_dither_next(dec.dith_lfsr) * (nsc / 0.70710678);
                    dec.specs[ch_off + bp] = dec.specs[ch_off + bp] * ssc + noise;
                }
                bp += 1;
            }
        }
    }
}

// Restores L/R channels from M/S rematrixing bands (`acmod == 2`).
checkfree fn ac3_rematrix_block(
    specs:     f32[:],
    n_remat:   i64,
    rematflg:  const u8[:],
    endmant_1: i64,
    endmant_2: i64,
) {
    guard specs.len >= 768 && n_remat >= 0 && n_remat <= 4 && rematflg.len >= n_remat else { return; }
    let min_end = min(min(endmant_1, endmant_2), 253);
    let starts: i64[5] = [13, 25, 37, 61, 253];
    for rb in n_remat {
        if rematflg[rb] == 0 { continue; }
        let s = starts[rb];
        let nxt = starts[rb + 1];
        let e = min(min_end, nxt);
        if s >= 0 && s < e && e <= 253 {
            for k in s..e {
                let l = specs[256 + k];
                let r = specs[512 + k];
                specs[256 + k] = l + r;
                specs[512 + k] = l - r;
            }
        }
    }
}

// Parses AC-3 / E-AC-3 two-pass delta bit allocation syntax (`dba`) into `dec.dba_*` arrays.
fn ac3_read_dba_tables(
    dec:      Ac3Decoder&,
    br:       BitReader&,
    src:      const u8[:],
    ch_start: i64,
    nfchans:  i64,
) -> CodecError {
    guard ch_start >= 0 && nfchans >= 0 && nfchans <= 5 else { return CodecError.CorruptedBitstream; }
    for ch in ch_start..(nfchans + 1) {
        let mode, ok = br.read_u32(src, 2);
        guard ok else { return CodecError.NeedMoreInput; }
        guard mode != 3 else { return CodecError.ReservedField; }
        dec.dba_mode[ch] = mode as! u8;
    }
    for ch in ch_start..(nfchans + 1) {
        if dec.dba_mode[ch] == 1 {
            let ns, ok = br.read_u32(src, 3);
            guard ok else { return CodecError.NeedMoreInput; }
            let nseg: i64 = (ns as i64) + 1;
            dec.dba_nsegs[ch] = nseg as! u8;
            for s in nseg {
                let off, oko = br.read_u32(src, 5);
                let len, okl = br.read_u32(src, 4);
                let val, okv = br.read_u32(src, 3);
                guard oko && okl && okv else { return CodecError.NeedMoreInput; }
                let idx = ch * 8 + s;
                guard idx >= 0 && idx < dec.dba_off.len && idx < dec.dba_len.len && idx < dec.dba_val.len else {
                    return CodecError.CorruptedBitstream;
                }
                dec.dba_off[idx] = off as! u8;
                dec.dba_len[idx] = len as! u8;
                dec.dba_val[idx] = val as! u8;
            }
        }
    }
    return CodecError.None;
}

// Decodes coupling coordinates for coupled channels (`ch = 1..nfchans`) and optional stereo phase flags.
fn ac3_read_cpl_coords(
    dec:        Ac3Decoder&,
    br:         BitReader&,
    src:        const u8[:],
    nfchans:    i64,
    acmod:      u8,
    blk:        i64,
    is_eac3:    bool,
    n_cpl_bnds: i64,
    ch_in_cpl:  const u8[:],
    first_cpl:  u8[:],
    phs_in_use: bool,
    phsflg:     u8[:],
) -> CodecError {
    guard n_cpl_bnds >= 0 && n_cpl_bnds <= 18 else { return CodecError.CorruptedBitstream; }
    var any_coe = false;
    for ch in 1..(nfchans + 1) {
        if ch_in_cpl[ch] == 0 {
            first_cpl[ch] = 1;
            continue;
        }
        var has_coe = is_eac3 && first_cpl[ch] != 0;
        if !has_coe {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            has_coe = fl != 0;
        }
        if has_coe {
            first_cpl[ch] = 0;
            any_coe = true;
            let mc = ac3_read_bits(br, src, 2);
            guard mc >= 0 else { return CodecError.NeedMoreInput; }
            let mstr = (mc as i64) * 3;
            for bnd in n_cpl_bnds {
                let c8 = ac3_read_bits(br, src, 8);
                guard c8 >= 0 else { return CodecError.NeedMoreInput; }
                let ce = c8 >> 4;
                let cm = c8 & 15;
                dec.cpl_coord[ch * 18 + bnd] = if ce == 15 {
                    cm * AC3_MANT_POW2[(15 + mstr) & 63]
                } else {
                    (cm + 16) * AC3_MANT_POW2[(ce + mstr + 2) & 63]
                };
            }
        } else if blk == 0 {
            return CodecError.CorruptedBitstream;
        }
    }
    if acmod == 2 && any_coe {
        for bnd in n_cpl_bnds {
            if phs_in_use {
                let ph = ac3_read_bits(br, src, 1);
                guard ph >= 0 else { return CodecError.NeedMoreInput; }
                phsflg[bnd] = ph as! u8;
            } else {
                phsflg[bnd] = 0;
            }
        }
    }
    return CodecError.None;
}

// Scales spectral coefficients, zeroes unused bins, runs 256/512 IMDCT + KBD OLA, and writes 256 interleaved samples.
checkfree fn ac3_render_block_to_pcm(
    dec:       Ac3Decoder&,
    hdr:       const Ac3Header&,
    nfchans:   i64,
    nch:       i64,
    cplinu:    bool,
    cpl_end:   i64,
    ch_in_cpl: const u8[:],
    endmant:   const i64[:],
    blksw:     const u8[:],
    dyn_gain:  const f32[:],
    out_pcm:   f32[:],
    out_ch:    i64,
    ch_slots:  const i64[:],
    ola_base:  i64,
) {
    guard nfchans >= 0 && nfchans <= 5 && nch >= 1 && nch <= 6 && out_ch >= 1 && out_ch <= 8 else { return; }
    guard ola_base >= 0 && ola_base + nch <= 8 else { return; }
    guard ch_in_cpl.len >= nch + 1 && endmant.len >= nch + 1 && blksw.len >= nch + 1 else { return; }
    guard dyn_gain.len >= 2 && ch_slots.len >= nch && out_pcm.len >= 256 * out_ch else { return; }
    guard dec.specs.len >= 2048 && dec.ola.len >= 2048 else { return; }
    let apply_d = dec.apply_drc;
    let neg2_ok = (!apply_d) || (dyn_gain[0] == 1.0 && (hdr.acmod != 0 || dyn_gain[1] == 1.0));
    if out_ch == 6 && nch == 6 && ola_base == 0 && hdr.lfe_on && nfchans == 5 && neg2_ok &&
       blksw[1] == 0 && blksw[2] == 0 && blksw[3] == 0 && blksw[4] == 0 && blksw[5] == 0 &&
       ch_slots[0] == 0 && ch_slots[1] == 2 && ch_slots[2] == 1 &&
       ch_slots[3] == 4 && ch_slots[4] == 5 && ch_slots[5] == 3 {
        if !dec.ola_is_4ch {
            ac3_ola_to_4ch(dec.ola[0..1024], dec.blk_pcm[0..1024]);
            dec.ola_is_4ch = true;
        }
        for c_idx in 5 {
            let ch = c_idx + 1;
            let sp_off = ch * 256;
            let sp = dec.specs[sp_off..sp_off + 256];
            var end_k: i64 = if cplinu && ch_in_cpl[ch] != 0 { cpl_end } else { endmant[ch] };
            if end_k < 0 { end_k = 0; }
            if end_k > 256 { end_k = 256; }
            for k in end_k..256 {
                sp[k] = 0.0;
            }
        }
        ac3_imdct_512_ola(
            dec.specs[1280..1536],
            dec.blk_pcm[0..256], dec.time_tmp[..],
            dec.ola[1024..1280],
            dec.blk_planar[0..256],
            0, 1, -2.0,
        );
        ac3_imdct_512_lfe_ola(
            dec.specs[1536..1792],
            dec.ola[1280..1536],
            dec.blk_planar[256..512],
        );
        ac3_imdct_512_ola_4ch_direct_51(
            dec.specs[256..1280],
            dec.ola[0..1024],
            dec.blk_planar[0..1536],
            out_pcm,
            dec.blk_pcm[0..1024],
        );
        return;
    }
    if dec.ola_is_4ch {
        ac3_ola_to_planar(dec.ola[0..1024], dec.blk_pcm[0..1024]);
        dec.ola_is_4ch = false;
    }
    var use_planar_6ch = out_ch == 6 && nch == 6;
    if use_planar_6ch {
        var mask: u32 = 0;
        for c_idx in 6 {
            let s = ch_slots[c_idx];
            if s < 0 || s >= 6 {
                use_planar_6ch = false;
                break;
            }
            let bit: u32 = (1 as u32) << (s as! u64);
            if (mask & bit) != 0 {
                use_planar_6ch = false;
                break;
            }
            mask |= bit;
        }
    }

    if use_planar_6ch {
        let batch4 = neg2_ok && nfchans >= 4 && blksw[1] == 0 && blksw[2] == 0 && blksw[3] == 0 && blksw[4] == 0;
        var start_idx: i64 = 0;
        if batch4 {
            for c_idx in 4 {
                let ch = c_idx + 1;
                let sp_off = ch * 256;
                let sp = dec.specs[sp_off..sp_off + 256];
                var end_k: i64 = if cplinu && ch_in_cpl[ch] != 0 { cpl_end } else { endmant[ch] };
                if end_k < 0 { end_k = 0; }
                if end_k > 256 { end_k = 256; }
                for k in end_k..256 {
                    sp[k] = 0.0;
                }
            }
            let o0 = ola_base * 256;
            let o4 = o0 + 1024;
            let d0 = ch_slots[0] * 256;
            let d1 = ch_slots[1] * 256;
            let d2 = ch_slots[2] * 256;
            let d3 = ch_slots[3] * 256;
            let d0e = d0 + 256;
            let d1e = d1 + 256;
            let d2e = d2 + 256;
            let d3e = d3 + 256;
            if o0 >= 0 && o4 >= o0 && o4 <= dec.ola.len &&
               d0 >= 0 && d0e >= d0 && d0e <= 1536 && d1 >= 0 && d1e >= d1 && d1e <= 1536 &&
               d2 >= 0 && d2e >= d2 && d2e <= 1536 && d3 >= 0 && d3e >= d3 && d3e <= 1536 {
                ac3_imdct_512_ola_4ch(
                    dec.specs[256..1280],
                    dec.ola[o0..o4],
                    dec.blk_planar[0..1536],
                    d0, d1, d2, d3,
                    dec.blk_pcm[0..1024],
                );
                start_idx = 4;
            }
        }
        guard start_idx >= 0 && start_idx <= 6 else { return; }
        for c_idx in start_idx..6 {
            let ch = c_idx + 1;
            let sp_off = ch * 256;
            let sp_end = sp_off + 256;
            guard sp_off >= 0 && sp_end >= sp_off && sp_end <= dec.specs.len else { break; }
            let sp = dec.specs[sp_off..sp_end];
            let is_lfe = hdr.lfe_on && c_idx == nfchans;
            var end_k: i64 = if is_lfe { 7 } else if cplinu && ch_in_cpl[ch] != 0 { cpl_end } else { endmant[ch] };
            if end_k < 0 { end_k = 0; }
            if end_k > 256 { end_k = 256; }
            let ek = end_k;
            guard ek >= 0 && ek <= 256 && sp.len >= 256 else { continue; }
            var post_scale: f32 = -2.0;
            if apply_d {
                let g_idx: i64 = if hdr.acmod == 0 && ch == 2 { 1 } else { 0 };
                let g = dyn_gain[g_idx];
                if g != 1.0 {
                    post_scale = -2.0 * g;
                }
            }
            let is_short = (!is_lfe) && blksw[ch] != 0;
            let ola_off = (ola_base + c_idx) * 256;
            let ola_end = ola_off + 256;
            let slot = ch_slots[c_idx];
            let dst_off = slot * 256;
            let dst_end = dst_off + 256;
            guard ola_off >= 0 && ola_end >= ola_off && ola_end <= dec.ola.len else { break; }
            guard dst_off >= 0 && dst_end >= dst_off && dst_end <= 1536 else { break; }
            if is_lfe && post_scale == -2.0 {
                ac3_imdct_512_lfe_ola(
                    sp,
                    dec.ola[ola_off..ola_end],
                    dec.blk_planar[dst_off..dst_end],
                );
            } else {
                for k in ek..256 {
                    sp[k] = 0.0;
                }
                if is_short {
                    if post_scale != -2.0 {
                        let g = dyn_gain[if hdr.acmod == 0 && ch == 2 { 1 } else { 0 }];
                        for k in ek {
                            sp[k] *= g;
                        }
                    }
                    ac3_imdct_256(sp, dec.fft_re[..], dec.fft_im[..], dec.time_tmp[..]);
                    ac3_window_ola_channel(
                        dec.time_tmp[..],
                        dec.ola[ola_off..ola_end],
                        dec.blk_planar[dst_off..dst_end],
                        0,
                        1,
                    );
                } else {
                    ac3_imdct_512_ola(
                        sp,
                        dec.blk_pcm[0..256], dec.time_tmp[..],
                        dec.ola[ola_off..ola_end],
                        dec.blk_planar[dst_off..dst_end],
                        0,
                        1,
                        post_scale,
                    );
                }
            }
        }
        ac3_interleave_6ch(dec.blk_planar[..], out_pcm);
        return;
    }

    for c_idx in nch {
        let ch = c_idx + 1;
        let sp_off = ch * 256;
        let sp = dec.specs[sp_off..sp_off + 256];
        let is_lfe = hdr.lfe_on && c_idx == nfchans;
        var end_k: i64 = if is_lfe { 7 } else if cplinu && ch_in_cpl[ch] != 0 { cpl_end } else { endmant[ch] };
        if end_k < 0 { end_k = 0; }
        if end_k > 256 { end_k = 256; }
        for k in end_k..256 {
            sp[k] = 0.0;
        }
        var post_scale: f32 = -2.0;
        if apply_d {
            let g_idx: i64 = if hdr.acmod == 0 && ch == 2 { 1 } else { 0 };
            let g = dyn_gain[g_idx];
            if g != 1.0 {
                post_scale = -2.0 * g;
            }
        }
        let is_short = (!is_lfe) && blksw[ch] != 0;
        let ola_off = (ola_base + c_idx) * 256;
        let ola_end = ola_off + 256;
        guard ola_off >= 0 && ola_end >= ola_off && ola_end <= dec.ola.len else { break; }
        if is_short {
            if post_scale != -2.0 {
                let g = dyn_gain[if hdr.acmod == 0 && ch == 2 { 1 } else { 0 }];
                for k in end_k {
                    sp[k] *= g;
                }
            }
            ac3_imdct_256(sp, dec.fft_re[..], dec.fft_im[..], dec.time_tmp[..]);
            ac3_window_ola_channel(
                dec.time_tmp[..],
                dec.ola[ola_off..ola_end],
                out_pcm,
                ch_slots[c_idx],
                out_ch,
            );
        } else {
            ac3_imdct_512_ola(
                sp,
                dec.blk_pcm[0..256], dec.time_tmp[..],
                dec.ola[ola_off..ola_end],
                out_pcm,
                ch_slots[c_idx],
                out_ch,
                post_scale,
            );
        }
    }
}

// Decodes one standard AC-3 (`bsid <= 10`) 6-block syncframe body into `out_pcm`.
fn ac3_decode_frame_body(
    dec:      Ac3Decoder&,
    br:       BitReader&,
    src:      const u8[:],
    hdr:      const Ac3Header&,
    out_pcm:  f32[:],
    out_ch:   i64,
    ch_slots: const i64[:],
    ola_base: i64,
) -> CodecError {
    let nfchans: i64 = hdr.fbw_channels;
    let nch:     i64 = hdr.channels;
    let acmod = hdr.acmod;
    let fscod: i64 = hdr.fscod;
    let sr_shift = hdr.sr_shift;
    guard nfchans >= 1 && nfchans <= 5 && nch >= 1 && nch <= 6 && fscod >= 0 && fscod <= 3 && out_ch >= 1 && out_ch <= AC3_MAX_CHANNELS && out_pcm.len >= AC3_MAX_BLOCKS * AC3_BLOCK_SAMPLES * out_ch else {
        return CodecError.CorruptedBitstream;
    }

    var blksw:     u8[8]  = [0; 8];
    var dithflag:  u8[8]  = [1; 8];
    var dyn_gain:  f32[2] = [1.0; 2];
    var ch_in_cpl: u8[8]  = [0; 8];
    var first_cpl: u8[8]  = [1; 8];
    var phsflg:    u8[18] = [0; 18];
    var rematflg:  u8[4]  = [0; 4];
    var endmant:   i64[8] = [253; 8];
    var fgain:     i16[8] = [AC3_FAST_GAIN[4]; 8];
    var snroffst:  i32[8] = [0; 8];
    var expstr:    u8[8]  = [0; 8];

    var cplinu = false;
    var phs_in_use = false;
    var cpl_start:    i64     = 0;
    var cpl_end:      i64     = 0;
    var n_cpl_bnds:   i64     = 0;
    var n_remat:      i64     = 0;
    var cplfleak:     i32     = 0;
    var cplsleak:     i32     = 0;
    var sdecay:       i16     = AC3_SLOW_DECAY[2];
    var fdecay:       i16     = AC3_FAST_DECAY[1];
    var sgain:        i16     = AC3_SLOW_GAIN[1];
    var dbknee:       i16     = AC3_DB_PER_BIT[2];
    var floor:        i16     = AC3_FLOOR_TAB[7];
    var bap_dirty:    bool[8] = [true; 8];
    var prev_endmant: i64[8]  = [-1; 8];
    for i in 8 {
        dec.dba_mode[i] = 2;
        dec.dba_nsegs[i] = 0;
    }
    for i in 25 {
        dec.cpl_bnd_struct[i] = if i < EAC3_DEF_CPL_BAND.len { EAC3_DEF_CPL_BAND[i] } else { 0 };
    }

    for blk in 6 {
        var all_dirty = blk == 0;
        for ch in 1..(nfchans + 1) {
            let v = ac3_read_bits(br, src, 1);
            guard v >= 0 else { return CodecError.NeedMoreInput; }
            blksw[ch] = v as! u8;
        }
        for ch in 1..(nfchans + 1) {
            let v = ac3_read_bits(br, src, 1);
            guard v >= 0 else { return CodecError.NeedMoreInput; }
            dithflag[ch] = v as! u8;
        }
        let n_dyn: i64 = if acmod == 0 { 2 } else { 1 };
        for i in n_dyn {
            let de = ac3_read_bits(br, src, 1);
            guard de >= 0 else { return CodecError.NeedMoreInput; }
            if de != 0 {
                let dv = ac3_read_bits(br, src, 8);
                guard dv >= 0 else { return CodecError.NeedMoreInput; }
                dyn_gain[i] = AC3_DYN_RNG_TAB[dv & 0xFF];
            } else if blk == 0 {
                dyn_gain[i] = 1.0;
            }
        }
        let cplstre = ac3_read_bits(br, src, 1);
        guard cplstre >= 0 else { return CodecError.NeedMoreInput; }
        if cplstre != 0 {
            all_dirty = true;
            let ciu = ac3_read_bits(br, src, 1);
            guard ciu >= 0 else { return CodecError.NeedMoreInput; }
            cplinu = ciu != 0;
            if cplinu {
                guard acmod >= 2 else { return CodecError.CorruptedBitstream; }
                for ch in 1..(nfchans + 1) {
                    let v = ac3_read_bits(br, src, 1);
                    guard v >= 0 else { return CodecError.NeedMoreInput; }
                    ch_in_cpl[ch] = v as! u8;
                }
                if acmod == 2 {
                    let v = ac3_read_bits(br, src, 1);
                    guard v >= 0 else { return CodecError.NeedMoreInput; }
                    phs_in_use = v != 0;
                } else {
                    phs_in_use = false;
                }
                let sb0 = ac3_read_bits(br, src, 4);
                let sb1_raw = ac3_read_bits(br, src, 4);
                guard sb0 >= 0 && sb1_raw >= 0 else { return CodecError.NeedMoreInput; }
                let sb1 = (sb1_raw as i64) + 3;
                guard sb0 < sb1 else { return CodecError.CorruptedBitstream; }
                cpl_start = (sb0 as i64) * 12 + 37;
                cpl_end = sb1 * 12 + 37;
                let nb, berr = ac3_decode_band_structure(
                    br, src, blk, false, sb0, sb1,
                    EAC3_DEF_CPL_BAND[..], dec.cpl_bnd_struct[..], dec.cpl_bnd_sz[..],
                );
                if !berr.ok() { return berr; }
                guard nb <= 18 else { return CodecError.CorruptedBitstream; }
                n_cpl_bnds = nb;
            } else {
                for ch in 1..(nfchans + 1) {
                    ch_in_cpl[ch] = 0;
                    first_cpl[ch] = 1;
                }
                phs_in_use = false;
            }
        } else if blk == 0 {
            return CodecError.CorruptedBitstream;
        }

        if cplinu {
            let cerr = ac3_read_cpl_coords(
                dec, br, src, nfchans, acmod, blk, false, n_cpl_bnds,
                ch_in_cpl[..], first_cpl[..], phs_in_use, phsflg[..],
            );
            if !cerr.ok() { return cerr; }
        }

        if acmod == 2 {
            let rematstr = ac3_read_bits(br, src, 1);
            guard rematstr >= 0 else { return CodecError.NeedMoreInput; }
            if rematstr != 0 {
                n_remat = 4;
                if cplinu && cpl_start <= 61 {
                    n_remat -= if cpl_start == 37 { 2 } else { 1 };
                }
                let nr = n_remat;
                guard nr >= 0 && nr <= rematflg.len else {
                    return CodecError.CorruptedBitstream;
                }
                for rb in nr {
                    let v = ac3_read_bits(br, src, 1);
                    guard v >= 0 else { return CodecError.NeedMoreInput; }
                    rematflg[rb] = v as! u8;
                }
            }
        }

        let ch_begin: i64 = if cplinu { 0 } else { 1 };
        for ch in ch_begin..(nfchans + 1) {
            let es = ac3_read_bits(br, src, 2);
            guard es >= 0 else { return CodecError.NeedMoreInput; }
            expstr[ch] = es as! u8;
        }
        if hdr.lfe_on {
            let es = ac3_read_bits(br, src, 1);
            guard es >= 0 else { return CodecError.NeedMoreInput; }
            expstr[nfchans + 1] = es as! u8;
        }

        for ch in 1..(nfchans + 1) {
            if expstr[ch] != 0 {
                if ch_in_cpl[ch] != 0 {
                    endmant[ch] = cpl_start;
                } else {
                    let cbw = ac3_read_bits(br, src, 6);
                    guard cbw >= 0 else { return CodecError.NeedMoreInput; }
                    guard cbw <= 60 else { return CodecError.CorruptedBitstream; }
                    endmant[ch] = ((cbw as i64) + 12) * 3 + 37;
                }
            } else if ch_in_cpl[ch] != 0 {
                endmant[ch] = cpl_start;
            }
        }

        let ch_end: i64 = nfchans + 1 + (if hdr.lfe_on { 1 } else { 0 });
        for ch in ch_begin..ch_end {
            let es: i64 = expstr[ch];
            if es == 0 { continue; }
            bap_dirty[ch] = true;
            let absv = ac3_read_bits(br, src, 4);
            guard absv >= 0 else { return CodecError.NeedMoreInput; }
            let ch_off = ch * 256;
            if ch == 0 {
                let aexp = (absv << 1) as! i8;
                let ngrps = (cpl_end - cpl_start) / (3 << ((es - 1) as! u64));
                let eerr = ac3_decode_exponents(br, src, es, ngrps, aexp, dec.ch_exps[ch_off..ch_off + 256], cpl_start);
                if !eerr.ok() { return eerr; }
            } else if hdr.lfe_on && ch == nfchans + 1 {
                let aexp = absv as! i8;
                dec.ch_exps[ch_off] = aexp;
                let eerr = ac3_decode_exponents(br, src, es, 2, aexp, dec.ch_exps[ch_off..ch_off + 256], 1);
                if !eerr.ok() { return eerr; }
            } else {
                let aexp = absv as! i8;
                dec.ch_exps[ch_off] = aexp;
                let gsz: i64 = 3 << ((es - 1) as! u64);
                let ngrps = (endmant[ch] + gsz - 4) / gsz;
                let eerr = ac3_decode_exponents(br, src, es, ngrps, aexp, dec.ch_exps[ch_off..ch_off + 256], 1);
                if !eerr.ok() { return eerr; }
                guard ac3_read_bits(br, src, 2) >= 0 else { return CodecError.NeedMoreInput; }
            }
        }

        let baie = ac3_read_bits(br, src, 1);
        guard baie >= 0 else { return CodecError.NeedMoreInput; }
        if baie != 0 {
            all_dirty = true;
            let b11 = ac3_read_bits(br, src, 11);
            guard b11 >= 0 else { return CodecError.NeedMoreInput; }
            sdecay = AC3_SLOW_DECAY[(b11 >> 9) & 3];
            fdecay = AC3_FAST_DECAY[(b11 >> 7) & 3];
            sgain = AC3_SLOW_GAIN[(b11 >> 5) & 3];
            dbknee = AC3_DB_PER_BIT[(b11 >> 3) & 3];
            floor = AC3_FLOOR_TAB[b11 & 7];
        } else if blk == 0 {
            return CodecError.CorruptedBitstream;
        }

        let snre = ac3_read_bits(br, src, 1);
        guard snre >= 0 else { return CodecError.NeedMoreInput; }
        if snre != 0 {
            all_dirty = true;
            let cs = ac3_read_bits(br, src, 6);
            guard cs >= 0 else { return CodecError.NeedMoreInput; }
            let csnr: i32 = (cs - 15) * 16;
            for ch in ch_begin..ch_end {
                let f7 = ac3_read_bits(br, src, 7);
                guard f7 >= 0 else { return CodecError.NeedMoreInput; }
                let fs = f7 >> 3;
                let fg = f7 & 7;
                snroffst[ch] = (csnr + fs) * 4;
                fgain[ch] = AC3_FAST_GAIN[fg];
            }
        } else if blk == 0 {
            return CodecError.CorruptedBitstream;
        }

        if cplinu {
            let clke = ac3_read_bits(br, src, 1);
            guard clke >= 0 else { return CodecError.NeedMoreInput; }
            if clke != 0 {
                bap_dirty[0] = true;
                let lk = ac3_read_bits(br, src, 6);
                guard lk >= 0 else { return CodecError.NeedMoreInput; }
                cplfleak = lk >> 3;
                cplsleak = lk & 7;
            }
        }

        let dbae = ac3_read_bits(br, src, 1);
        guard dbae >= 0 else { return CodecError.NeedMoreInput; }
        if dbae != 0 {
            all_dirty = true;
            let derr = ac3_read_dba_tables(dec, br, src, ch_begin, nfchans);
            if !derr.ok() { return derr; }
        } else if blk == 0 {
            for ch in 8 { dec.dba_mode[ch] = 2; }
        }

        let skipe = ac3_read_bits(br, src, 1);
        guard skipe >= 0 else { return CodecError.NeedMoreInput; }
        if skipe != 0 {
            let skl = ac3_read_bits(br, src, 9);
            guard skl >= 0 else { return CodecError.NeedMoreInput; }
            guard br_skip_bits(br, src, (skl as i64) * 8) else { return CodecError.NeedMoreInput; }
        }

        for ch in ch_begin..ch_end {
            let is_lfe = hdr.lfe_on && ch == nfchans + 1;
            let is_cpl = ch == 0;
            let s_bin: i64 = if is_cpl { cpl_start } else { 0 };
            let e_bin: i64 = if is_cpl { cpl_end } else if is_lfe { 7 } else { endmant[ch] };
            if !all_dirty && !bap_dirty[ch] && prev_endmant[ch] == e_bin {
                continue;
            }
            bap_dirty[ch] = false;
            prev_endmant[ch] = e_bin;
            let db_s = ch * 8;
            let ch_off = ch * 256;
            let ba_cfg = Ac3BitAllocCfg {
                fscod:    fscod,
                sr_shift: sr_shift,
                start:    s_bin,
                end_bin:  e_bin,
                fgain:    fgain[ch],
                snroffst: snroffst[ch],
                sdecay:   sdecay,
                fdecay:   fdecay,
                sgain:    sgain,
                dbknee:   dbknee,
                floor:    floor,
                dba_mode: dec.dba_mode[ch],
                dba_nseg: dec.dba_nsegs[ch],
                is_lfe:   is_lfe,
                is_cpl:   is_cpl,
                cplfleak: cplfleak,
                cplsleak: cplsleak,
                is_aht:   false,
            };
            if ba_cfg.dba_mode == 0 || ba_cfg.dba_mode == 1 {
                for s in 8 {
                    dec.ba.dba_off[s] = dec.dba_off[db_s + s];
                    dec.ba.dba_len[s] = dec.dba_len[db_s + s];
                    dec.ba.dba_val[s] = dec.dba_val[db_s + s];
                }
            }
            ac3_bit_alloc(ba_cfg, dec.ch_exps[ch_off..ch_off + 256], dec.ch_bap[ch_off..ch_off + 256], dec.ba);
        }

        var mg = Ac3MantGroups {};
        var got_cpl = false;
        for ch in 1..ch_end {
            let is_lfe = hdr.lfe_on && ch == nfchans + 1;
            let e_m: i64 = if is_lfe { 7 } else { endmant[ch] };
            let ch_off = ch * 256;
            let merr = ac3_decode_mantissas_ch(
                dec.ch_bap[ch_off..ch_off + 256], dec.ch_exps[ch_off..ch_off + 256], dec.specs[ch_off..ch_off + 256],
                br, src, mg, dec.dith_lfsr, 0, e_m, !is_lfe && dithflag[ch] != 0,
            );
            if !merr.ok() { return merr; }
            if !is_lfe && cplinu && ch_in_cpl[ch] != 0 && !got_cpl {
                got_cpl = true;
                let cerr = ac3_decode_mantissas_ch(
                    dec.ch_bap[0..256], dec.ch_exps[0..256], dec.specs[0..256],
                    br, src, mg, dec.dith_lfsr, cpl_start, cpl_end, false,
                );
                if !cerr.ok() { return cerr; }
                ac3_uncouple_block(
                    dec, nfchans, acmod, blk, cpl_start, n_cpl_bnds,
                    ch_in_cpl[..], phsflg[..], dithflag[..], false,
                );
            }
        }
        if acmod == 2 {
            ac3_rematrix_block(dec.specs[..], n_remat, rematflg[..], endmant[1], endmant[2]);
        }

        let blk_stride = 256 * out_ch;
        let blk_off = blk * blk_stride;
        let blk_end = blk_off + blk_stride;
        guard blk_off >= 0 && blk_end >= blk_off && blk_end <= out_pcm.len else {
            return CodecError.OutputBufferTooSmall;
        }
        ac3_render_block_to_pcm(
            dec, hdr, nfchans, nch, cplinu, cpl_end, ch_in_cpl[..],
            endmant[..], blksw[..], dyn_gain[..],
            out_pcm[blk_off..blk_end], out_ch, ch_slots, ola_base,
        );
    }
    return CodecError.None;
}

// Decodes E-AC-3 (`11 <= bsid <= 16`) `audfrm` and 1..6 `audblk` payloads into `out_pcm`.
fn eac3_decode_frame_body(
    dec:      Ac3Decoder&,
    br:       BitReader&,
    src:      const u8[:],
    hdr:      const Ac3Header&,
    out_pcm:  f32[:],
    out_ch:   i64,
    ch_slots: const i64[:],
    ola_base: i64,
) -> CodecError {
    let nfchans: i64 = hdr.fbw_channels;
    let nch:     i64 = hdr.channels;
    let acmod = hdr.acmod;
    let fscod: i64 = hdr.fscod;
    let sr_shift = hdr.sr_shift;
    let num_blks = hdr.num_blocks;
    let ch_end: i64 = nfchans + 1 + (if hdr.lfe_on { 1 } else { 0 });
    guard nfchans >= 1 && nfchans <= 5 && nch >= 1 && nch <= 6 && fscod >= 0 && fscod <= 3 && num_blks >= 1 && num_blks <= AC3_MAX_BLOCKS && ch_end >= 1 && ch_end <= 7 && out_ch >= 1 && out_ch <= AC3_MAX_CHANNELS && out_pcm.len >= num_blks * AC3_BLOCK_SAMPLES * out_ch else {
        return CodecError.CorruptedBitstream;
    }

    var ac3_expstr = true;
    var parse_aht = false;
    if num_blks == 6 {
        let f2 = ac3_read_bits(br, src, 2);
        guard f2 >= 0 else { return CodecError.NeedMoreInput; }
        ac3_expstr = (f2 & 2) != 0;
        parse_aht = (f2 & 1) != 0;
    }

    let f10 = ac3_read_bits(br, src, 10);
    guard f10 >= 0 else { return CodecError.NeedMoreInput; }
    let snr_strat = (f10 >> 8) & 3;
    let tpp_f = (f10 >> 7) & 1;
    let blksw_syn = ((f10 >> 6) & 1) != 0;
    let dith_syn = ((f10 >> 5) & 1) != 0;
    let bai_syn = ((f10 >> 4) & 1) != 0;
    let fgain_syn = ((f10 >> 3) & 1) != 0;
    let dba_syn = ((f10 >> 2) & 1) != 0;
    let skip_syn = ((f10 >> 1) & 1) != 0;
    let parse_spx_atten = (f10 & 1) != 0;

    var blksw:    u8[8] = [0; 8];
    var dithflag: u8[8] = [0; 8];
    if !dith_syn {
        for ch in 1..(nfchans + 1) { dithflag[ch] = 1; }
    }
    var dyn_gain: f32[2] = [1.0; 2];
    var sdecay:   i16    = AC3_SLOW_DECAY[2];
    var fdecay:   i16    = AC3_FAST_DECAY[1];
    var sgain:    i16    = AC3_SLOW_GAIN[1];
    var dbknee:   i16    = AC3_DB_PER_BIT[2];
    var floor:    i16    = AC3_FLOOR_TAB[7];

    var cpl_stre:   u8[6] = [0; 6];
    var cpl_in_use: u8[6] = [0; 6];
    var n_cpl_blks: i64   = 0;
    if acmod > 1 {
        for b in num_blks {
            if b == 0 {
                cpl_stre[0] = 1;
            } else {
                let cs = ac3_read_bits(br, src, 1);
                guard cs >= 0 else { return CodecError.NeedMoreInput; }
                cpl_stre[b] = cs as! u8;
            }
            if cpl_stre[b] != 0 {
                let ci = ac3_read_bits(br, src, 1);
                guard ci >= 0 else { return CodecError.NeedMoreInput; }
                cpl_in_use[b] = ci as! u8;
            } else if b >= 1 {
                cpl_in_use[b] = cpl_in_use[b - 1];
            }
            if cpl_in_use[b] != 0 { n_cpl_blks += 1; }
        }
    }

    var expstr_tbl: u8[48] = [0; 48];
    if ac3_expstr {
        for b in num_blks {
            let start_c: i64 = if cpl_in_use[b] != 0 { 0 } else { 1 };
            for ch in start_c..(nfchans + 1) {
                let es = ac3_read_bits(br, src, 2);
                guard es >= 0 else { return CodecError.NeedMoreInput; }
                expstr_tbl[b * 8 + ch] = es as! u8;
            }
        }
    } else {
        let start_c: i64 = if acmod > 1 && n_cpl_blks > 0 { 0 } else { 1 };
        for ch in start_c..(nfchans + 1) {
            let fc = ac3_read_bits(br, src, 5);
            guard fc >= 0 else { return CodecError.NeedMoreInput; }
            for b in 6 {
                expstr_tbl[b * 8 + ch] = EAC3_FRM_EXPSTR[(fc & 31) * 6 + b];
            }
        }
    }
    if hdr.lfe_on {
        for b in num_blks {
            let es = ac3_read_bits(br, src, 1);
            guard es >= 0 else { return CodecError.NeedMoreInput; }
            expstr_tbl[b * 8 + nfchans + 1] = es as! u8;
        }
    }
    if hdr.stream_type == Ac3StreamType.Independent {
        var skip_conv = num_blks == 6;
        if !skip_conv {
            let cv = ac3_read_bits(br, src, 1);
            guard cv >= 0 else { return CodecError.NeedMoreInput; }
            skip_conv = cv != 0;
        }
        if skip_conv {
            guard br_skip_bits(br, src, 5 * nfchans) else { return CodecError.NeedMoreInput; }
        }
    }

    var use_aht: bool[8] = [false; 8];
    if parse_aht {
        let start_a: i64 = if n_cpl_blks == 6 { 0 } else { 1 };
        for ch in start_a..ch_end {
            var aht_ok = true;
            for b in 1..6 {
                if expstr_tbl[b * 8 + ch] != 0 || (ch == 0 && cpl_stre[b] != 0) {
                    aht_ok = false;
                    break;
                }
            }
            if aht_ok {
                let v = ac3_read_bits(br, src, 1);
                guard v >= 0 else { return CodecError.NeedMoreInput; }
                use_aht[ch] = v != 0;
            }
        }
    }

    var snroffst: i32[8] = [0; 8];
    if snr_strat == 0 {
        let cf = ac3_read_bits(br, src, 10);
        guard cf >= 0 else { return CodecError.NeedMoreInput; }
        let cs = cf >> 4;
        let fs = cf & 15;
        let so: i32 = ((cs - 15) * 16 + fs) * 4;
        for ch in 8 { snroffst[ch] = so; }
    }
    if tpp_f != 0 {
        for _ in nfchans {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                guard ac3_read_bits(br, src, 18) >= 0 else { return CodecError.NeedMoreInput; }
            }
        }
    }
    var spx_atten: i8[8] = [-1; 8];
    for ch in 1..(nfchans + 1) {
        if parse_spx_atten {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                let v = ac3_read_bits(br, src, 5);
                guard v >= 0 else { return CodecError.NeedMoreInput; }
                spx_atten[ch] = v as! i8;
            }
        }
    }
    if num_blks > 1 {
        let bsi = ac3_read_bits(br, src, 1);
        guard bsi >= 0 else { return CodecError.NeedMoreInput; }
        if bsi != 0 {
            let w_m2: u64 = if hdr.words > 2 { (hdr.words - 2) as! u64 } else { 1 };
            let lg2:  i64 = 63 - clz(w_m2);
            let skip_n = (num_blks - 1) * (4 + lg2);
            guard br_skip_bits(br, src, skip_n) else { return CodecError.NeedMoreInput; }
        }
    }

    var first_spx: u8[8] = [1; 8];
    var first_cpl: u8[8] = [1; 8];
    var first_cpl_leak = true;
    var spx_in_use = false;
    var spx_ch:        u8[8] = [0; 8];
    var spx_dst_start: i64   = 0;
    var spx_dst_end:   i64   = 0;
    var spx_src_start: i64   = 0;
    var n_spx_bnds:    i64   = 0;

    var ch_in_cpl:  u8[8]  = [0; 8];
    var phsflg:     u8[18] = [0; 18];
    var rematflg:   u8[4]  = [0; 4];
    var endmant:    i64[8] = [253; 8];
    var fgain:      i16[8] = [AC3_FAST_GAIN[4]; 8];
    var cpl_start:  i64    = 0;
    var cpl_end:    i64    = 0;
    var n_cpl_bnds: i64    = 0;
    var n_remat:    i64    = 0;
    var phs_in_use = false;
    var cplfleak:     i32     = 0;
    var cplsleak:     i32     = 0;
    var bap_dirty:    bool[8] = [true; 8];
    var prev_endmant: i64[8]  = [-1; 8];
    for i in 8 {
        dec.dba_mode[i] = 2;
        dec.dba_nsegs[i] = 0;
    }
    for i in 25 {
        dec.cpl_bnd_struct[i] = if i < EAC3_DEF_CPL_BAND.len { EAC3_DEF_CPL_BAND[i] } else { 0 };
        dec.spx_bnd_struct[i] = if i < EAC3_DEF_SPX_BAND.len { EAC3_DEF_SPX_BAND[i] } else { 0 };
    }

    for blk in num_blks {
        var all_dirty = blk == 0;
        if blksw_syn {
            for ch in 1..(nfchans + 1) {
                let v = ac3_read_bits(br, src, 1);
                guard v >= 0 else { return CodecError.NeedMoreInput; }
                blksw[ch] = v as! u8;
            }
        }
        if dith_syn {
            for ch in 1..(nfchans + 1) {
                let v = ac3_read_bits(br, src, 1);
                guard v >= 0 else { return CodecError.NeedMoreInput; }
                dithflag[ch] = v as! u8;
            }
        }
        let n_dyn: i64 = if acmod == 0 { 2 } else { 1 };
        for i in n_dyn {
            let de = ac3_read_bits(br, src, 1);
            guard de >= 0 else { return CodecError.NeedMoreInput; }
            if de != 0 {
                let dv = ac3_read_bits(br, src, 8);
                guard dv >= 0 else { return CodecError.NeedMoreInput; }
                dyn_gain[i] = AC3_DYN_RNG_TAB[dv & 0xFF];
            } else if blk == 0 {
                dyn_gain[i] = 1.0;
            }
        }

        var read_spx = blk == 0;
        if !read_spx {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            read_spx = fl != 0;
        }
        if read_spx {
            all_dirty = true;
            let siu = ac3_read_bits(br, src, 1);
            guard siu >= 0 else { return CodecError.NeedMoreInput; }
            spx_in_use = siu != 0;
            if spx_in_use {
                if acmod == 1 {
                    spx_ch[1] = 1;
                } else {
                    let mask = ac3_read_bits(br, src, nfchans as! i32);
                    guard mask >= 0 else { return CodecError.NeedMoreInput; }
                    var m_tmp = mask;
                    var ch = nfchans;
                    while ch >= 1 {
                        spx_ch[ch] = (m_tmp & 1) as! u8;
                        m_tmp >>= 1;
                        ch -= 1;
                    }
                }
                let s8 = ac3_read_bits(br, src, 8);
                guard s8 >= 0 else { return CodecError.NeedMoreInput; }
                let dst_c = s8 >> 6;
                let s0_c = (s8 >> 3) & 7;
                let s1_c = s8 & 7;
                var sb0: i64 = s0_c + 2;
                if sb0 > 7 { sb0 += sb0 - 7; }
                var sb1: i64 = s1_c + 5;
                if sb1 > 7 { sb1 += sb1 - 7; }
                guard sb0 < sb1 else { return CodecError.CorruptedBitstream; }
                spx_dst_start = dst_c * 12 + 25;
                spx_src_start = sb0 * 12 + 25;
                spx_dst_end = sb1 * 12 + 25;
                guard spx_dst_start < spx_src_start && spx_dst_end <= 253 else {
                    return CodecError.CorruptedBitstream;
                }
                let nb, berr = ac3_decode_band_structure(
                    br, src, blk, true, sb0, sb1,
                    EAC3_DEF_SPX_BAND[..], dec.spx_bnd_struct[..], dec.spx_bnd_sz[..],
                );
                if !berr.ok() { return berr; }
                guard nb <= 17 else { return CodecError.CorruptedBitstream; }
                n_spx_bnds = nb;
            }
        }
        if !spx_in_use {
            for ch in 1..(nfchans + 1) {
                spx_ch[ch] = 0;
                first_spx[ch] = 1;
            }
        } else {
            for ch in 1..(nfchans + 1) {
                if spx_ch[ch] == 0 {
                    first_spx[ch] = 1;
                    continue;
                }
                var has_sc = first_spx[ch] != 0;
                if !has_sc {
                    let fl = ac3_read_bits(br, src, 1);
                    guard fl >= 0 else { return CodecError.NeedMoreInput; }
                    has_sc = fl != 0;
                }
                if has_sc {
                    first_spx[ch] = 0;
                    let bm = ac3_read_bits(br, src, 7);
                    guard bm >= 0 else { return CodecError.NeedMoreInput; }
                    let bl_c = bm >> 2;
                    let ms_c = bm & 3;
                    let spx_blend: f32 = bl_c * (1.0 / 32.0);
                    let mspx:      i64 = ms_c * 3;
                    var bpos = spx_src_start;
                    guard n_spx_bnds >= 0 && n_spx_bnds <= dec.spx_bnd_sz.len else {
                        return CodecError.CorruptedBitstream;
                    }
                    for bnd in n_spx_bnds {
                        let bsz: i64 = dec.spx_bnd_sz[bnd];
                        var nratio: f32 = (((bpos + (bsz >> 1)) as f32) / spx_dst_end) - spx_blend;
                        if nratio < 0.0 { nratio = 0.0; }
                        if nratio > 1.0 { nratio = 1.0; }
                        let nblend = ac3_sqrt_f32(3.0 * nratio);
                        let sblend = ac3_sqrt_f32(1.0 - nratio);
                        bpos += bsz;
                        let ec = ac3_read_bits(br, src, 6);
                        guard ec >= 0 else { return CodecError.NeedMoreInput; }
                        let ce = ec >> 2;
                        let cm = ec & 3;
                        let mant_sc: f32 = if ce == 15 { cm * 8.0 } else { (cm + 4.0) * 4.0 };
                        var e_tot: i64 = ce + mspx;
                        var sc:    f32 = mant_sc;
                        while e_tot > 24 { sc *= AC3_INV_POW2[24]; e_tot -= 24; }
                        if e_tot > 0 { sc *= AC3_INV_POW2[e_tot]; }
                        dec.spx_noise[ch * 17 + bnd] = nblend * sc;
                        dec.spx_sig[ch * 17 + bnd] = sblend * sc;
                    }
                }
            }
        }

        let cplinu = cpl_in_use[blk] != 0;
        if cpl_stre[blk] != 0 {
            all_dirty = true;
            if cplinu {
                guard acmod >= 2 else { return CodecError.CorruptedBitstream; }
                let ecpl = ac3_read_bits(br, src, 1);
                guard ecpl >= 0 else { return CodecError.NeedMoreInput; }
                guard ecpl == 0 else { return CodecError.UnsupportedFormat; }
                if acmod == 2 {
                    ch_in_cpl[1] = 1;
                    ch_in_cpl[2] = 1;
                } else {
                    for ch in 1..(nfchans + 1) {
                        let v = ac3_read_bits(br, src, 1);
                        guard v >= 0 else { return CodecError.NeedMoreInput; }
                        ch_in_cpl[ch] = v as! u8;
                    }
                }
                if acmod == 2 {
                    let v = ac3_read_bits(br, src, 1);
                    guard v >= 0 else { return CodecError.NeedMoreInput; }
                    phs_in_use = v != 0;
                } else {
                    phs_in_use = false;
                }
                let sb0 = ac3_read_bits(br, src, 4);
                guard sb0 >= 0 else { return CodecError.NeedMoreInput; }
                var sb1: i64 = 0;
                if spx_in_use {
                    sb1 = (spx_src_start - 37) / 12;
                } else {
                    let sb1_raw = ac3_read_bits(br, src, 4);
                    guard sb1_raw >= 0 else { return CodecError.NeedMoreInput; }
                    sb1 = (sb1_raw as i64) + 3;
                }
                guard sb0 < sb1 else { return CodecError.CorruptedBitstream; }
                cpl_start = (sb0 as i64) * 12 + 37;
                cpl_end = sb1 * 12 + 37;
                let nb, berr = ac3_decode_band_structure(
                    br, src, blk, true, sb0, sb1,
                    EAC3_DEF_CPL_BAND[..], dec.cpl_bnd_struct[..], dec.cpl_bnd_sz[..],
                );
                if !berr.ok() { return berr; }
                guard nb <= 18 else { return CodecError.CorruptedBitstream; }
                n_cpl_bnds = nb;
            } else {
                for ch in 1..(nfchans + 1) {
                    ch_in_cpl[ch] = 0;
                    first_cpl[ch] = 1;
                }
                first_cpl_leak = true;
                phs_in_use = false;
            }
        }
        if cplinu {
            let cerr = ac3_read_cpl_coords(
                dec, br, src, nfchans, acmod, blk, true, n_cpl_bnds,
                ch_in_cpl[..], first_cpl[..], phs_in_use, phsflg[..],
            );
            if !cerr.ok() { return cerr; }
        }
        if acmod == 2 {
            var read_rm = blk == 0;
            if !read_rm {
                let fl = ac3_read_bits(br, src, 1);
                guard fl >= 0 else { return CodecError.NeedMoreInput; }
                read_rm = fl != 0;
            }
            if read_rm {
                n_remat = 4;
                if cplinu && cpl_start <= 61 {
                    n_remat -= if cpl_start == 37 { 2 } else { 1 };
                } else if spx_in_use && spx_src_start <= 61 {
                    n_remat -= 1;
                }
                let nr = n_remat;
                guard nr >= 0 && nr <= rematflg.len else {
                    return CodecError.CorruptedBitstream;
                }
                for rb in nr {
                    let v = ac3_read_bits(br, src, 1);
                    guard v >= 0 else { return CodecError.NeedMoreInput; }
                    rematflg[rb] = v as! u8;
                }
            }
        }

        let ch_begin: i64 = if cplinu { 0 } else { 1 };
        for ch in 1..(nfchans + 1) {
            if expstr_tbl[blk * 8 + ch] != 0 {
                if ch_in_cpl[ch] != 0 {
                    endmant[ch] = cpl_start;
                } else if spx_ch[ch] != 0 {
                    endmant[ch] = spx_src_start;
                } else {
                    let cbw = ac3_read_bits(br, src, 6);
                    guard cbw >= 0 else { return CodecError.NeedMoreInput; }
                    guard cbw <= 60 else { return CodecError.CorruptedBitstream; }
                    endmant[ch] = (cbw as i64) * 3 + 73;
                }
            } else if ch_in_cpl[ch] != 0 {
                endmant[ch] = cpl_start;
            } else if spx_ch[ch] != 0 {
                endmant[ch] = spx_src_start;
            }
        }
        for ch in ch_begin..ch_end {
            let es: i64 = expstr_tbl[blk * 8 + ch];
            if es == 0 { continue; }
            bap_dirty[ch] = true;
            let absv = ac3_read_bits(br, src, 4);
            guard absv >= 0 else { return CodecError.NeedMoreInput; }
            let ch_off = ch * 256;
            if ch == 0 {
                let aexp = (absv << 1) as! i8;
                let ngrps = (cpl_end - cpl_start) / (3 << ((es - 1) as! u64));
                let eerr = ac3_decode_exponents(br, src, es, ngrps, aexp, dec.ch_exps[ch_off..ch_off + 256], cpl_start);
                if !eerr.ok() { return eerr; }
            } else if hdr.lfe_on && ch == nfchans + 1 {
                let aexp = absv as! i8;
                dec.ch_exps[ch_off] = aexp;
                let eerr = ac3_decode_exponents(br, src, es, 2, aexp, dec.ch_exps[ch_off..ch_off + 256], 1);
                if !eerr.ok() { return eerr; }
            } else {
                let aexp = absv as! i8;
                dec.ch_exps[ch_off] = aexp;
                let gsz: i64 = 3 << ((es - 1) as! u64);
                let ngrps = (endmant[ch] + gsz - 4) / gsz;
                let eerr = ac3_decode_exponents(br, src, es, ngrps, aexp, dec.ch_exps[ch_off..ch_off + 256], 1);
                if !eerr.ok() { return eerr; }
                guard ac3_read_bits(br, src, 2) >= 0 else { return CodecError.NeedMoreInput; }
            }
        }

        if bai_syn {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                all_dirty = true;
                let b11 = ac3_read_bits(br, src, 11);
                guard b11 >= 0 else { return CodecError.NeedMoreInput; }
                let c0 = (b11 >> 9) & 3;
                let c1 = (b11 >> 7) & 3;
                let c2 = (b11 >> 5) & 3;
                let c3 = (b11 >> 3) & 3;
                let c4 = b11 & 7;
                sdecay = AC3_SLOW_DECAY[c0];
                fdecay = AC3_FAST_DECAY[c1];
                sgain = AC3_SLOW_GAIN[c2];
                dbknee = AC3_DB_PER_BIT[c3];
                floor = AC3_FLOOR_TAB[c4];
            }
        }
        if blk == 0 && snr_strat != 0 {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                all_dirty = true;
                let cs = ac3_read_bits(br, src, 6);
                guard cs >= 0 else { return CodecError.NeedMoreInput; }
                let csnr: i32 = (cs - 15) * 16;
                var cur_so: i32 = 0;
                for ch in ch_begin..ch_end {
                    if ch == ch_begin || snr_strat == 2 {
                        let fs = ac3_read_bits(br, src, 4);
                        guard fs >= 0 else { return CodecError.NeedMoreInput; }
                        cur_so = (csnr + fs) * 4;
                    }
                    snroffst[ch] = cur_so;
                }
            }
        }
        var read_fg = false;
        if fgain_syn {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                all_dirty = true;
                read_fg = true;
                for ch in ch_begin..ch_end {
                    let fg = ac3_read_bits(br, src, 3);
                    guard fg >= 0 else { return CodecError.NeedMoreInput; }
                    fgain[ch] = AC3_FAST_GAIN[fg & 7];
                }
            }
        }
        if !read_fg && blk == 0 {
            for ch in ch_begin..ch_end { fgain[ch] = AC3_FAST_GAIN[4]; }
        }
        if hdr.stream_type == Ac3StreamType.Independent {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                guard ac3_read_bits(br, src, 10) >= 0 else { return CodecError.NeedMoreInput; }
            }
        }
        if cplinu {
            var read_lk = first_cpl_leak;
            if !read_lk {
                let fl = ac3_read_bits(br, src, 1);
                guard fl >= 0 else { return CodecError.NeedMoreInput; }
                read_lk = fl != 0;
            }
            if read_lk {
                bap_dirty[0] = true;
                let lk = ac3_read_bits(br, src, 6);
                guard lk >= 0 else { return CodecError.NeedMoreInput; }
                cplfleak = lk >> 3;
                cplsleak = lk & 7;
            }
            first_cpl_leak = false;
        }
        if dba_syn {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                all_dirty = true;
                let derr = ac3_read_dba_tables(dec, br, src, ch_begin, nfchans);
                if !derr.ok() { return derr; }
            } else if blk == 0 {
                for ch in 8 { dec.dba_mode[ch] = 2; }
            }
        } else if blk == 0 {
            for ch in 8 { dec.dba_mode[ch] = 2; }
        }

        guard cpl_start >= 0 && cpl_start <= cpl_end && cpl_end <= 256 else {
            return CodecError.CorruptedBitstream;
        }
        for ch in ch_begin..ch_end {
            let is_lfe = hdr.lfe_on && ch == nfchans + 1;
            let is_cpl = ch == 0;
            let s_bin: i64 = if is_cpl { cpl_start } else { 0 };
            let e_bin: i64 = if is_cpl { cpl_end } else if is_lfe { 7 } else { endmant[ch] };
            if !all_dirty && !bap_dirty[ch] && prev_endmant[ch] == e_bin {
                continue;
            }
            bap_dirty[ch] = false;
            prev_endmant[ch] = e_bin;
            let db_s = ch * 8;
            let ch_off = ch * 256;
            let ba_cfg = Ac3BitAllocCfg {
                fscod:    fscod,
                sr_shift: sr_shift,
                start:    s_bin,
                end_bin:  e_bin,
                fgain:    fgain[ch],
                snroffst: snroffst[ch],
                sdecay:   sdecay,
                fdecay:   fdecay,
                sgain:    sgain,
                dbknee:   dbknee,
                floor:    floor,
                dba_mode: dec.dba_mode[ch],
                dba_nseg: dec.dba_nsegs[ch],
                is_lfe:   is_lfe,
                is_cpl:   is_cpl,
                cplfleak: cplfleak,
                cplsleak: cplsleak,
                is_aht:   use_aht[ch],
            };
            if ba_cfg.dba_mode == 0 || ba_cfg.dba_mode == 1 {
                for s in 8 {
                    dec.ba.dba_off[s] = dec.dba_off[db_s + s];
                    dec.ba.dba_len[s] = dec.dba_len[db_s + s];
                    dec.ba.dba_val[s] = dec.dba_val[db_s + s];
                }
            }
            ac3_bit_alloc(ba_cfg, dec.ch_exps[ch_off..ch_off + 256], dec.ch_bap[ch_off..ch_off + 256], dec.ba);
        }

        if skip_syn {
            let fl = ac3_read_bits(br, src, 1);
            guard fl >= 0 else { return CodecError.NeedMoreInput; }
            if fl != 0 {
                let skl = ac3_read_bits(br, src, 9);
                guard skl >= 0 else { return CodecError.NeedMoreInput; }
                guard br_skip_bits(br, src, skl * 8) else { return CodecError.NeedMoreInput; }
            }
        }

        var mg = Ac3MantGroups {};
        var got_cpl = false;
        for ch in 1..ch_end {
            let is_lfe = hdr.lfe_on && ch == nfchans + 1;
            let e_m: i64 = if is_lfe { 7 } else { endmant[ch] };
            guard e_m >= 0 && e_m <= 256 else { return CodecError.CorruptedBitstream; }
            let ch_off = ch * 256;
            if !use_aht[ch] {
                let merr = ac3_decode_mantissas_ch(
                    dec.ch_bap[ch_off..ch_off + 256], dec.ch_exps[ch_off..ch_off + 256], dec.specs[ch_off..ch_off + 256],
                    br, src, mg, dec.dith_lfsr, 0, e_m, !is_lfe && dithflag[ch] != 0,
                );
                if !merr.ok() { return merr; }
            } else {
                if blk == 0 {
                    let aerr = eac3_decode_aht_ch(dec, br, src, ch, 0, e_m, nfchans, ch_in_cpl[..]);
                    if !aerr.ok() { return aerr; }
                }
                guard ch_off >= 0 && ch_off + e_m <= dec.ch_exps.len && ch_off + e_m <= dec.specs.len && (ch_off + e_m) * 6 <= dec.pre_mant.len else {
                    return CodecError.CorruptedBitstream;
                }
                let exps = dec.ch_exps[ch_off..ch_off + e_m];
                let spcs = dec.specs[ch_off..ch_off + e_m];
                guard exps.len >= e_m && spcs.len >= e_m else { return CodecError.CorruptedBitstream; }
                for k in e_m {
                    let pm = dec.pre_mant[(ch_off + k) * 6 + blk];
                    let exp: i64 = exps[k];
                    let sc:  f32 = if exp >= 0 && exp < 25 { AC3_INV_POW2[exp] } else { 0.0 };
                    spcs[k] = (pm * (1.0 / 8388608.0)) * sc;
                }
            }
            if !is_lfe && cplinu && ch_in_cpl[ch] != 0 && !got_cpl {
                got_cpl = true;
                if !use_aht[0] {
                    let cerr = ac3_decode_mantissas_ch(
                        dec.ch_bap[0..256], dec.ch_exps[0..256], dec.specs[0..256],
                        br, src, mg, dec.dith_lfsr, cpl_start, cpl_end, false,
                    );
                    if !cerr.ok() { return cerr; }
                } else {
                    if blk == 0 {
                        let aerr = eac3_decode_aht_ch(dec, br, src, 0, cpl_start, cpl_end, nfchans, ch_in_cpl[..]);
                        if !aerr.ok() { return aerr; }
                    }
                    let exps = dec.ch_exps[0..cpl_end];
                    let spcs = dec.specs[0..cpl_end];
                    for k in cpl_start..cpl_end {
                        let pm = dec.pre_mant[k * 6 + blk];
                        let exp: i64 = exps[k];
                        let sc:  f32 = if exp >= 0 && exp < 25 { AC3_INV_POW2[exp] } else { 0.0 };
                        spcs[k] = (pm * (1.0 / 8388608.0)) * sc;
                    }
                }
                ac3_uncouple_block(
                    dec, nfchans, acmod, blk, cpl_start, n_cpl_bnds,
                    ch_in_cpl[..], phsflg[..], dithflag[..], use_aht[0],
                );
            }
        }
        if spx_in_use {
            eac3_apply_spx(dec, nfchans, spx_dst_start, spx_src_start, n_spx_bnds, spx_ch[..], spx_atten[..]);
        }
        if acmod == 2 {
            ac3_rematrix_block(dec.specs[..], n_remat, rematflg[..], endmant[1], endmant[2]);
        }
        let blk_stride = 256 * out_ch;
        let blk_off = blk * blk_stride;
        let blk_end = blk_off + blk_stride;
        guard blk_off >= 0 && blk_end >= blk_off && blk_end <= out_pcm.len else {
            return CodecError.OutputBufferTooSmall;
        }
        ac3_render_block_to_pcm(
            dec, hdr, nfchans, nch, cplinu, cpl_end, ch_in_cpl[..],
            endmant[..], blksw[..], dyn_gain[..],
            out_pcm[blk_off..blk_end], out_ch, ch_slots, ola_base,
        );
    }
    return CodecError.None;
}

// Advances a BitReader past the parsed header (`hdr.header_bits` bits from byte 0) and decodes one syncframe body.
fn ac3_decode_syncframe_body(
    dec:      Ac3Decoder&,
    frame:    const u8[:],
    hdr:      const Ac3Header&,
    out_pcm:  f32[:],
    out_ch:   i64,
    ch_slots: const i64[:],
    ola_base: i64,
) -> CodecError {
    var br = BitReader {};
    guard br_skip_bits(br, frame, hdr.header_bits) else {
        return CodecError.NeedMoreInput;
    }
    if hdr.is_eac3 {
        return eac3_decode_frame_body(dec, br, frame, hdr, out_pcm, out_ch, ch_slots, ola_base);
    }
    return ac3_decode_frame_body(dec, br, frame, hdr, out_pcm, out_ch, ch_slots, ola_base);
}

// Decodes one complete AC-3 / E-AC-3 access unit (independent frame plus optional trailing E-AC-3 dependent substreams)
// into interleaved canonical `f32` PCM (`out_pcm`), applying ATSC Lo/Ro stereo downmix when `dec.downmix_stereo` is enabled.
fn ac3_decode_au_internal(dec: Ac3Decoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    if src.len < AC3_MIN_HEADER_BYTES {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }

    var hdr_br = BitReader {};
    let hdr, herr = ac3_parse_header_with_br(src, hdr_br);
    if !herr.ok() {
        return DecodeResult { err: herr };
    }
    if hdr.stream_type == Ac3StreamType.Reserved {
        return DecodeResult { err: CodecError.ReservedField };
    }
    if hdr.stream_type == Ac3StreamType.Dependent {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    guard hdr.channels >= 1 && hdr.channels <= AC3_MAX_CHANNELS else {
        return DecodeResult { err: CodecError.UnsupportedChannelLayout };
    }
    if src.len < hdr.frame_bytes {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }
    let fb = hdr.frame_bytes;
    guard fb >= AC3_MIN_HEADER_BYTES && fb <= src.len else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    let frame_sl = src[..fb];
    guard ac3_verify_crc(frame_sl, hdr) else {
        return DecodeResult { err: CodecError.ChecksumMismatch };
    }

    // Fast path for single-substream AC-3 / E-AC-3 (no dependent substreams, no downmix).
    let maybe_dep = hdr.is_eac3 && fb <= src.len - AC3_MIN_HEADER_BYTES &&
                    src[fb] == AC3_SYNC_HI && src[fb + 1] == AC3_SYNC_LO &&
                    ((src[fb + 2] >> 6) & 3) == 1;
    let total_ch_fast: i64 = hdr.channels;
    let spf = hdr.samples_per_frame;
    if !maybe_dep && !(dec.downmix_stereo && total_ch_fast > 2) {
        let needed = spf * total_ch_fast;
        guard spf > 0 && spf <= AC3_MAX_FRAME_SAMPLES && needed >= 0 && out_pcm.len >= needed else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let fmt_changed = dec.initialized && (
            dec.sample_rate != hdr.sample_rate ||
            dec.channels != hdr.channels ||
            dec.is_eac3 != hdr.is_eac3 ||
            dec.acmod != hdr.acmod ||
            dec.lfe_on != hdr.lfe_on
        );
        if fmt_changed {
            dec.flush();
        }
        var committed = false;
        defer if !committed {
            dec.flush();
        }
        var ch_slots: i64[8] = [0; 8];
        let hdr_ch: i64 = hdr.channels;
        guard hdr_ch <= ch_slots.len else {
            return DecodeResult { err: CodecError.UnsupportedChannelLayout };
        }
        for c in hdr_ch {
            ch_slots[c] = ac3_canon_slot(hdr.acmod, hdr.lfe_on, c);
        }
        let out_sl = out_pcm[..needed];
        let berr = if fb >= 32 {
            if hdr.is_eac3 {
                eac3_decode_frame_body(dec, hdr_br, frame_sl, hdr, out_sl, total_ch_fast, ch_slots[..], 0)
            } else {
                ac3_decode_frame_body(dec, hdr_br, frame_sl, hdr, out_sl, total_ch_fast, ch_slots[..], 0)
            }
        } else {
            ac3_decode_syncframe_body(
                dec, frame_sl, hdr, out_sl, total_ch_fast, ch_slots[..], 0,
            )
        };
        if !berr.ok() {
            return DecodeResult { err: berr };
        }
        dec.sample_rate = hdr.sample_rate;
        dec.channels = hdr.channels;
        dec.output_channels = hdr.channels;
        dec.acmod = hdr.acmod;
        dec.lfe_on = hdr.lfe_on;
        dec.is_eac3 = hdr.is_eac3;
        dec.cmixlev = hdr.cmixlev;
        dec.surmixlev = hdr.surmixlev;
        dec.dsurmod = hdr.dsurmod;
        dec.dialnorm = hdr.dialnorm;
        dec.channel_mask = ac3_canon_channel_mask(hdr.acmod, hdr.lfe_on, total_ch_fast);
        dec.initialized = true;
        dec.frames_seen += 1;
        committed = true;
        return DecodeResult {
            bytes_consumed: fb,
            frames_written: spf,
            err:            CodecError.None,
        };
    }

    // Check for trailing E-AC-3 dependent substream(s) belonging to the same audio access unit.
    var au_bytes: i64          = fb;
    var dep_hdrs: Ac3Header[3] = [Ac3Header { .. }; 3];
    var dep_offs: i64[3]       = [0; 3];
    var n_dep:    i64          = 0;
    var total_ch: i64          = hdr.channels;

    if hdr.is_eac3 {
        let slen = src.len;
        while n_dep < 3 && au_bytes >= 0 && au_bytes <= slen - AC3_MIN_HEADER_BYTES {
            if src[au_bytes] != AC3_SYNC_HI || src[au_bytes + 1] != AC3_SYNC_LO {
                break;
            }
            if ((src[au_bytes + 2] >> 6) & 3) != 1 {
                break;
            }
            let dhdr, derr = ac3_parse_header(src[au_bytes..]);
            if !derr.ok() || dhdr.stream_type != Ac3StreamType.Dependent {
                break;
            }
            guard dhdr.sample_rate == hdr.sample_rate && dhdr.samples_per_frame == hdr.samples_per_frame else {
                return DecodeResult { err: CodecError.InvalidHeader };
            }
            guard dhdr.frame_bytes >= AC3_MIN_HEADER_BYTES else {
                return DecodeResult { err: CodecError.InvalidHeader };
            }
            if slen < au_bytes + dhdr.frame_bytes {
                return DecodeResult { err: CodecError.NeedMoreInput };
            }
            let d_end = au_bytes + dhdr.frame_bytes;
            guard d_end <= slen else { return DecodeResult { err: CodecError.NeedMoreInput }; }
            guard ac3_verify_crc(src[au_bytes..d_end], dhdr) else {
                return DecodeResult { err: CodecError.ChecksumMismatch };
            }
            guard total_ch + dhdr.channels <= AC3_MAX_CHANNELS else {
                return DecodeResult { err: CodecError.UnsupportedChannelLayout };
            }
            dep_hdrs[n_dep] = dhdr;
            dep_offs[n_dep] = au_bytes;
            n_dep += 1;
            total_ch += dhdr.channels;
            au_bytes = d_end;
        }
    }

    let eff_out_ch: i64 = if dec.downmix_stereo && total_ch > 2 { 2 } else { total_ch };
    let needed = spf * eff_out_ch;
    guard spf > 0 && spf <= AC3_MAX_FRAME_SAMPLES && needed >= 0 && out_pcm.len >= needed else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    let fmt_changed = dec.initialized && (
        dec.sample_rate != hdr.sample_rate ||
        dec.channels != (total_ch as! u8) ||
        dec.is_eac3 != hdr.is_eac3 ||
        dec.acmod != hdr.acmod ||
        dec.lfe_on != hdr.lfe_on
    );
    if fmt_changed {
        dec.flush();
    }

    var committed = false;
    defer if !committed {
        dec.flush();
    }

    var ch_slots: i64[8] = [0; 8];
    let hdr_ch: i64 = hdr.channels;
    guard hdr_ch <= ch_slots.len else {
        return DecodeResult { err: CodecError.UnsupportedChannelLayout };
    }
    for c in hdr_ch {
        ch_slots[c] = ac3_canon_slot(hdr.acmod, hdr.lfe_on, c);
    }

    let use_scratch = n_dep > 0 || (dec.downmix_stereo && total_ch > 2);
    let out_sl = out_pcm[..needed];
    if !use_scratch {
        let full_len = spf * total_ch;
        guard full_len >= 0 && full_len <= out_pcm.len else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let full_out = out_pcm[..full_len];
        let berr = if fb >= 32 {
            if hdr.is_eac3 {
                eac3_decode_frame_body(dec, hdr_br, frame_sl, hdr, full_out, total_ch, ch_slots[..], 0)
            } else {
                ac3_decode_frame_body(dec, hdr_br, frame_sl, hdr, full_out, total_ch, ch_slots[..], 0)
            }
        } else {
            ac3_decode_syncframe_body(
                dec, frame_sl, hdr, full_out, total_ch, ch_slots[..], 0,
            )
        };
        if !berr.ok() {
            return DecodeResult { err: berr };
        }
    } else {
        let scratch_len = spf * total_ch;
        guard scratch_len >= 0 && scratch_len <= dec.dep_pcm.len else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let scr_sl = dec.dep_pcm[..scratch_len];
        let berr = if fb >= 32 {
            if hdr.is_eac3 {
                eac3_decode_frame_body(dec, hdr_br, frame_sl, hdr, scr_sl, total_ch, ch_slots[..], 0)
            } else {
                ac3_decode_frame_body(dec, hdr_br, frame_sl, hdr, scr_sl, total_ch, ch_slots[..], 0)
            }
        } else {
            ac3_decode_syncframe_body(
                dec, frame_sl, hdr, scr_sl, total_ch, ch_slots[..], 0,
            )
        };
        if !berr.ok() {
            return DecodeResult { err: berr };
        }

        var next_slot: i64 = hdr.channels;
        var ola_base:  i64 = hdr.channels;
        guard n_dep >= 0 && n_dep <= dep_hdrs.len && n_dep <= dep_offs.len else {
            return DecodeResult { err: CodecError.CorruptedBitstream };
        }
        for d in n_dep {
            let dhdr = dep_hdrs[d];
            let doff = dep_offs[d];
            var d_slots: i64[8] = [0; 8];
            let d_ch: i64 = dhdr.channels;
            guard d_ch <= d_slots.len && doff >= 0 && dhdr.frame_bytes >= 0 && doff + dhdr.frame_bytes <= src.len else {
                return DecodeResult { err: CodecError.CorruptedBitstream };
            }
            for c in d_ch {
                d_slots[c] = next_slot + c;
            }
            let derr = ac3_decode_syncframe_body(
                dec, src[doff..doff + dhdr.frame_bytes], dhdr,
                scr_sl, total_ch, d_slots[..], ola_base,
            );
            if !derr.ok() {
                return DecodeResult { err: derr };
            }
            next_slot += dhdr.channels;
            ola_base += dhdr.channels;
        }

        if dec.downmix_stereo && total_ch > 2 {
            if hdr.is_eac3 {
                eac3_downmix_to_stereo(
                    scr_sl, total_ch, spf,
                    hdr.cmixlev, hdr.surmixlev, hdr.acmod, hdr.lfe_on, out_sl,
                );
            } else {
                ac3_downmix_to_stereo(
                    scr_sl, total_ch, spf,
                    hdr.cmixlev, hdr.surmixlev, hdr.acmod, hdr.lfe_on, out_sl,
                );
            }
        } else {
            guard needed <= scr_sl.len && needed <= out_sl.len else {
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            for i in needed {
                out_sl[i] = scr_sl[i];
            }
        }
    }

    dec.sample_rate = hdr.sample_rate;
    dec.channels = total_ch as! u8;
    dec.output_channels = eff_out_ch as! u8;
    dec.acmod = hdr.acmod;
    dec.lfe_on = hdr.lfe_on;
    dec.is_eac3 = hdr.is_eac3;
    dec.cmixlev = hdr.cmixlev;
    dec.surmixlev = hdr.surmixlev;
    dec.dsurmod = hdr.dsurmod;
    dec.dialnorm = hdr.dialnorm;
    dec.channel_mask = ac3_canon_channel_mask(hdr.acmod, hdr.lfe_on, total_ch);
    dec.initialized = true;
    dec.frames_seen += 1;
    committed = true;

    return DecodeResult {
        bytes_consumed: au_bytes,
        frames_written: spf,
        err:            CodecError.None,
    };
}

// Decodes one streaming AC-3 / E-AC-3 syncframe (and any attached dependent substreams) at `src[0..]`
// into interleaved canonical `f32` PCM in `out_pcm`.
//
// Example:
//   let res = dec.decode_frame_f32(ac3_bytes[off..], out_pcm);
fn decode_frame_f32(dec: Ac3Decoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    return ac3_decode_au_internal(dec, src, out_pcm);
}

// Decodes one container-framed AC-3 / E-AC-3 packet (`ac-3` / `ec-3` sample from MP4/WebM)
// into interleaved canonical `f32` PCM in `out_pcm`.
// Fails with `NeedMoreInput` if `pkt` is truncated below the parsed access unit size.
//
// Example:
//   let res = dec.decode_packet_f32(mp4_sample, out_pcm);
fn decode_packet_f32(dec: Ac3Decoder&, pkt: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard pkt.len >= AC3_MIN_HEADER_BYTES else {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }
    return ac3_decode_au_internal(dec, pkt, out_pcm);
}

// Seeks inside a raw `.ac3` / `.eac3` byte stream `src` to the access unit containing `target_frame`.
// Flushes OLA delay lines and returns `(byte_offset, landed_frame, err)`.
//
// Example:
//   let off, landed, err = dec.seek_to_frame(ac3_bytes, 3072);
fn seek_to_frame(dec: Ac3Decoder&, src: const u8[:], target_frame: u64) -> i64, u64, CodecError {
    let slen = src.len;
    guard slen >= AC3_MIN_HEADER_BYTES else {
        return 0, 0, CodecError.NeedMoreInput;
    }
    let first_off, _, found_first = ac3_find_sync(src, 0);
    guard found_first else {
        return 0, 0, CodecError.InvalidMagic;
    }
    if target_frame == 0 {
        dec.flush();
        return first_off, 0, CodecError.None;
    }

    var pos = first_off;
    var cur_sample: i64 = 0;
    while pos + AC3_MIN_HEADER_BYTES <= slen {
        let hdr, herr = ac3_parse_header(src[pos..]);
        if !herr.ok() || pos + hdr.frame_bytes > slen {
            let next_off, _, found = ac3_find_sync(src, pos + 1);
            if !found { break; }
            pos = next_off;
            continue;
        }
        if hdr.stream_type == Ac3StreamType.Dependent {
            pos += hdr.frame_bytes;
            continue;
        }
        var au_end = pos + hdr.frame_bytes;
        if hdr.is_eac3 {
            while au_end + AC3_MIN_HEADER_BYTES <= slen {
                if src[au_end] != AC3_SYNC_HI || src[au_end + 1] != AC3_SYNC_LO {
                    break;
                }
                let dhdr, derr = ac3_parse_header(src[au_end..]);
                if !derr.ok() || dhdr.stream_type != Ac3StreamType.Dependent || au_end + dhdr.frame_bytes > slen {
                    break;
                }
                au_end += dhdr.frame_bytes;
            }
        }
        let spf: i64 = hdr.samples_per_frame;
        if ((cur_sample + spf) as u64) > target_frame {
            dec.flush();
            return pos, cur_sample as u64, CodecError.None;
        }
        cur_sample += spf;
        pos = au_end;
    }

    dec.flush();
    return slen, cur_sample as u64, CodecError.None;
}

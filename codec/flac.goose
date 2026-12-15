// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose RFC 9639 FLAC decoder (1..6 ch, block size <= 16384, block_size * ch <= 34560).
// Zero heap allocations, zero C shims, freestanding `wasm32`-clean.
namespace kometa_codec;

import std;
import .types;
import .bitreader;

// ---- rfc 9639 constants & compile-time lookup tables -----------------------

const FLAC_MAX_BLOCK_SIZE:        i64 = 16384;
const FLAC_CH_BUF_CAP:            i64 = 34560;
const FLAC_MAX_CHANNELS:          i64 = 6;
const FLAC_MAX_LPC_ORDER:         i64 = 32;
const FLAC_MIN_BITS_SAMPLE:       u8  = 4;
const FLAC_MAX_BITS_SAMPLE:       u8  = 32;
const FLAC_MAX_SEEKPOINTS:        i64 = 128;
const FLAC_SEEKPOINT_PLACEHOLDER: u64 = 0xFFFF_FFFF_FFFF_FFFF;

const FLAC_META_STREAMINFO:     u8 = 0;
const FLAC_META_PADDING:        u8 = 1;
const FLAC_META_APPLICATION:    u8 = 2;
const FLAC_META_SEEKTABLE:      u8 = 3;
const FLAC_META_VORBIS_COMMENT: u8 = 4;
const FLAC_META_CUESHEET:       u8 = 5;
const FLAC_META_PICTURE:        u8 = 6;
const FLAC_META_INVALID:        u8 = 127;

const FLAC_CHAN_MONO:       u8 = 0;
const FLAC_CHAN_STEREO:     u8 = 1;
const FLAC_CHAN_LEFT_SIDE:  u8 = 8;
const FLAC_CHAN_RIGHT_SIDE: u8 = 9;
const FLAC_CHAN_MID_SIDE:   u8 = 10;

// Standard frame-header sample rates (RFC 9639 Table 14, codes 0..11).
const FLAC_SAMPLE_RATE_TABLE: u32[12] = [
    0, 88200, 176400, 192000, 8000, 16000, 22050, 24000, 32000, 44100, 48000, 96000,
];

// CRC-8 lookup table: polynomial 0x07 (x^8 + x^2 + x^1 + 1), MSB-first, init 0x00.
const FLAC_CRC8_TABLE: u8[256] = [
    0x00, 0x07, 0x0E, 0x09, 0x1C, 0x1B, 0x12, 0x15, 0x38, 0x3F, 0x36, 0x31, 0x24, 0x23, 0x2A, 0x2D,
    0x70, 0x77, 0x7E, 0x79, 0x6C, 0x6B, 0x62, 0x65, 0x48, 0x4F, 0x46, 0x41, 0x54, 0x53, 0x5A, 0x5D,
    0xE0, 0xE7, 0xEE, 0xE9, 0xFC, 0xFB, 0xF2, 0xF5, 0xD8, 0xDF, 0xD6, 0xD1, 0xC4, 0xC3, 0xCA, 0xCD,
    0x90, 0x97, 0x9E, 0x99, 0x8C, 0x8B, 0x82, 0x85, 0xA8, 0xAF, 0xA6, 0xA1, 0xB4, 0xB3, 0xBA, 0xBD,
    0xC7, 0xC0, 0xC9, 0xCE, 0xDB, 0xDC, 0xD5, 0xD2, 0xFF, 0xF8, 0xF1, 0xF6, 0xE3, 0xE4, 0xED, 0xEA,
    0xB7, 0xB0, 0xB9, 0xBE, 0xAB, 0xAC, 0xA5, 0xA2, 0x8F, 0x88, 0x81, 0x86, 0x93, 0x94, 0x9D, 0x9A,
    0x27, 0x20, 0x29, 0x2E, 0x3B, 0x3C, 0x35, 0x32, 0x1F, 0x18, 0x11, 0x16, 0x03, 0x04, 0x0D, 0x0A,
    0x57, 0x50, 0x59, 0x5E, 0x4B, 0x4C, 0x45, 0x42, 0x6F, 0x68, 0x61, 0x66, 0x73, 0x74, 0x7D, 0x7A,
    0x89, 0x8E, 0x87, 0x80, 0x95, 0x92, 0x9B, 0x9C, 0xB1, 0xB6, 0xBF, 0xB8, 0xAD, 0xAA, 0xA3, 0xA4,
    0xF9, 0xFE, 0xF7, 0xF0, 0xE5, 0xE2, 0xEB, 0xEC, 0xC1, 0xC6, 0xCF, 0xC8, 0xDD, 0xDA, 0xD3, 0xD4,
    0x69, 0x6E, 0x67, 0x60, 0x75, 0x72, 0x7B, 0x7C, 0x51, 0x56, 0x5F, 0x58, 0x4D, 0x4A, 0x43, 0x44,
    0x19, 0x1E, 0x17, 0x10, 0x05, 0x02, 0x0B, 0x0C, 0x21, 0x26, 0x2F, 0x28, 0x3D, 0x3A, 0x33, 0x34,
    0x4E, 0x49, 0x40, 0x47, 0x52, 0x55, 0x5C, 0x5B, 0x76, 0x71, 0x78, 0x7F, 0x6A, 0x6D, 0x64, 0x63,
    0x3E, 0x39, 0x30, 0x37, 0x22, 0x25, 0x2C, 0x2B, 0x06, 0x01, 0x08, 0x0F, 0x1A, 0x1D, 0x14, 0x13,
    0xAE, 0xA9, 0xA0, 0xA7, 0xB2, 0xB5, 0xBC, 0xBB, 0x96, 0x91, 0x98, 0x9F, 0x8A, 0x8D, 0x84, 0x83,
    0xDE, 0xD9, 0xD0, 0xD7, 0xC2, 0xC5, 0xCC, 0xCB, 0xE6, 0xE1, 0xE8, 0xEF, 0xFA, 0xFD, 0xF4, 0xF3,
];

// CRC-16 lookup table: polynomial 0x8005 (x^16 + x^15 + x^2 + 1), MSB-first, init 0x0000.
const FLAC_CRC16_TABLE: u16[256] = [
    0x0000, 0x8005, 0x800F, 0x000A, 0x801B, 0x001E, 0x0014, 0x8011,
    0x8033, 0x0036, 0x003C, 0x8039, 0x0028, 0x802D, 0x8027, 0x0022,
    0x8063, 0x0066, 0x006C, 0x8069, 0x0078, 0x807D, 0x8077, 0x0072,
    0x0050, 0x8055, 0x805F, 0x005A, 0x804B, 0x004E, 0x0044, 0x8041,
    0x80C3, 0x00C6, 0x00CC, 0x80C9, 0x00D8, 0x80DD, 0x80D7, 0x00D2,
    0x00F0, 0x80F5, 0x80FF, 0x00FA, 0x80EB, 0x00EE, 0x00E4, 0x80E1,
    0x00A0, 0x80A5, 0x80AF, 0x00AA, 0x80BB, 0x00BE, 0x00B4, 0x80B1,
    0x8093, 0x0096, 0x009C, 0x8099, 0x0088, 0x808D, 0x8087, 0x0082,
    0x8183, 0x0186, 0x018C, 0x8189, 0x0198, 0x819D, 0x8197, 0x0192,
    0x01B0, 0x81B5, 0x81BF, 0x01BA, 0x81AB, 0x01AE, 0x01A4, 0x81A1,
    0x01E0, 0x81E5, 0x81EF, 0x01EA, 0x81FB, 0x01FE, 0x01F4, 0x81F1,
    0x81D3, 0x01D6, 0x01DC, 0x81D9, 0x01C8, 0x81CD, 0x81C7, 0x01C2,
    0x0140, 0x8145, 0x814F, 0x014A, 0x815B, 0x015E, 0x0154, 0x8151,
    0x8173, 0x0176, 0x017C, 0x8179, 0x0168, 0x816D, 0x8167, 0x0162,
    0x8123, 0x0126, 0x012C, 0x8129, 0x0138, 0x813D, 0x8137, 0x0132,
    0x0110, 0x8115, 0x811F, 0x011A, 0x810B, 0x010E, 0x0104, 0x8101,
    0x8303, 0x0306, 0x030C, 0x8309, 0x0318, 0x831D, 0x8317, 0x0312,
    0x0330, 0x8335, 0x833F, 0x033A, 0x832B, 0x032E, 0x0324, 0x8321,
    0x0360, 0x8365, 0x836F, 0x036A, 0x837B, 0x037E, 0x0374, 0x8371,
    0x8353, 0x0356, 0x035C, 0x8359, 0x0348, 0x834D, 0x8347, 0x0342,
    0x03C0, 0x83C5, 0x83CF, 0x03CA, 0x83DB, 0x03DE, 0x03D4, 0x83D1,
    0x83F3, 0x03F6, 0x03FC, 0x83F9, 0x03E8, 0x83ED, 0x83E7, 0x03E2,
    0x83A3, 0x03A6, 0x03AC, 0x83A9, 0x03B8, 0x83BD, 0x83B7, 0x03B2,
    0x0390, 0x8395, 0x839F, 0x039A, 0x838B, 0x038E, 0x0384, 0x8381,
    0x0280, 0x8285, 0x828F, 0x028A, 0x829B, 0x029E, 0x0294, 0x8291,
    0x82B3, 0x02B6, 0x02BC, 0x82B9, 0x02A8, 0x82AD, 0x82A7, 0x02A2,
    0x82E3, 0x02E6, 0x02EC, 0x82E9, 0x02F8, 0x82FD, 0x82F7, 0x02F2,
    0x02D0, 0x82D5, 0x82DF, 0x02DA, 0x82CB, 0x02CE, 0x02C4, 0x82C1,
    0x8243, 0x0246, 0x024C, 0x8249, 0x0258, 0x825D, 0x8257, 0x0252,
    0x0270, 0x8275, 0x827F, 0x027A, 0x826B, 0x026E, 0x0264, 0x8261,
    0x0220, 0x8225, 0x822F, 0x022A, 0x823B, 0x023E, 0x0234, 0x8231,
    0x8213, 0x0216, 0x021C, 0x8219, 0x0208, 0x820D, 0x8207, 0x0202,
];

// ---- checksums (rfc 9639 sections 9.1.8 & 9.3) -----------------------------

// Computes RFC 9639 FLAC frame-header CRC-8 (polynomial 0x07, MSB-first, init 0x00).
//
// Example:
//   flac_crc8("123456789") == 0xF4
checkfree fn flac_crc8(data: const u8[:]) -> u8 {
    var crc: u8 = 0;
    for i in 0..data.len {
        let idx: u8 = crc ^ data[i];
        crc = FLAC_CRC8_TABLE[idx];
    }
    return crc;
}

const FLAC_CRC16_T1: u16[256] = [
    0x0000, 0x8603, 0x8C03, 0x0A00, 0x9803, 0x1E00, 0x1400, 0x9203, 0xB003, 0x3600, 0x3C00, 0xBA03,
    0x2800, 0xAE03, 0xA403, 0x2200, 0xE003, 0x6600, 0x6C00, 0xEA03, 0x7800, 0xFE03, 0xF403, 0x7200,
    0x5000, 0xD603, 0xDC03, 0x5A00, 0xC803, 0x4E00, 0x4400, 0xC203, 0x4003, 0xC600, 0xCC00, 0x4A03,
    0xD800, 0x5E03, 0x5403, 0xD200, 0xF000, 0x7603, 0x7C03, 0xFA00, 0x6803, 0xEE00, 0xE400, 0x6203,
    0xA000, 0x2603, 0x2C03, 0xAA00, 0x3803, 0xBE00, 0xB400, 0x3203, 0x1003, 0x9600, 0x9C00, 0x1A03,
    0x8800, 0x0E03, 0x0403, 0x8200, 0x8006, 0x0605, 0x0C05, 0x8A06, 0x1805, 0x9E06, 0x9406, 0x1205,
    0x3005, 0xB606, 0xBC06, 0x3A05, 0xA806, 0x2E05, 0x2405, 0xA206, 0x6005, 0xE606, 0xEC06, 0x6A05,
    0xF806, 0x7E05, 0x7405, 0xF206, 0xD006, 0x5605, 0x5C05, 0xDA06, 0x4805, 0xCE06, 0xC406, 0x4205,
    0xC005, 0x4606, 0x4C06, 0xCA05, 0x5806, 0xDE05, 0xD405, 0x5206, 0x7006, 0xF605, 0xFC05, 0x7A06,
    0xE805, 0x6E06, 0x6406, 0xE205, 0x2006, 0xA605, 0xAC05, 0x2A06, 0xB805, 0x3E06, 0x3406, 0xB205,
    0x9005, 0x1606, 0x1C06, 0x9A05, 0x0806, 0x8E05, 0x8405, 0x0206, 0x8009, 0x060A, 0x0C0A, 0x8A09,
    0x180A, 0x9E09, 0x9409, 0x120A, 0x300A, 0xB609, 0xBC09, 0x3A0A, 0xA809, 0x2E0A, 0x240A, 0xA209,
    0x600A, 0xE609, 0xEC09, 0x6A0A, 0xF809, 0x7E0A, 0x740A, 0xF209, 0xD009, 0x560A, 0x5C0A, 0xDA09,
    0x480A, 0xCE09, 0xC409, 0x420A, 0xC00A, 0x4609, 0x4C09, 0xCA0A, 0x5809, 0xDE0A, 0xD40A, 0x5209,
    0x7009, 0xF60A, 0xFC0A, 0x7A09, 0xE80A, 0x6E09, 0x6409, 0xE20A, 0x2009, 0xA60A, 0xAC0A, 0x2A09,
    0xB80A, 0x3E09, 0x3409, 0xB20A, 0x900A, 0x1609, 0x1C09, 0x9A0A, 0x0809, 0x8E0A, 0x840A, 0x0209,
    0x000F, 0x860C, 0x8C0C, 0x0A0F, 0x980C, 0x1E0F, 0x140F, 0x920C, 0xB00C, 0x360F, 0x3C0F, 0xBA0C,
    0x280F, 0xAE0C, 0xA40C, 0x220F, 0xE00C, 0x660F, 0x6C0F, 0xEA0C, 0x780F, 0xFE0C, 0xF40C, 0x720F,
    0x500F, 0xD60C, 0xDC0C, 0x5A0F, 0xC80C, 0x4E0F, 0x440F, 0xC20C, 0x400C, 0xC60F, 0xCC0F, 0x4A0C,
    0xD80F, 0x5E0C, 0x540C, 0xD20F, 0xF00F, 0x760C, 0x7C0C, 0xFA0F, 0x680C, 0xEE0F, 0xE40F, 0x620C,
    0xA00F, 0x260C, 0x2C0C, 0xAA0F, 0x380C, 0xBE0F, 0xB40F, 0x320C, 0x100C, 0x960F, 0x9C0F, 0x1A0C,
    0x880F, 0x0E0C, 0x040C, 0x820F,
];

const FLAC_CRC16_T2: u16[256] = [
    0x0000, 0x8017, 0x802B, 0x003C, 0x8053, 0x0044, 0x0078, 0x806F, 0x80A3, 0x00B4, 0x0088, 0x809F,
    0x00F0, 0x80E7, 0x80DB, 0x00CC, 0x8143, 0x0154, 0x0168, 0x817F, 0x0110, 0x8107, 0x813B, 0x012C,
    0x01E0, 0x81F7, 0x81CB, 0x01DC, 0x81B3, 0x01A4, 0x0198, 0x818F, 0x8283, 0x0294, 0x02A8, 0x82BF,
    0x02D0, 0x82C7, 0x82FB, 0x02EC, 0x0220, 0x8237, 0x820B, 0x021C, 0x8273, 0x0264, 0x0258, 0x824F,
    0x03C0, 0x83D7, 0x83EB, 0x03FC, 0x8393, 0x0384, 0x03B8, 0x83AF, 0x8363, 0x0374, 0x0348, 0x835F,
    0x0330, 0x8327, 0x831B, 0x030C, 0x8503, 0x0514, 0x0528, 0x853F, 0x0550, 0x8547, 0x857B, 0x056C,
    0x05A0, 0x85B7, 0x858B, 0x059C, 0x85F3, 0x05E4, 0x05D8, 0x85CF, 0x0440, 0x8457, 0x846B, 0x047C,
    0x8413, 0x0404, 0x0438, 0x842F, 0x84E3, 0x04F4, 0x04C8, 0x84DF, 0x04B0, 0x84A7, 0x849B, 0x048C,
    0x0780, 0x8797, 0x87AB, 0x07BC, 0x87D3, 0x07C4, 0x07F8, 0x87EF, 0x8723, 0x0734, 0x0708, 0x871F,
    0x0770, 0x8767, 0x875B, 0x074C, 0x86C3, 0x06D4, 0x06E8, 0x86FF, 0x0690, 0x8687, 0x86BB, 0x06AC,
    0x0660, 0x8677, 0x864B, 0x065C, 0x8633, 0x0624, 0x0618, 0x860F, 0x8A03, 0x0A14, 0x0A28, 0x8A3F,
    0x0A50, 0x8A47, 0x8A7B, 0x0A6C, 0x0AA0, 0x8AB7, 0x8A8B, 0x0A9C, 0x8AF3, 0x0AE4, 0x0AD8, 0x8ACF,
    0x0B40, 0x8B57, 0x8B6B, 0x0B7C, 0x8B13, 0x0B04, 0x0B38, 0x8B2F, 0x8BE3, 0x0BF4, 0x0BC8, 0x8BDF,
    0x0BB0, 0x8BA7, 0x8B9B, 0x0B8C, 0x0880, 0x8897, 0x88AB, 0x08BC, 0x88D3, 0x08C4, 0x08F8, 0x88EF,
    0x8823, 0x0834, 0x0808, 0x881F, 0x0870, 0x8867, 0x885B, 0x084C, 0x89C3, 0x09D4, 0x09E8, 0x89FF,
    0x0990, 0x8987, 0x89BB, 0x09AC, 0x0960, 0x8977, 0x894B, 0x095C, 0x8933, 0x0924, 0x0918, 0x890F,
    0x0F00, 0x8F17, 0x8F2B, 0x0F3C, 0x8F53, 0x0F44, 0x0F78, 0x8F6F, 0x8FA3, 0x0FB4, 0x0F88, 0x8F9F,
    0x0FF0, 0x8FE7, 0x8FDB, 0x0FCC, 0x8E43, 0x0E54, 0x0E68, 0x8E7F, 0x0E10, 0x8E07, 0x8E3B, 0x0E2C,
    0x0EE0, 0x8EF7, 0x8ECB, 0x0EDC, 0x8EB3, 0x0EA4, 0x0E98, 0x8E8F, 0x8D83, 0x0D94, 0x0DA8, 0x8DBF,
    0x0DD0, 0x8DC7, 0x8DFB, 0x0DEC, 0x0D20, 0x8D37, 0x8D0B, 0x0D1C, 0x8D73, 0x0D64, 0x0D58, 0x8D4F,
    0x0CC0, 0x8CD7, 0x8CEB, 0x0CFC, 0x8C93, 0x0C84, 0x0CB8, 0x8CAF, 0x8C63, 0x0C74, 0x0C48, 0x8C5F,
    0x0C30, 0x8C27, 0x8C1B, 0x0C0C,
];

const FLAC_CRC16_T3: u16[256] = [
    0x0000, 0x9403, 0xA803, 0x3C00, 0xD003, 0x4400, 0x7800, 0xEC03, 0x2003, 0xB400, 0x8800, 0x1C03,
    0xF000, 0x6403, 0x5803, 0xCC00, 0x4006, 0xD405, 0xE805, 0x7C06, 0x9005, 0x0406, 0x3806, 0xAC05,
    0x6005, 0xF406, 0xC806, 0x5C05, 0xB006, 0x2405, 0x1805, 0x8C06, 0x800C, 0x140F, 0x280F, 0xBC0C,
    0x500F, 0xC40C, 0xF80C, 0x6C0F, 0xA00F, 0x340C, 0x080C, 0x9C0F, 0x700C, 0xE40F, 0xD80F, 0x4C0C,
    0xC00A, 0x5409, 0x6809, 0xFC0A, 0x1009, 0x840A, 0xB80A, 0x2C09, 0xE009, 0x740A, 0x480A, 0xDC09,
    0x300A, 0xA409, 0x9809, 0x0C0A, 0x801D, 0x141E, 0x281E, 0xBC1D, 0x501E, 0xC41D, 0xF81D, 0x6C1E,
    0xA01E, 0x341D, 0x081D, 0x9C1E, 0x701D, 0xE41E, 0xD81E, 0x4C1D, 0xC01B, 0x5418, 0x6818, 0xFC1B,
    0x1018, 0x841B, 0xB81B, 0x2C18, 0xE018, 0x741B, 0x481B, 0xDC18, 0x301B, 0xA418, 0x9818, 0x0C1B,
    0x0011, 0x9412, 0xA812, 0x3C11, 0xD012, 0x4411, 0x7811, 0xEC12, 0x2012, 0xB411, 0x8811, 0x1C12,
    0xF011, 0x6412, 0x5812, 0xCC11, 0x4017, 0xD414, 0xE814, 0x7C17, 0x9014, 0x0417, 0x3817, 0xAC14,
    0x6014, 0xF417, 0xC817, 0x5C14, 0xB017, 0x2414, 0x1814, 0x8C17, 0x803F, 0x143C, 0x283C, 0xBC3F,
    0x503C, 0xC43F, 0xF83F, 0x6C3C, 0xA03C, 0x343F, 0x083F, 0x9C3C, 0x703F, 0xE43C, 0xD83C, 0x4C3F,
    0xC039, 0x543A, 0x683A, 0xFC39, 0x103A, 0x8439, 0xB839, 0x2C3A, 0xE03A, 0x7439, 0x4839, 0xDC3A,
    0x3039, 0xA43A, 0x983A, 0x0C39, 0x0033, 0x9430, 0xA830, 0x3C33, 0xD030, 0x4433, 0x7833, 0xEC30,
    0x2030, 0xB433, 0x8833, 0x1C30, 0xF033, 0x6430, 0x5830, 0xCC33, 0x4035, 0xD436, 0xE836, 0x7C35,
    0x9036, 0x0435, 0x3835, 0xAC36, 0x6036, 0xF435, 0xC835, 0x5C36, 0xB035, 0x2436, 0x1836, 0x8C35,
    0x0022, 0x9421, 0xA821, 0x3C22, 0xD021, 0x4422, 0x7822, 0xEC21, 0x2021, 0xB422, 0x8822, 0x1C21,
    0xF022, 0x6421, 0x5821, 0xCC22, 0x4024, 0xD427, 0xE827, 0x7C24, 0x9027, 0x0424, 0x3824, 0xAC27,
    0x6027, 0xF424, 0xC824, 0x5C27, 0xB024, 0x2427, 0x1827, 0x8C24, 0x802E, 0x142D, 0x282D, 0xBC2E,
    0x502D, 0xC42E, 0xF82E, 0x6C2D, 0xA02D, 0x342E, 0x082E, 0x9C2D, 0x702E, 0xE42D, 0xD82D, 0x4C2E,
    0xC028, 0x542B, 0x682B, 0xFC28, 0x102B, 0x8428, 0xB828, 0x2C2B, 0xE02B, 0x7428, 0x4828, 0xDC2B,
    0x3028, 0xA42B, 0x982B, 0x0C28,
];

// Computes RFC 9639 FLAC frame-footer CRC-16 (polynomial 0x8005, MSB-first, init 0x0000) via slice-by-4.
//
// Example:
//   flac_crc16("123456789") == 0xFEE8
checkfree fn flac_crc16(data: const u8[:]) -> u16 {
    var crc: u16 = 0;
    let n = data.len;
    var i: i64 = 0;
    while i + 4 <= n {
        let b0: u8 = ((crc >> 8) as! u8) ^ data[i];
        let b1: u8 = (crc as! u8) ^ data[i + 1];
        let b2: u8 = data[i + 2];
        let b3: u8 = data[i + 3];
        crc = FLAC_CRC16_T3[b0] ^ FLAC_CRC16_T2[b1] ^ FLAC_CRC16_T1[b2] ^ FLAC_CRC16_TABLE[b3];
        i += 4;
    }
    while i < n {
        let hi:  u8 = (crc >> 8) as! u8;
        let idx: u8 = hi ^ data[i];
        crc = (crc << 8) ^ FLAC_CRC16_TABLE[idx];
        i += 1;
    }
    return crc;
}

// ---- decoder types ---------------------------------------------------------

// Parsed `STREAMINFO` metadata block (RFC 9639 Section 8.2).
struct FlacStreamInfo {
    min_block_size:  u16    = 0,
    max_block_size:  u16    = 0,
    min_frame_size:  u32    = 0,
    max_frame_size:  u32    = 0,
    sample_rate:     u32    = 0,
    channels:        u8     = 0,
    bits_per_sample: u8     = 0,
    total_samples:   u64    = 0,
    md5:             u8[16] = [0; 16],
}

// Incremental RFC 1321 MD5 digest state used for optional RFC 9639 `STREAMINFO` audio checksum verification.
struct FlacMd5State {
    h:           u32[4] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476],
    buf:         u8[64] = [0; 64],
    buf_len:     i64    = 0,
    total_bytes: u64    = 0,
    enabled:     bool   = false,
}

// Parsed FLAC audio frame header (RFC 9639 Section 9.1).
struct FlacFrameHeader {
    variable_block_size: bool = false,
    block_size:          i64  = 0,
    sample_rate:         u32  = 0,
    channel_assignment:  u8   = 0,
    channels:            u8   = 0,
    bits_per_sample:     u8   = 0,
    frame_or_sample_num: u64  = 0,
    header_len:          i64  = 0,
}

// Parsed `SEEKTABLE` entry (RFC 9639 Section 8.5).
struct FlacSeekPoint {
    sample_number: u64 = 0,
    stream_offset: u64 = 0,
    frame_samples: u16 = 0,
}

// Zero-heap inline RFC 9639 FLAC decoder (1..6 ch, block_size <= 16384, block_size * ch <= 34560).
struct FlacDecoder {
    stream_info:     FlacStreamInfo     = FlacStreamInfo { .. },
    has_stream_info: bool               = false,
    first_frame_off: i64                = 0,
    seektable_len:   i64                = 0,
    seektable:       FlacSeekPoint[128] = [FlacSeekPoint { .. }; 128],
    ch_buf:          i32[34560]         = [0; 34560],
    md5:             FlacMd5State       = FlacMd5State { .. },
}

// Resets FLAC decoder stream metadata, seektable, and MD5 verification state.
fn reset(dec: FlacDecoder&) {
    dec.stream_info = FlacStreamInfo { .. };
    dec.has_stream_info = false;
    dec.first_frame_off = 0;
    dec.seektable_len = 0;
    dec.md5 = FlacMd5State { .. };
}

// Converts `FlacStreamInfo` into the shared `AudioStreamInfo` contract.
inline fn to_audio_info(info: const FlacStreamInfo&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.Flac,
        sample_rate:     info.sample_rate,
        channels:        info.channels,
        bits_per_sample: info.bits_per_sample,
        total_frames:    info.total_samples,
    };
}

// ---- metadata parser (rfc 9639 section 8) ----------------------------------

// Parses a raw 34-byte FLAC `STREAMINFO` payload into `FlacStreamInfo`.
fn flac_parse_streaminfo_bytes(src: const u8[:]) -> FlacStreamInfo, CodecError {
    guard src.len >= 34 else { return FlacStreamInfo { .. }, CodecError.InvalidHeader; }

    let min_bs = codec_read_be_u16(src, 0);
    let max_bs = codec_read_be_u16(src, 2);
    let min_fs: u32 = ((src[4] as u32) << 16) | ((src[5] as u32) << 8) | src[6];
    let max_fs: u32 = ((src[7] as u32) << 16) | ((src[8] as u32) << 8) | src[9];

    let sr_b0:       u32 = src[10];
    let sr_b1:       u32 = src[11];
    let sr_b2:       u32 = src[12];
    let sample_rate: u32 = (sr_b0 << 12) | (sr_b1 << 4) | (sr_b2 >> 4);

    let ch_byte = src[12];
    let bps_byte = src[13];
    let channels:        u8 = ((ch_byte >> 1) & 0x07) + 1;
    let bits_per_sample: u8 = (((ch_byte & 0x01) << 4) | (bps_byte >> 4)) + 1;

    let total_hi:      u64 = bps_byte & 0x0F;
    let total_lo:      u64 = codec_read_be_u32(src, 14);
    let total_samples: u64 = (total_hi << 32) | total_lo;

    guard min_bs >= 16 && max_bs >= 16 && min_bs <= max_bs else {
        return FlacStreamInfo { .. }, CodecError.InvalidHeader;
    }
    guard max_bs <= FLAC_MAX_BLOCK_SIZE else {
        return FlacStreamInfo { .. }, CodecError.UnsupportedBlockSize;
    }
    guard sample_rate > 0 && sample_rate <= 655350 else {
        return FlacStreamInfo { .. }, CodecError.UnsupportedSampleRate;
    }
    guard channels >= 1 && channels <= FLAC_MAX_CHANNELS else {
        return FlacStreamInfo { .. }, CodecError.UnsupportedChannelLayout;
    }
    let max_bs_i: i64 = max_bs;
    let ch_i:     i64 = channels;
    guard max_bs_i * ch_i <= FLAC_CH_BUF_CAP else {
        return FlacStreamInfo { .. }, CodecError.UnsupportedBlockSize;
    }
    guard bits_per_sample >= FLAC_MIN_BITS_SAMPLE && bits_per_sample <= FLAC_MAX_BITS_SAMPLE else {
        return FlacStreamInfo { .. }, CodecError.UnsupportedBitDepth;
    }

    var md5: u8[16] = [0; 16];
    md5[..].copy_from(src[18..34]);

    return FlacStreamInfo {
        min_block_size:  min_bs,
        max_block_size:  max_bs,
        min_frame_size:  min_fs,
        max_frame_size:  max_fs,
        sample_rate:     sample_rate,
        channels:        channels,
        bits_per_sample: bits_per_sample,
        total_samples:   total_samples,
        md5:             md5,
    }, CodecError.None;
}

// Parses a `FLAC_META_SEEKTABLE` payload (`block_len % 18 == 0`), skipping placeholder points
// and downsampling uniformly if the table exceeds `FLAC_MAX_SEEKPOINTS`.
fn flac_parse_seektable(dec: FlacDecoder&, blk: const u8[:]) -> CodecError {
    guard blk.len % 18 == 0 else { return CodecError.InvalidHeader; }
    dec.seektable_len = 0;
    let total_pts = blk.len / 18;
    if total_pts == 0 {
        return CodecError.None;
    }
    let stride: i64 = if total_pts > FLAC_MAX_SEEKPOINTS {
        (total_pts + FLAC_MAX_SEEKPOINTS - 1) / FLAC_MAX_SEEKPOINTS
    } else {
        1
    };
    for idx in total_pts {
        let off = idx * 18;
        let s_hi:       u64 = codec_read_be_u32(blk, off);
        let s_lo:       u64 = codec_read_be_u32(blk, off + 4);
        let sample_num: u64 = (s_hi << 32) | s_lo;
        if sample_num == FLAC_SEEKPOINT_PLACEHOLDER {
            continue;
        }
        let o_hi:       u64 = codec_read_be_u32(blk, off + 8);
        let o_lo:       u64 = codec_read_be_u32(blk, off + 12);
        let stream_off: u64 = (o_hi << 32) | o_lo;
        let f_samples = codec_read_be_u16(blk, off + 16);
        if (idx % stride) == 0 && dec.seektable_len < FLAC_MAX_SEEKPOINTS {
            dec.seektable[dec.seektable_len] = FlacSeekPoint {
                sample_number: sample_num,
                stream_offset: stream_off,
                frame_samples: f_samples,
            };
            dec.seektable_len += 1;
        }
    }
    return CodecError.None;
}

// Parses the `"fLaC"` stream marker, mandatory `STREAMINFO` block, and any trailing
// metadata blocks (`PADDING`, `APPLICATION`, `SEEKTABLE`, `VORBIS_COMMENT`, `CUESHEET`,
// `PICTURE`), returning the byte offset of the first audio frame.
//
// Example:
//   var dec = FlacDecoder { .. };
//   let first_frame_off, err = dec.parse_stream_header(file_bytes);
fn parse_stream_header(dec: FlacDecoder&, src: const u8[:]) -> i64, CodecError {
    dec.reset();
    var committed = false;
    defer if !committed {
        dec.reset();
    }

    guard src.len >= 4 else { return 0, CodecError.NeedMoreInput; }
    guard src[0] == 'f' && src[1] == 'L' && src[2] == 'a' && src[3] == 'C' else {
        return 0, CodecError.InvalidMagic;
    }

    var pos: i64 = 4;
    var is_last = false;
    var first_block = true;
    var got_streaminfo = false;

    while !is_last {
        guard pos + 4 <= src.len else { return 0, CodecError.NeedMoreInput; }
        let hdr0 = src[pos];
        is_last = (hdr0 & 0x80) != 0;
        let block_type: u8 = hdr0 & 0x7F;
        guard block_type != FLAC_META_INVALID else { return 0, CodecError.ReservedField; }

        let b1:        i64 = src[pos + 1];
        let b2:        i64 = src[pos + 2];
        let b3:        i64 = src[pos + 3];
        let block_len: i64 = (b1 << 16) | (b2 << 8) | b3;
        pos += 4;

        guard pos + block_len <= src.len else { return 0, CodecError.NeedMoreInput; }

        if first_block {
            guard block_type == FLAC_META_STREAMINFO else { return 0, CodecError.InvalidHeader; }
            first_block = false;
        } else if block_type == FLAC_META_STREAMINFO {
            return 0, CodecError.InvalidHeader;
        }

        if block_type == FLAC_META_STREAMINFO {
            guard block_len == 34 else { return 0, CodecError.InvalidHeader; }
            let info, si_err = flac_parse_streaminfo_bytes(src[pos..pos + 34]);
            guard si_err.ok() else { return 0, si_err; }
            dec.stream_info = info;
            dec.has_stream_info = true;
            got_streaminfo = true;
        } else if block_type == FLAC_META_SEEKTABLE {
            let st_err = flac_parse_seektable(dec, src[pos..pos + block_len]);
            guard st_err.ok() else { return 0, st_err; }
        }

        pos += block_len;
    }

    guard got_streaminfo else { return 0, CodecError.InvalidHeader; }
    dec.first_frame_off = pos;
    committed = true;
    return pos, CodecError.None;
}

// Initializes `FlacDecoder` from raw container extradata: accepts full `"fLaC..."` blocks,
// MP4 `dfLa` metadata blocks (`0x00`/`0x80` + len + 34-byte STREAMINFO), or bare 34-byte `STREAMINFO`.
fn init_raw_streaminfo(dec: FlacDecoder&, streaminfo: const u8[:]) -> CodecError {
    dec.reset();
    if streaminfo.len >= 4
        && streaminfo[0] == 'f' && streaminfo[1] == 'L' && streaminfo[2] == 'a' && streaminfo[3] == 'C' {
        let _, err = dec.parse_stream_header(streaminfo);
        return err;
    }
    if streaminfo.len == 34 {
        let info, err = flac_parse_streaminfo_bytes(streaminfo);
        guard err.ok() else { return err; }
        dec.stream_info = info;
        dec.has_stream_info = true;
        return CodecError.None;
    }
    if streaminfo.len >= 38 && (streaminfo[0] & 0x7F) == FLAC_META_STREAMINFO
        && streaminfo[1] == 0 && streaminfo[2] == 0 && streaminfo[3] == 34 {
        let info, err = flac_parse_streaminfo_bytes(streaminfo[4..38]);
        guard err.ok() else { return err; }
        dec.stream_info = info;
        dec.has_stream_info = true;
        return CodecError.None;
    }
    if streaminfo.len >= 42
        && streaminfo[0] == 0 && streaminfo[1] == 0 && streaminfo[2] == 0 && streaminfo[3] == 0
        && (streaminfo[4] & 0x7F) == FLAC_META_STREAMINFO
        && streaminfo[5] == 0 && streaminfo[6] == 0 && streaminfo[7] == 34 {
        let info, err = flac_parse_streaminfo_bytes(streaminfo[8..42]);
        guard err.ok() else { return err; }
        dec.stream_info = info;
        dec.has_stream_info = true;
        return CodecError.None;
    }
    return CodecError.InvalidHeader;
}

// ---- frame header parser (rfc 9639 section 9.1) ----------------------------

// Decodes a 1..7 byte UTF-8-like coded frame or sample number (RFC 9639 Section 9.1.5).
fn flac_read_utf8_number(src: const u8[:], pos: i64, max_bytes: i64) -> u64, i64, CodecError {
    guard pos >= 0 && pos < src.len else { return 0, 0, CodecError.NeedMoreInput; }
    let b0 = src[pos];

    if (b0 & 0x80) == 0 {
        return b0, 1, CodecError.None;
    }

    let inv: u64 = (~b0) & 0xFF;
    let ones = clz(inv << 56);
    guard ones >= 2 && ones <= 7 && ones <= max_bytes else {
        return 0, 0, CodecError.InvalidHeader;
    }
    guard pos + ones <= src.len else { return 0, 0, CodecError.NeedMoreInput; }

    var val: i64 = (b0 as i64) & ((1 << ((7 - ones) as! u64)) - 1);
    for k in 1..ones {
        let c = src[pos + k];
        guard (c & 0xC0) == 0x80 else { return 0, 0, CodecError.InvalidHeader; }
        val = (val << 6) | (c & 0x3F);
    }

    return val as! u64, ones, CodecError.None;
}

// Parses and CRC-8-verifies one FLAC frame header (RFC 9639 Section 9.1).
//
// Example:
//   let hdr, err = dec.parse_frame_header(frame_bytes);
fn parse_frame_header(dec: const FlacDecoder&, frame_src: const u8[:]) -> FlacFrameHeader, CodecError {
    guard frame_src.len >= 6 else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }

    let b0 = frame_src[0];
    let b1 = frame_src[1];
    guard b0 == 0xFF && (b1 & 0xFC) == 0xF8 else {
        return FlacFrameHeader { .. }, CodecError.InvalidMagic;
    }
    guard (b1 & 0x02) == 0 else {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    }
    let variable_block_size = (b1 & 0x01) != 0;

    let b2 = frame_src[2];
    let b3 = frame_src[3];
    guard (b3 & 0x01) == 0 else {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    }

    let bs_code:   u8 = b2 >> 4;
    let sr_code:   u8 = b2 & 0x0F;
    let ch_assign: u8 = b3 >> 4;
    let ss_code:   u8 = (b3 >> 1) & 0x07;

    var block_size: i64 = 0;
    if bs_code == 0 {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    } else if bs_code == 1 {
        block_size = 192;
    } else if bs_code >= 2 && bs_code <= 5 {
        block_size = 576 << (bs_code - 2);
    } else if bs_code >= 8 {
        block_size = 256 << (bs_code - 8);
    }

    var sample_rate: u32 = 0;
    if sr_code == 15 {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    } else if sr_code == 0 {
        guard dec.has_stream_info && dec.stream_info.sample_rate > 0 else {
            return FlacFrameHeader { .. }, CodecError.UnsupportedSampleRate;
        }
        sample_rate = dec.stream_info.sample_rate;
    } else if sr_code <= 11 {
        sample_rate = FLAC_SAMPLE_RATE_TABLE[sr_code];
    }

    var channels: u8 = 0;
    if ch_assign <= 5 {
        channels = ch_assign + 1;
    } else if ch_assign == FLAC_CHAN_LEFT_SIDE
        || ch_assign == FLAC_CHAN_RIGHT_SIDE
        || ch_assign == FLAC_CHAN_MID_SIDE {
        channels = 2;
    } else {
        return FlacFrameHeader { .. }, CodecError.UnsupportedChannelLayout;
    }

    var bits_per_sample: u8 = 0;
    if ss_code == 0 {
        guard dec.has_stream_info
            && dec.stream_info.bits_per_sample >= FLAC_MIN_BITS_SAMPLE
            && dec.stream_info.bits_per_sample <= FLAC_MAX_BITS_SAMPLE else {
            return FlacFrameHeader { .. }, CodecError.UnsupportedBitDepth;
        }
        bits_per_sample = dec.stream_info.bits_per_sample;
    } else if ss_code == 1 {
        bits_per_sample = 8;
    } else if ss_code == 2 {
        bits_per_sample = 12;
    } else if ss_code == 4 {
        bits_per_sample = 16;
    } else if ss_code == 5 {
        bits_per_sample = 20;
    } else if ss_code == 6 {
        bits_per_sample = 24;
    } else {
        return FlacFrameHeader { .. }, CodecError.ReservedField;
    }

    var pos: i64 = 4;
    let max_utf8: i64 = if variable_block_size { 7 } else { 6 };
    let num, num_len, num_err = flac_read_utf8_number(frame_src, pos, max_utf8);
    guard num_err.ok() else { return FlacFrameHeader { .. }, num_err; }
    pos += num_len;

    if bs_code == 6 {
        guard pos + 1 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        block_size = (frame_src[pos] as i64) + 1;
        pos += 1;
    } else if bs_code == 7 {
        guard pos + 2 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        let raw_bs = codec_read_be_u16(frame_src, pos);
        guard raw_bs != 0xFFFF else { return FlacFrameHeader { .. }, CodecError.UnsupportedBlockSize; }
        block_size = (raw_bs as i64) + 1;
        pos += 2;
    }

    let ch_i: i64 = channels;
    guard block_size >= 1 && block_size <= FLAC_MAX_BLOCK_SIZE
        && block_size * ch_i <= FLAC_CH_BUF_CAP else {
        return FlacFrameHeader { .. }, CodecError.UnsupportedBlockSize;
    }

    if sr_code == 12 {
        guard pos + 1 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        sample_rate = (frame_src[pos] as u32) * 1000;
        pos += 1;
    } else if sr_code == 13 {
        guard pos + 2 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        sample_rate = codec_read_be_u16(frame_src, pos);
        pos += 2;
    } else if sr_code == 14 {
        guard pos + 2 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
        sample_rate = (codec_read_be_u16(frame_src, pos) as u32) * 10;
        pos += 2;
    }

    guard sample_rate > 0 else { return FlacFrameHeader { .. }, CodecError.UnsupportedSampleRate; }

    guard pos + 1 <= frame_src.len else { return FlacFrameHeader { .. }, CodecError.NeedMoreInput; }
    let expected_crc8 = frame_src[pos];
    let actual_crc8 = flac_crc8(frame_src[0..pos]);
    guard actual_crc8 == expected_crc8 else {
        return FlacFrameHeader { .. }, CodecError.ChecksumMismatch;
    }
    pos += 1;

    return FlacFrameHeader {
        variable_block_size: variable_block_size,
        block_size:          block_size,
        sample_rate:         sample_rate,
        channel_assignment:  ch_assign,
        channels:            channels,
        bits_per_sample:     bits_per_sample,
        frame_or_sample_num: num,
        header_len:          pos,
    }, CodecError.None;
}

// ---- checkfree sample reconstruction kernels -------------------------------

// Fills `out[0..block_size]` with a constant sample value.
checkfree fn flac_fill_constant(out: i32[:], block_size: i64, value: i32) {
    guard block_size >= 0 && block_size <= out.len else { return; }
    for i in 0..block_size {
        out[i] = value;
    }
}

// Restores FIXED-predictor subframes of order 1..4 in-place using exact `i64` arithmetic.
checkfree fn flac_restore_fixed(out: i32[:], block_size: i64, order: i64) {
    guard order >= 1 && order <= 4 && block_size >= order && block_size <= out.len else {
        return;
    }
    if order == 1 {
        for i in 1..block_size {
            let s = (out[i] as i64) + out[i - 1];
            out[i] = s as! i32;
        }
    } else if order == 2 {
        for i in 2..block_size {
            let s = out[i] + 2 * (out[i - 1] as i64) - out[i - 2];
            out[i] = s as! i32;
        }
    } else if order == 3 {
        for i in 3..block_size {
            let s = out[i]
                + 3 * (out[i - 1] as i64)
                - 3 * (out[i - 2] as i64)
                + out[i - 3];
            out[i] = s as! i32;
        }
    } else {
        for i in 4..block_size {
            let s = out[i]
                + 4 * (out[i - 1] as i64)
                - 6 * (out[i - 2] as i64)
                + 4 * (out[i - 3] as i64)
                - out[i - 4];
            out[i] = s as! i32;
        }
    }
}

// Restores LPC-predictor subframes of order 1..32 in-place using a 64-bit accumulator
// so 24-bit samples and 15-bit QLP coefficients never overflow.
checkfree fn flac_restore_lpc(
    out:        i32[:],
    block_size: i64,
    coefs:      const i32[32]&,
    order:      i64,
    qlp_shift:  i32,
) {
    guard order >= 1 && order <= FLAC_MAX_LPC_ORDER && block_size >= order && block_size <= out.len
        && qlp_shift >= 0 && qlp_shift <= 31 else {
        return;
    }
    let shift: i64 = qlp_shift;

    // Register-resident sliding window for orders <= 8 (eliminates inner-loop memory reads).
    if order <= 8 && block_size >= 8 {
        var i: i64 = order;
        while i < 8 {
            var sum: i64 = 0;
            for j in 0..order {
                let p = i - 1 - j;
                if p >= 0 && p < out.len {
                    sum += (coefs[j] as i64) * out[p];
                }
            }
            out[i] = (out[i] + (sum >> shift)) as! i32;
            i += 1;
        }
        let c0: i64 = coefs[0];
        let c1: i64 = if order > 1 { coefs[1] } else { 0 };
        let c2: i64 = if order > 2 { coefs[2] } else { 0 };
        let c3: i64 = if order > 3 { coefs[3] } else { 0 };
        let c4: i64 = if order > 4 { coefs[4] } else { 0 };
        let c5: i64 = if order > 5 { coefs[5] } else { 0 };
        let c6: i64 = if order > 6 { coefs[6] } else { 0 };
        let c7: i64 = if order > 7 { coefs[7] } else { 0 };
        var s0: i64 = out[7];
        var s1: i64 = out[6];
        var s2: i64 = out[5];
        var s3: i64 = out[4];
        var s4: i64 = out[3];
        var s5: i64 = out[2];
        var s6: i64 = out[1];
        var s7: i64 = out[0];
        for idx in 8..block_size {
            let sum = s0 * c0 + s1 * c1 + s2 * c2 + s3 * c3 + s4 * c4 + s5 * c5 + s6 * c6 + s7 * c7;
            let cur = out[idx] + (sum >> shift);
            // Truncate back to `i32` before shifting into `s0` (RFC 9639 wrapping) so corrupt inputs cannot grow `s0` unboundedly and overflow `i64`.
            let s_cur = cur as! i32;
            out[idx] = s_cur;
            s7 = s6;
            s6 = s5;
            s5 = s4;
            s4 = s3;
            s3 = s2;
            s2 = s1;
            s1 = s0;
            s0 = s_cur;
        }
        return;
    }

    // Register-resident sliding window for orders 9..12 (standard FLAC high-compression orders).
    if order <= 12 && block_size >= 12 {
        var i: i64 = order;
        while i < 12 {
            var sum: i64 = 0;
            for j in 0..order {
                let p = i - 1 - j;
                if p >= 0 && p < out.len {
                    sum += (coefs[j] as i64) * out[p];
                }
            }
            out[i] = (out[i] + (sum >> shift)) as! i32;
            i += 1;
        }
        let c0:  i64 = coefs[0];
        let c1:  i64 = coefs[1];
        let c2:  i64 = coefs[2];
        let c3:  i64 = coefs[3];
        let c4:  i64 = coefs[4];
        let c5:  i64 = coefs[5];
        let c6:  i64 = coefs[6];
        let c7:  i64 = coefs[7];
        let c8:  i64 = coefs[8];
        let c9:  i64 = if order > 9 { coefs[9] } else { 0 };
        let c10: i64 = if order > 10 { coefs[10] } else { 0 };
        let c11: i64 = if order > 11 { coefs[11] } else { 0 };
        var s0:  i64 = out[11];
        var s1:  i64 = out[10];
        var s2:  i64 = out[9];
        var s3:  i64 = out[8];
        var s4:  i64 = out[7];
        var s5:  i64 = out[6];
        var s6:  i64 = out[5];
        var s7:  i64 = out[4];
        var s8:  i64 = out[3];
        var s9:  i64 = out[2];
        var s10: i64 = out[1];
        var s11: i64 = out[0];
        for idx in 12..block_size {
            let sum = s0 * c0 + s1 * c1 + s2 * c2 + s3 * c3 + s4 * c4 + s5 * c5
                + s6 * c6 + s7 * c7 + s8 * c8 + s9 * c9 + s10 * c10 + s11 * c11;
            let cur = out[idx] + (sum >> shift);
            let s_cur = cur as! i32;
            out[idx] = s_cur;
            s11 = s10;
            s10 = s9;
            s9 = s8;
            s8 = s7;
            s7 = s6;
            s6 = s5;
            s5 = s4;
            s4 = s3;
            s3 = s2;
            s2 = s1;
            s1 = s0;
            s0 = s_cur;
        }
        return;
    }

    for i in order..block_size {
        var sum: i64 = 0;
        for j in 0..order {
            let prev_idx = i - 1 - j;
            if prev_idx >= 0 && prev_idx < out.len {
                sum += (coefs[j] as i64) * out[prev_idx];
            }
        }
        let pred:   i64 = sum >> shift;
        let sample: i64 = out[i] + pred;
        out[i] = sample as! i32;
    }
}

// Shifts every sample in `out[0..block_size]` left by `wasted` bits (RFC 9639 Section 9.2).
checkfree fn flac_apply_wasted_bits(out: i32[:], block_size: i64, wasted: i32) {
    guard block_size >= 0 && block_size <= out.len && wasted > 0 && wasted < 32 else {
        return;
    }
    let shift: u64 = wasted as! u64;
    for i in 0..block_size {
        let bits: u64 = out[i] as! u64;
        out[i] = ((bits << shift) as! i64) as! i32;
    }
}

// Applies exact lossless stereo decorrelation inside `ch_buf` (`ch0` at `0`, `ch1` at `block_size`).
checkfree fn flac_decorrelate_stereo(
    ch_buf:             i32[:],
    block_size:         i64,
    channel_assignment: u8,
) {
    guard block_size >= 0 && block_size <= FLAC_MAX_BLOCK_SIZE
        && block_size <= ch_buf.len - block_size else {
        return;
    }
    if channel_assignment == FLAC_CHAN_LEFT_SIDE {
        for i in 0..block_size {
            let left: i64 = ch_buf[i];
            let side: i64 = ch_buf[block_size + i];
            ch_buf[block_size + i] = (left - side) as! i32;
        }
    } else if channel_assignment == FLAC_CHAN_RIGHT_SIDE {
        for i in 0..block_size {
            let side:  i64 = ch_buf[i];
            let right: i64 = ch_buf[block_size + i];
            ch_buf[i] = (right + side) as! i32;
        }
    } else if channel_assignment == FLAC_CHAN_MID_SIDE {
        for i in 0..block_size {
            let mid:   i64 = ch_buf[i];
            let side:  i64 = ch_buf[block_size + i];
            let mid64: i64 = (mid << 1) | (side & 1);
            ch_buf[i] = ((mid64 + side) >> 1) as! i32;
            ch_buf[block_size + i] = ((mid64 - side) >> 1) as! i32;
        }
    }
}

// Interleaves decoded channel buffers (`ch * block_size + i`) into caller-owned `i32` PCM output.
checkfree fn flac_interleave_i32(
    ch_buf:     const i32[:],
    channels:   u8,
    block_size: i64,
    out_i32:    i32[:],
) {
    guard block_size >= 0 && block_size <= FLAC_MAX_BLOCK_SIZE else { return; }
    if channels == 1 {
        guard block_size <= ch_buf.len && block_size <= out_i32.len else { return; }
        for i in 0..block_size {
            out_i32[i] = ch_buf[i];
        }
    } else if channels == 2 {
        guard block_size <= ch_buf.len - block_size && block_size * 2 <= out_i32.len else {
            return;
        }
        for i in 0..block_size {
            let base = i * 2;
            if base >= 0 && base + 1 < out_i32.len {
                out_i32[base] = ch_buf[i];
                out_i32[base + 1] = ch_buf[block_size + i];
            }
        }
    } else if channels >= 3 && channels <= FLAC_MAX_CHANNELS {
        let nch: i64 = channels;
        guard nch * block_size <= ch_buf.len && block_size * nch <= out_i32.len else {
            return;
        }
        for i in 0..block_size {
            let dst_base = i * nch;
            for c in 0..nch {
                let src_idx = c * block_size + i;
                let dst_idx = dst_base + c;
                if src_idx >= 0 && src_idx < ch_buf.len && dst_idx >= 0 && dst_idx < out_i32.len {
                    out_i32[dst_idx] = ch_buf[src_idx];
                }
            }
        }
    }
}

// Interleaves and normalizes decoded channel buffers into `f32` PCM in `[-1.0, 1.0)`.
checkfree fn flac_interleave_f32(
    ch_buf:          const i32[:],
    channels:        u8,
    block_size:      i64,
    bits_per_sample: u8,
    out_f32:         f32[:],
) {
    guard bits_per_sample >= FLAC_MIN_BITS_SAMPLE && bits_per_sample <= FLAC_MAX_BITS_SAMPLE else {
        return;
    }
    guard block_size >= 0 && block_size <= FLAC_MAX_BLOCK_SIZE else { return; }
    let scale: f32 = (1.0 / (1 << (bits_per_sample - 1))) as f32;
    if channels == 1 {
        guard block_size <= ch_buf.len && block_size <= out_f32.len else { return; }
        for i in 0..block_size {
            out_f32[i] = ch_buf[i] * scale;
        }
    } else if channels == 2 {
        guard block_size <= ch_buf.len - block_size && block_size * 2 <= out_f32.len else {
            return;
        }
        for i in 0..block_size {
            let base = i * 2;
            out_f32[base] = ch_buf[i] * scale;
            out_f32[base + 1] = ch_buf[block_size + i] * scale;
        }
    } else if channels >= 3 && channels <= FLAC_MAX_CHANNELS {
        let nch: i64 = channels;
        guard nch * block_size <= ch_buf.len && block_size * nch <= out_f32.len else {
            return;
        }
        for i in 0..block_size {
            let dst_base = i * nch;
            for c in 0..nch {
                let src_idx = c * block_size + i;
                let dst_idx = dst_base + c;
                if src_idx >= 0 && src_idx < ch_buf.len && dst_idx >= 0 && dst_idx < out_f32.len {
                    out_f32[dst_idx] = ch_buf[src_idx] * scale;
                }
            }
        }
    }
}

// ---- rice residual & subframe decoders (rfc 9639 section 9.2) --------------

// Decodes partitioned Rice residuals (coding methods 0 and 1, including escape partitions)
// into `out[predictor_order..block_size]`.
fn flac_decode_residual(
    r:               BitReader&,
    src:             const u8[:],
    out:             i32[:],
    block_size:      i64,
    predictor_order: i64,
) -> CodecError {
    let method, ok_m = r.read_u32(src, 2);
    guard ok_m else { return CodecError.NeedMoreInput; }
    guard method == 0 || method == 1 else { return CodecError.ReservedField; }

    let param_bits:   i32 = if method == 0 { 4 } else { 5 };
    let escape_param: u32 = if method == 0 { 15 } else { 31 };

    let p_order, ok_po = r.read_u32(src, 4);
    guard ok_po else { return CodecError.NeedMoreInput; }

    let num_partitions: i64 = 1 << p_order;
    guard block_size % num_partitions == 0 else { return CodecError.CorruptedBitstream; }
    let part_samples: i64 = block_size >> p_order;
    guard part_samples >= predictor_order else { return CodecError.CorruptedBitstream; }

    var sample_idx: i64 = predictor_order;

    for p in 0..num_partitions {
        let count: i64 = if p == 0 { part_samples - predictor_order } else { part_samples };
        let param, ok_p = r.read_u32(src, param_bits);
        guard ok_p else { return CodecError.NeedMoreInput; }

        if param == escape_param {
            let raw_bps, ok_rb = r.read_u32(src, 5);
            guard ok_rb else { return CodecError.NeedMoreInput; }
            if raw_bps == 0 {
                for _ in 0..count {
                    out[sample_idx] = 0;
                    sample_idx += 1;
                }
            } else {
                let raw_n: i32 = raw_bps as! i32;
                for _ in 0..count {
                    let val, ok_v = r.read_i32_signed(src, raw_n);
                    guard ok_v else { return CodecError.NeedMoreInput; }
                    out[sample_idx] = val;
                    sample_idx += 1;
                }
            }
        } else {
            let k_bits:  i32 = param as! i32;
            let k_shift: u64 = param;
            let rem_sh:  u64 = if k_bits > 0 { (64 - k_bits) as! u64 } else { 0 };
            let src_len = src.len;
            let end_idx = sample_idx + count;
            guard end_idx <= out.len else { return CodecError.CorruptedBitstream; }

            var bb = r.bit_buf;
            var bc = r.bit_count;
            var pos = r.byte_pos;

            for si in sample_idx..end_idx {
                if bc <= 32 && pos + 3 < src_len {
                    let b0:  u64 = src[pos];
                    let b1:  u64 = src[pos + 1];
                    let b2:  u64 = src[pos + 2];
                    let b3:  u64 = src[pos + 3];
                    let w32: u64 = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
                    bb |= w32 << ((32 - bc) as! u64);
                    bc += 32;
                    pos += 4;
                }
                if bb != 0 {
                    let lz = clz(bb) as! i32;
                    let need = lz + 1 + k_bits;
                    if need <= bc {
                        let rem: u64 = if k_bits > 0 {
                            (bb << ((lz + 1) as! u64)) >> rem_sh
                        } else {
                            0
                        };
                        bb = if need < 64 { bb << (need as! u64) } else { 0 };
                        bc -= need;
                        let u:   u64 = ((lz as u64) << k_shift) | rem;
                        let res: i32 = ((u >> 1) as! i32) ^ -((u & 1) as! i32);
                        out[si] = res;
                        continue;
                    }
                }

                // Slow path: very long unary run (> 32 zeros) or near end-of-buffer.
                r.bit_buf = bb;
                r.bit_count = bc;
                r.byte_pos = pos;
                let q, ok_q = r.read_unary_zeros(src);
                if !ok_q {
                    if r.bits_remaining(src) == 0 {
                        return CodecError.NeedMoreInput;
                    }
                    return CodecError.CorruptedBitstream;
                }
                var rem_s: u32 = 0;
                if k_bits > 0 {
                    let rv, ok_r = r.read_u32(src, k_bits);
                    guard ok_r else { return CodecError.NeedMoreInput; }
                    rem_s = rv;
                }
                let u_s: u64 = ((q as u64) << k_shift) | rem_s;
                guard u_s <= 0xFFFFFFFF else { return CodecError.CorruptedBitstream; }
                let half_s: i64 = (u_s >> 1) as! i64;
                let res_s:  i64 = if (u_s & 1) == 0 { half_s } else { -half_s - 1 };
                out[si] = res_s as! i32;
                bb = r.bit_buf;
                bc = r.bit_count;
                pos = r.byte_pos;
            }
            r.bit_buf = bb;
            r.bit_count = bc;
            r.byte_pos = pos;
            sample_idx = end_idx;
        }
    }

    return CodecError.None;
}

// Decodes one RFC 9639 subframe (`CONSTANT`, `VERBATIM`, `FIXED`, or `LPC`) into `out[0..block_size]`.
fn flac_decode_subframe(
    r:          BitReader&,
    src:        const u8[:],
    out:        i32[:],
    block_size: i64,
    sub_bps:    i32,
) -> CodecError {
    guard block_size >= 1 && block_size <= out.len else { return CodecError.UnsupportedBlockSize; }
    guard sub_bps >= 1 && sub_bps <= 32 else { return CodecError.UnsupportedBitDepth; }

    let hdr, ok_hdr = r.read_u32(src, 8);
    guard ok_hdr else { return CodecError.NeedMoreInput; }
    guard (hdr & 0x80) == 0 else { return CodecError.CorruptedBitstream; }

    let sub_type: u32 = (hdr >> 1) & 0x3F;
    let has_wasted = (hdr & 0x01) != 0;

    var wasted: i32 = 0;
    if has_wasted {
        let k, ok_w = r.read_unary_zeros(src);
        if !ok_w {
            if r.bits_remaining(src) == 0 {
                return CodecError.NeedMoreInput;
            }
            return CodecError.CorruptedBitstream;
        }
        guard (k as i64) + 1 < sub_bps else { return CodecError.CorruptedBitstream; }
        wasted = (k as! i32) + 1;
    }

    let eff_bps: i32 = sub_bps - wasted;

    if sub_type == 0 {
        let val, ok_c = r.read_i32_signed(src, eff_bps);
        guard ok_c else { return CodecError.NeedMoreInput; }
        flac_fill_constant(out, block_size, val);
    } else if sub_type == 1 {
        for i in 0..block_size {
            let val, ok_v = r.read_i32_signed(src, eff_bps);
            guard ok_v else { return CodecError.NeedMoreInput; }
            out[i] = val;
        }
    } else if sub_type >= 8 && sub_type <= 12 {
        let order: i64 = sub_type - 8;
        guard order <= block_size else { return CodecError.CorruptedBitstream; }
        for i in 0..order {
            let warm, ok_wm = r.read_i32_signed(src, eff_bps);
            guard ok_wm else { return CodecError.NeedMoreInput; }
            out[i] = warm;
        }
        let res_err = flac_decode_residual(r, src, out, block_size, order);
        guard res_err.ok() else { return res_err; }
        if order > 0 {
            flac_restore_fixed(out, block_size, order);
        }
    } else if sub_type >= 32 && sub_type <= 63 {
        let order: i64 = sub_type - 31;
        guard order >= 1 && order <= FLAC_MAX_LPC_ORDER && order <= block_size else {
            return CodecError.CorruptedBitstream;
        }
        for i in 0..order {
            let warm, ok_wm = r.read_i32_signed(src, eff_bps);
            guard ok_wm else { return CodecError.NeedMoreInput; }
            out[i] = warm;
        }

        let qlp_prec_raw, ok_qp = r.read_u32(src, 4);
        guard ok_qp else { return CodecError.NeedMoreInput; }
        guard qlp_prec_raw != 15 else { return CodecError.ReservedField; }
        let qlp_prec: i32 = (qlp_prec_raw as! i32) + 1;

        let qlp_shift, ok_qs = r.read_i32_signed(src, 5);
        guard ok_qs else { return CodecError.NeedMoreInput; }
        guard qlp_shift >= 0 else { return CodecError.CorruptedBitstream; }

        var coefs: i32[32] = [0; 32];
        for j in 0..order {
            let c, ok_c = r.read_i32_signed(src, qlp_prec);
            guard ok_c else { return CodecError.NeedMoreInput; }
            coefs[j] = c;
        }

        let res_err = flac_decode_residual(r, src, out, block_size, order);
        guard res_err.ok() else { return res_err; }
        flac_restore_lpc(out, block_size, coefs, order, qlp_shift);
    } else {
        return CodecError.ReservedField;
    }

    if wasted > 0 {
        flac_apply_wasted_bits(out, block_size, wasted);
    }
    return CodecError.None;
}

// ---- full frame decoders ---------------------------------------------------

// Internal shared frame body decoder: decodes all subframes into `dec.ch_buf`,
// verifies zero-padding alignment and frame CRC-16, and applies stereo decorrelation.
fn decode_frame_body(
    dec:       FlacDecoder&,
    frame_src: const u8[:],
    hdr:       const FlacFrameHeader&,
) -> i64, CodecError {
    let ch_i: i64 = hdr.channels;
    guard hdr.block_size >= 1 && hdr.block_size <= FLAC_MAX_BLOCK_SIZE
        && hdr.block_size * ch_i <= FLAC_CH_BUF_CAP else {
        return 0, CodecError.UnsupportedBlockSize;
    }
    var br = BitReader { byte_pos: hdr.header_len, .. };

    if hdr.channels == 2 {
        var bps0: i32 = hdr.bits_per_sample;
        var bps1: i32 = hdr.bits_per_sample;
        if hdr.channel_assignment == FLAC_CHAN_LEFT_SIDE
            || hdr.channel_assignment == FLAC_CHAN_MID_SIDE {
            bps1 += 1;
        } else if hdr.channel_assignment == FLAC_CHAN_RIGHT_SIDE {
            bps0 += 1;
        }
        let err0 = flac_decode_subframe(br, frame_src, dec.ch_buf[0..hdr.block_size], hdr.block_size, bps0);
        guard err0.ok() else { return 0, err0; }
        let err1 = flac_decode_subframe(
            br, frame_src, dec.ch_buf[hdr.block_size..hdr.block_size * 2], hdr.block_size, bps1,
        );
        guard err1.ok() else { return 0, err1; }
    } else {
        let nch: i64 = hdr.channels;
        guard nch >= 1 && nch <= FLAC_MAX_CHANNELS else {
            return 0, CodecError.UnsupportedChannelLayout;
        }
        for ch in 0..nch {
            let off = ch * hdr.block_size;
            let err = flac_decode_subframe(
                br, frame_src, dec.ch_buf[off..off + hdr.block_size], hdr.block_size, hdr.bits_per_sample,
            );
            guard err.ok() else { return 0, err; }
        }
    }

    // RFC 9639 Section 9.3: zero-pad remaining bits to the next byte boundary.
    let pad_bits = br.bit_count & 7;
    if pad_bits > 0 {
        let pad_val, ok_pad = br.read_u32(frame_src, pad_bits);
        guard ok_pad else { return 0, CodecError.NeedMoreInput; }
        guard pad_val == 0 else { return 0, CodecError.CorruptedBitstream; }
    }

    let body_end = br.bytes_consumed();
    guard body_end >= hdr.header_len && body_end + 2 <= frame_src.len else {
        return 0, CodecError.NeedMoreInput;
    }

    let expected_crc16 = codec_read_be_u16(frame_src, body_end);
    let actual_crc16 = flac_crc16(frame_src[0..body_end]);
    guard actual_crc16 == expected_crc16 else {
        return 0, CodecError.ChecksumMismatch;
    }

    if hdr.channels == 2 && hdr.channel_assignment >= FLAC_CHAN_LEFT_SIDE {
        flac_decorrelate_stereo(dec.ch_buf[..], hdr.block_size, hdr.channel_assignment);
    }

    return body_end + 2, CodecError.None;
}

// ---- RFC 1321 MD5 verification for RFC 9639 STREAMINFO.md5 -----------------

const FLAC_MD5_K: u32[64] = [
    0xD76AA478, 0xE8C7B756, 0x242070DB, 0xC1BDCEEE, 0xF57C0FAF, 0x4787C62A, 0xA8304613, 0xFD469501,
    0x698098D8, 0x8B44F7AF, 0xFFFF5BB1, 0x895CD7BE, 0x6B901122, 0xFD987193, 0xA679438E, 0x49B40821,
    0xF61E2562, 0xC040B340, 0x265E5A51, 0xE9B6C7AA, 0xD62F105D, 0x02441453, 0xD8A1E681, 0xE7D3FBC8,
    0x21E1CDE6, 0xC33707D6, 0xF4D50D87, 0x455A14ED, 0xA9E3E905, 0xFCEFA3F8, 0x676F02D9, 0x8D2A4C8A,
    0xFFFA3942, 0x8771F681, 0x6D9D6122, 0xFDE5380C, 0xA4BEEA44, 0x4BDECFA9, 0xF6BB4B60, 0xBEBFBC70,
    0x289B7EC6, 0xEAA127FA, 0xD4EF3085, 0x04881D05, 0xD9D4D039, 0xE6DB99E5, 0x1FA27CF8, 0xC4AC5665,
    0xF4292244, 0x432AFF97, 0xAB9423A7, 0xFC93A039, 0x655B59C3, 0x8F0CCC92, 0xFFEFF47D, 0x85845DD1,
    0x6FA87E4F, 0xFE2CE6E0, 0xA3014314, 0x4E0811A1, 0xF7537E82, 0xBD3AF235, 0x2AD7D2BB, 0xEB86D391,
];

const FLAC_MD5_S: u32[64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

checkfree inline fn flac_md5_rotl(x: u32, s: u32) -> u32 {
    return (x << s) | (x >> (32 - s));
}

checkfree fn flac_md5_init(st: FlacMd5State&) {
    st = FlacMd5State { .. };
}

checkfree fn flac_md5_compress(st: FlacMd5State&, src: const u8[:], off: i64) {
    guard off >= 0 && off + 64 <= src.len else { return; }
    var m: u32[16] = [0; 16];
    for i in 16 {
        let base = off + i * 4;
        guard base >= 0 && base < src.len && base + 1 < src.len && base + 2 < src.len && base + 3 < src.len else {
            break;
        }
        let b0: u32 = src[base];
        let b1: u32 = src[base + 1];
        let b2: u32 = src[base + 2];
        let b3: u32 = src[base + 3];
        m[i] = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
    }
    var a: u32 = st.h[0];
    var b: u32 = st.h[1];
    var c: u32 = st.h[2];
    var d: u32 = st.h[3];

    for i in 64 {
        var f: u32 = 0;
        var g: i64 = 0;
        if i < 16 {
            f = (b & c) | ((~b) & d);
            g = i;
        } else if i < 32 {
            f = (d & b) | ((~d) & c);
            g = (5 * i + 1) & 15;
        } else if i < 48 {
            f = b ^ c ^ d;
            g = (3 * i + 5) & 15;
        } else {
            f = c ^ (b | (~d));
            g = (7 * i) & 15;
        }
        let f_sum: u32 = a + f + FLAC_MD5_K[i] + m[g];
        a = d;
        d = c;
        c = b;
        b = b + flac_md5_rotl(f_sum, FLAC_MD5_S[i]);
    }

    st.h[0] += a;
    st.h[1] += b;
    st.h[2] += c;
    st.h[3] += d;
}

checkfree fn flac_md5_update(st: FlacMd5State&, data: const u8[:]) {
    let n = data.len;
    guard n > 0 else { return; }
    guard st.buf_len >= 0 && st.buf_len < 64 else { st.buf_len = 0; return; }
    st.total_bytes += n as u64;
    var pos:  i64 = 0;
    var blen: i64 = st.buf_len;
    if blen > 0 {
        let space = 64 - blen;
        let take = min(space, data.len);
        for k in take {
            let di = blen + k;
            guard di >= 0 && di < st.buf.len && k >= 0 && k < data.len else { break; }
            st.buf[di] = data[k];
        }
        blen += take;
        pos += take;
        if blen == 64 {
            flac_md5_compress(st, st.buf[..], 0);
            blen = 0;
        }
    }
    while pos >= 0 && pos + 64 <= data.len {
        flac_md5_compress(st, data, pos);
        pos += 64;
    }
    let rem = data.len - pos;
    for k in rem {
        let si = pos + k;
        guard k >= 0 && k < st.buf.len && si >= 0 && si < data.len else { break; }
        st.buf[k] = data[si];
    }
    st.buf_len = if rem > 0 { rem } else { blen };
}

checkfree fn flac_md5_finalize(st_in: const FlacMd5State&) -> u8[16] {
    var st: FlacMd5State = st_in;
    let bit_len: u64 = st.total_bytes * 8;
    var pad_buf: u8[128] = [0; 128];
    pad_buf[0] = 0x80;
    let rem = st.buf_len & 63;
    let pad_len: i64 = if rem < 56 { 56 - rem } else { 120 - rem };
    guard pad_len >= 1 && pad_len <= 64 else { return [0; 16]; }
    flac_md5_update(st, pad_buf[..pad_len]);

    var len_le: u8[8] = [0; 8];
    for i in 8 {
        len_le[i] = (bit_len >> ((i * 8) as u64)) as! u8;
    }
    flac_md5_update(st, len_le[..]);

    var out: u8[16] = [0; 16];
    for w in 4 {
        let v = st.h[w];
        out[w * 4] = v as! u8;
        out[w * 4 + 1] = (v >> 8) as! u8;
        out[w * 4 + 2] = (v >> 16) as! u8;
        out[w * 4 + 3] = (v >> 24) as! u8;
    }
    return out;
}

checkfree fn flac_md5_feed_frame(dec: FlacDecoder&, hdr: const FlacFrameHeader&) {
    let ch:  i64 = hdr.channels;
    let bs:  i64 = hdr.block_size;
    let bps: i64 = (hdr.bits_per_sample + 7) >> 3;
    guard ch >= 1 && ch <= FLAC_MAX_CHANNELS && bs >= 1 && bps >= 1 && bps <= 4 else { return; }
    guard bs * ch <= dec.ch_buf.len else { return; }

    var chunk: u8[256] = [0; 256];
    var clen:  i64     = 0;
    for i in bs {
        for c in ch {
            let idx = c * bs + i;
            guard idx >= 0 && idx < dec.ch_buf.len else { break; }
            let s: u32 = dec.ch_buf[idx] as! u32;
            if clen + bps > 256 {
                guard clen >= 0 && clen <= 256 else { clen = 0; break; }
                flac_md5_update(dec.md5, chunk[..clen]);
                clen = 0;
            }
            for b in bps {
                guard clen >= 0 && clen < 256 else { break; }
                chunk[clen] = (s >> ((b * 8) as u64)) as! u8;
                clen += 1;
            }
        }
    }
    if clen > 0 && clen <= 256 {
        flac_md5_update(dec.md5, chunk[..clen]);
    }
}

// Enables incremental MD5 digest accumulation across decoded FLAC frames.
fn enable_md5(dec: FlacDecoder&) {
    flac_md5_init(dec.md5);
    dec.md5.enabled = true;
}

// Finalizes and returns the 16-byte MD5 digest of decoded PCM audio bytes so far.
fn md5_digest(dec: const FlacDecoder&) -> u8[16] {
    return flac_md5_finalize(dec.md5);
}

// Returns true when `STREAMINFO.md5` is unset (all zeroes) or matches the decoded PCM MD5.
fn verify_md5(dec: const FlacDecoder&) -> bool {
    var all_zero = true;
    for i in 16 {
        if dec.stream_info.md5[i] != 0 {
            all_zero = false;
            break;
        }
    }
    if all_zero {
        return true;
    }
    guard dec.md5.enabled else { return false; }
    let digest = flac_md5_finalize(dec.md5);
    for i in 16 {
        if digest[i] != dec.stream_info.md5[i] {
            return false;
        }
    }
    return true;
}

// Decodes one RFC 9639 FLAC frame into bit-exact interleaved `i32` PCM samples.
//
// Example:
//   var dec = FlacDecoder { .. };
//   let off, err = dec.parse_stream_header(flac_bytes);
//   let res = dec.decode_frame_i32(flac_bytes[off..], pcm_i32);
fn decode_frame_i32(
    dec:       FlacDecoder&,
    frame_src: const u8[:],
    out_i32:   i32[:],
) -> DecodeResult {
    let hdr, hdr_err = dec.parse_frame_header(frame_src);
    guard hdr_err.ok() else {
        return DecodeResult { err: hdr_err, .. };
    }

    let needed = hdr.block_size * hdr.channels;
    guard out_i32.len >= needed else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall, .. };
    }

    let consumed, body_err = dec.decode_frame_body(frame_src, hdr);
    guard body_err.ok() else {
        return DecodeResult { err: body_err, .. };
    }

    if dec.md5.enabled {
        flac_md5_feed_frame(dec, hdr);
    }
    flac_interleave_i32(dec.ch_buf[..], hdr.channels, hdr.block_size, out_i32);
    return DecodeResult {
        bytes_consumed: consumed,
        frames_written: hdr.block_size,
        err:            CodecError.None,
    };
}

// Decodes one RFC 9639 FLAC frame into normalized interleaved `f32` PCM samples in `[-1.0, 1.0)`.
//
// Example:
//   var dec = FlacDecoder { .. };
//   let off, err = dec.parse_stream_header(flac_bytes);
//   let res = dec.decode_frame_f32(flac_bytes[off..], pcm_f32);
fn decode_frame_f32(
    dec:       FlacDecoder&,
    frame_src: const u8[:],
    out_f32:   f32[:],
) -> DecodeResult {
    let hdr, hdr_err = dec.parse_frame_header(frame_src);
    guard hdr_err.ok() else {
        return DecodeResult { err: hdr_err, .. };
    }

    let needed = hdr.block_size * hdr.channels;
    guard out_f32.len >= needed else {
        return DecodeResult { err: CodecError.OutputBufferTooSmall, .. };
    }

    let consumed, body_err = dec.decode_frame_body(frame_src, hdr);
    guard body_err.ok() else {
        return DecodeResult { err: body_err, .. };
    }

    if dec.md5.enabled {
        flac_md5_feed_frame(dec, hdr);
    }
    flac_interleave_f32(dec.ch_buf[..], hdr.channels, hdr.block_size, hdr.bits_per_sample, out_f32);
    return DecodeResult {
        bytes_consumed: consumed,
        frames_written: hdr.block_size,
        err:            CodecError.None,
    };
}

// ---- frame sync & seektable seeking ----------------------------------------

inline fn flac_frame_start_sample(dec: const FlacDecoder&, hdr: const FlacFrameHeader&) -> u64 {
    if hdr.variable_block_size {
        return hdr.frame_or_sample_num;
    }
    let bs: u64 = if dec.has_stream_info && dec.stream_info.min_block_size > 0 {
        dec.stream_info.min_block_size
    } else {
        hdr.block_size as! u64
    };
    return hdr.frame_or_sample_num * bs;
}

// Scans `[start_off, limit_off)` inside `frames_src` for a CRC-8 + CRC-16 verified FLAC frame sync.
// Returns `(frame_off, frame_header, frame_bytes, found)`.
fn flac_find_sync(
    dec:        FlacDecoder&,
    frames_src: const u8[:],
    start_off:  i64,
    limit_off:  i64,
) -> i64, FlacFrameHeader, i64, bool {
    let flen = frames_src.len;
    let lim = min(limit_off, flen);
    var pos = max(start_off, 0);
    while pos + 6 <= lim {
        if frames_src[pos] == 0xFF && (frames_src[pos + 1] & 0xFC) == 0xF8 {
            let hdr, herr = dec.parse_frame_header(frames_src[pos..]);
            if herr.ok() {
                var matches_info = true;
                if dec.has_stream_info {
                    matches_info = hdr.sample_rate == dec.stream_info.sample_rate
                        && hdr.channels == dec.stream_info.channels
                        && hdr.bits_per_sample == dec.stream_info.bits_per_sample;
                }
                if matches_info {
                    let consumed, berr = dec.decode_frame_body(frames_src[pos..], hdr);
                    if berr.ok() {
                        return pos, hdr, consumed, true;
                    }
                }
            }
        }
        pos += 1;
    }
    return 0, FlacFrameHeader { .. }, 0, false;
}

// Seeks inside `frames_src` (slice starting at `dec.first_frame_off`) to the FLAC frame
// containing `target_frame`, using `SEEKTABLE` when present plus frame-sync bisection fallback.
// Returns `(frame_byte_offset, frame_start_sample, err)`.
//
// Example:
//   let byte_off, start_sample, err = dec.seek_to_frame(flac_bytes[hdr_off..], 44100);
fn seek_to_frame(dec: FlacDecoder&, frames_src: const u8[:], target_frame: u64) -> i64, u64, CodecError {
    guard dec.has_stream_info else { return 0, 0, CodecError.InvalidHeader; }
    let flen = frames_src.len;
    var target = target_frame;
    if dec.stream_info.total_samples > 0 && target > dec.stream_info.total_samples {
        target = dec.stream_info.total_samples;
    }
    if target == 0 {
        return 0, 0, CodecError.None;
    }
    if dec.stream_info.total_samples > 0 && target == dec.stream_info.total_samples {
        return flen, target, CodecError.None;
    }
    guard flen >= 6 else {
        return 0, 0, CodecError.NeedMoreInput;
    }

    var lo:       i64 = 0;
    var hi:       i64 = flen;
    var best_off: i64 = 0;

    // Narrow range via parsed SEEKTABLE entries when available.
    if dec.seektable_len > 0 {
        var sp_lo: i64 = 0;
        var sp_hi: i64 = dec.seektable_len;
        while sp_lo + 1 < sp_hi {
            let sp_mid = sp_lo + ((sp_hi - sp_lo) >> 1);
            if dec.seektable[sp_mid].sample_number <= target {
                sp_lo = sp_mid;
            } else {
                sp_hi = sp_mid;
            }
        }
        let sp = dec.seektable[sp_lo];
        if sp.sample_number <= target && sp.stream_offset <= (flen as u64) {
            let sp_off = sp.stream_offset as! i64;
            let _, herr = dec.parse_frame_header(frames_src[sp_off..]);
            if herr.ok() {
                lo = sp_off;
                best_off = sp_off;
            }
        }
        if sp_lo + 1 < dec.seektable_len {
            let sp_next = dec.seektable[sp_lo + 1];
            if sp_next.stream_offset <= (flen as u64) {
                let next_off = sp_next.stream_offset as! i64;
                if next_off > lo && next_off <= hi {
                    hi = next_off;
                }
            }
        }
    }

    // Bisect frame headers down to a small linear scan window.
    while hi - lo > 8192 {
        let mid = lo + ((hi - lo) >> 1);
        let sync_off, hdr, consumed, ok = flac_find_sync(dec, frames_src, mid, hi);
        if !ok {
            hi = mid;
            continue;
        }
        let fs = flac_frame_start_sample(dec, hdr);
        if fs <= target {
            best_off = sync_off;
            lo = sync_off + consumed;
        } else {
            hi = sync_off;
        }
    }

    // Exact CRC-validated frame walk from `best_off` until frame covers `target`.
    var pos = best_off;
    while pos < flen {
        let hdr, herr = dec.parse_frame_header(frames_src[pos..]);
        if !herr.ok() {
            let next_off, _, _, found = flac_find_sync(dec, frames_src, pos + 1, flen);
            if !found {
                break;
            }
            pos = next_off;
            continue;
        }
        let fs = flac_frame_start_sample(dec, hdr);
        let fend = fs + (hdr.block_size as u64);
        if fend > target {
            return pos, fs, CodecError.None;
        }
        let consumed, berr = dec.decode_frame_body(frames_src[pos..], hdr);
        if !berr.ok() || consumed <= 0 {
            break;
        }
        pos += consumed;
    }

    return flen, target, CodecError.None;
}

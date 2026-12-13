// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose zero-allocation ISO BMFF (MP4 / M4A / fragmented MP4 for HLS)
// audio demuxer, AudioSpecificConfig extractor, and sample-span cursor.
namespace kometa;

import std;

// ISO BMFF box and header sizes.
const MP4_BOX_HEADER_SIZE:          i64 = 8;
const MP4_LARGE_BOX_HEADER_SIZE:    i64 = 16;
const MP4_UUID_EXT_SIZE:            i64 = 16;
const MP4_FULLBOX_HEADER_SIZE:      i64 = 4;
const MP4_MAX_ASC_BYTES:            i64 = 64;
const MP4_MAX_OPUS_HEAD_BYTES:      i64 = 64;
const MP4_MAX_ALAC_COOKIE_BYTES:    i64 = 64;
const MP4_MAX_AC3_CFG_BYTES:        i64 = 64;
const MP4_COMPACT_MOOV_DEFAULT_CAP: i64 = 524288;
const MP4_MAX_TREX_ENTRIES:         i64 = 8;
const MP4_MAX_I64_U64:              u64 = 9_223_372_036_854_775_807;
const MP4_MAX_U64:                  u64 = 0xFFFF_FFFF_FFFF_FFFF;
const MP4_USEC_PER_SEC:             u64 = 1_000_000;

// FourCC box type constants (big-endian u32).
const MP4_BOX_FTYP:         u32 = 0x66747970; // "ftyp"
const MP4_BOX_STYP:         u32 = 0x73747970; // "styp"
const MP4_BOX_MOOV:         u32 = 0x6D6F6F76; // "moov"
const MP4_BOX_MVHD:         u32 = 0x6D766864; // "mvhd"
const MP4_BOX_TRAK:         u32 = 0x7472616B; // "trak"
const MP4_BOX_TKHD:         u32 = 0x746B6864; // "tkhd"
const MP4_BOX_MDIA:         u32 = 0x6D646961; // "mdia"
const MP4_BOX_MDHD:         u32 = 0x6D646864; // "mdhd"
const MP4_BOX_HDLR:         u32 = 0x68646C72; // "hdlr"
const MP4_BOX_MINF:         u32 = 0x6D696E66; // "minf"
const MP4_BOX_STBL:         u32 = 0x7374626C; // "stbl"
const MP4_BOX_STSD:         u32 = 0x73747364; // "stsd"
const MP4_BOX_MP4A:         u32 = 0x6D703461; // "mp4a"
const MP4_BOX_OPUS:         u32 = 0x4F707573; // "Opus"
const MP4_BOX_DOPS:         u32 = 0x644F7073; // "dOps"
const MP4_BOX_FLAC:         u32 = 0x664C6143; // "fLaC"
const MP4_BOX_DFLA:         u32 = 0x64664C61; // "dfLa"
const MP4_BOX_DOT_MP3:      u32 = 0x2E6D7033; // ".mp3"
const MP4_BOX_ALAC:         u32 = 0x616C6163; // "alac"
const MP4_BOX_AC3:          u32 = 0x61632D33; // "ac-3"
const MP4_BOX_DAC3:         u32 = 0x64616333; // "dac3"
const MP4_BOX_EC3:          u32 = 0x65632D33; // "ec-3"
const MP4_BOX_DEC3:         u32 = 0x64656333; // "dec3"
const MP4_BOX_LPCM:         u32 = 0x6C70636D; // "lpcm"
const MP4_BOX_IPCM:         u32 = 0x6970636D; // "ipcm"
const MP4_BOX_PCMC:         u32 = 0x70636D43; // "pcmC"
const MP4_BOX_SOWT:         u32 = 0x736F7774; // "sowt"
const MP4_BOX_TWOS:         u32 = 0x74776F73; // "twos"
const MP4_BOX_FL32:         u32 = 0x666C3332; // "fl32"
const MP4_BOX_FL64:         u32 = 0x666C3634; // "fl64"
const MP4_BOX_RAW:          u32 = 0x72617720; // "raw "
const MP4_BOX_IN24:         u32 = 0x696E3234; // "in24"
const MP4_BOX_IN32:         u32 = 0x696E3332; // "in32"
const MP4_BOX_ULAW:         u32 = 0x756C6177; // "ulaw"
const MP4_BOX_ALAW:         u32 = 0x616C6177; // "alaw"
const MP4_BOX_IMA4:         u32 = 0x696D6134; // "ima4"
const MP4_BOX_MS_ADPCM:     u32 = 0x6D730002; // "ms\x00\x02"
const MP4_BOX_MS_IMA_ADPCM: u32 = 0x6D730011; // "ms\x00\x11"
const MP4_BOX_ENDA:         u32 = 0x656E6461; // "enda"
const MP4_BOX_FRMA:         u32 = 0x66726D61; // "frma"
const MP4_BOX_ENCA:         u32 = 0x656E6361; // "enca"
const MP4_BOX_DRMS:         u32 = 0x64726D73; // "drms"
const MP4_BOX_SINF:         u32 = 0x73696E66; // "sinf"
const MP4_BOX_SCHM:         u32 = 0x7363686D; // "schm"
const MP4_BOX_BTRT:         u32 = 0x62747274; // "btrt"
const MP4_BOX_WAVE:         u32 = 0x77617665; // "wave"
const MP4_BOX_ESDS:         u32 = 0x65736473; // "esds"
const MP4_BOX_SMHD:         u32 = 0x736D6864; // "smhd"
const MP4_BOX_DINF:         u32 = 0x64696E66; // "dinf"
const MP4_BOX_EDTS:         u32 = 0x65647473; // "edts"
const MP4_BOX_STTS:         u32 = 0x73747473; // "stts"
const MP4_BOX_STSC:         u32 = 0x73747363; // "stsc"
const MP4_BOX_STSZ:         u32 = 0x7374737A; // "stsz"
const MP4_BOX_STZ2:         u32 = 0x73747A32; // "stz2"
const MP4_BOX_STCO:         u32 = 0x7374636F; // "stco"
const MP4_BOX_CO64:         u32 = 0x636F3634; // "co64"
const MP4_BOX_MVEX:         u32 = 0x6D766578; // "mvex"
const MP4_BOX_TREX:         u32 = 0x74726578; // "trex"
const MP4_BOX_MOOF:         u32 = 0x6D6F6F66; // "moof"
const MP4_BOX_MFHD:         u32 = 0x6D666864; // "mfhd"
const MP4_BOX_TRAF:         u32 = 0x74726166; // "traf"
const MP4_BOX_TFHD:         u32 = 0x74666864; // "tfhd"
const MP4_BOX_TFDT:         u32 = 0x74666474; // "tfdt"
const MP4_BOX_TRUN:         u32 = 0x7472756E; // "trun"
const MP4_BOX_MDAT:         u32 = 0x6D646174; // "mdat"
const MP4_BOX_FREE:         u32 = 0x66726565; // "free"
const MP4_BOX_SKIP:         u32 = 0x736B6970; // "skip"
const MP4_BOX_UDTA:         u32 = 0x75647461; // "udta"
const MP4_BOX_META:         u32 = 0x6D657461; // "meta"
const MP4_BOX_ILST:         u32 = 0x696C7374; // "ilst"
const MP4_BOX_COVR:         u32 = 0x636F7672; // "covr"
const MP4_BOX_SIDX:         u32 = 0x73696478; // "sidx"
const MP4_BOX_UUID:         u32 = 0x75756964; // "uuid"

// Handler and common major/compatible brand constants.
const MP4_HANDLER_SOUN: u32 = 0x736F756E; // "soun"
const MP4_BRAND_ISOM:   u32 = 0x69736F6D; // "isom"
const MP4_BRAND_ISO2:   u32 = 0x69736F32; // "iso2"
const MP4_BRAND_ISO5:   u32 = 0x69736F35; // "iso5"
const MP4_BRAND_ISO6:   u32 = 0x69736F36; // "iso6"
const MP4_BRAND_MP41:   u32 = 0x6D703431; // "mp41"
const MP4_BRAND_MP42:   u32 = 0x6D703432; // "mp42"
const MP4_BRAND_M4A:    u32 = 0x4D344120; // "M4A "
const MP4_BRAND_M4B:    u32 = 0x4D344220; // "M4B "
const MP4_BRAND_QT:     u32 = 0x71742020; // "qt  "
const MP4_BRAND_DASH:   u32 = 0x64617368; // "dash"
const MP4_BRAND_MSDH:   u32 = 0x6D736468; // "msdh"
const MP4_BRAND_CMFC:   u32 = 0x636D6663; // "cmfc"

// `esds` descriptor tags and MPEG objectTypeIndication values.
const MP4_ESDS_TAG_ES_DESCR:     u8 = 0x03;
const MP4_ESDS_TAG_DECODER_CFG:  u8 = 0x04;
const MP4_ESDS_TAG_DEC_SPEC_INF: u8 = 0x05;

const MP4_ESDS_FLAG_STREAM_DEP: u8 = 0x80;
const MP4_ESDS_FLAG_URL:        u8 = 0x40;
const MP4_ESDS_FLAG_OCR:        u8 = 0x20;

const MP4_OTI_MPEG4_AUDIO:    u8 = 0x40;
const MP4_OTI_MPEG2_AAC_MAIN: u8 = 0x66;
const MP4_OTI_MPEG2_AAC_LC:   u8 = 0x67;
const MP4_OTI_MPEG2_AAC_SSR:  u8 = 0x68;
const MP4_OTI_MPEG2_AUDIO:    u8 = 0x69;
const MP4_OTI_MPEG1_AUDIO:    u8 = 0x6B;

// `tfhd` flags (ISO/IEC 14496-12 Section 8.8.7).
const MP4_TFHD_BASE_DATA_OFFSET:     u32 = 0x000001;
const MP4_TFHD_SAMPLE_DESC_INDEX:    u32 = 0x000002;
const MP4_TFHD_DEFAULT_DURATION:     u32 = 0x000008;
const MP4_TFHD_DEFAULT_SIZE:         u32 = 0x000010;
const MP4_TFHD_DEFAULT_FLAGS:        u32 = 0x000020;
const MP4_TFHD_DURATION_IS_EMPTY:    u32 = 0x010000;
const MP4_TFHD_DEFAULT_BASE_IS_MOOF: u32 = 0x020000;

// `trun` flags (ISO/IEC 14496-12 Section 8.8.8).
const MP4_TRUN_DATA_OFFSET:        u32 = 0x000001;
const MP4_TRUN_FIRST_SAMPLE_FLAGS: u32 = 0x000004;
const MP4_TRUN_SAMPLE_DURATION:    u32 = 0x000100;
const MP4_TRUN_SAMPLE_SIZE:        u32 = 0x000200;
const MP4_TRUN_SAMPLE_FLAGS:       u32 = 0x000400;
const MP4_TRUN_SAMPLE_CTO:         u32 = 0x000800;

// AudioSampleEntry fixed payload sizes by version.
const MP4_AUDIO_ENTRY_V0_LEN: i64 = 28;
const MP4_AUDIO_ENTRY_V1_LEN: i64 = 44;
const MP4_AUDIO_ENTRY_V2_LEN: i64 = 64;

// ISO/IEC 14496-3 sampling frequency index table (entries 0..12 valid).
const MP4_ASC_SAMPLE_RATES: u32[16] = [
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
    16000, 12000, 11025, 8000, 7350, 0, 0, 0,
];

// ISO/IEC 14496-3 channel configuration lookup (0 = PCE-defined, 7 = 7.1 -> 8 ch).
const MP4_ASC_CHANNEL_COUNTS: u8[8] = [0, 1, 2, 3, 4, 5, 6, 8];

// ETSI TS 102 366 AC-3 / E-AC-3 parameter tables.
const MP4_AC3_SAMPLE_RATES: u32[4] = [48000, 44100, 32000, 0];
const MP4_AC3_CHANNELS:     u8[8]  = [2, 1, 2, 3, 3, 4, 4, 5];
const MP4_AC3_BITRATES_KBPS: u16[19] = [
    32, 40, 48, 56, 64, 80, 96, 112, 128, 160,
    192, 224, 256, 320, 384, 448, 512, 576, 640,
];

// `lpcm` AudioSampleEntry v2 formatSpecificFlags bits (ISO/IEC 14496-12 / QuickTime).
const MP4_LPCM_FLAG_FLOAT:   u32 = 0x01;
const MP4_LPCM_FLAG_BIG_END: u32 = 0x02;
const MP4_LPCM_FLAG_SIGNED:  u32 = 0x04;

// Byte span `[start, end)` inside the source MP4 buffer.
struct Mp4Span {
    start: i64 = 0,
    end:   i64 = 0,
}

// Outcome status for MP4 box, container, and sample cursor operations.
enum Mp4Status {
    Ok,
    End,
    NeedMore,
    Invalid,
}

// Parsed ISO BMFF box header and payload bounds.
struct Mp4Box {
    box_type:      u32  = 0,
    offset:        i64  = 0,
    payload_start: i64  = 0,
    end:           i64  = 0,
    is_large:      bool = false,
    has_uuid:      bool = false,
}

// `ftyp` or `styp` box metadata and compatible-brands range.
struct Mp4FtypInfo {
    major_brand:   u32  = 0,
    minor_version: u32  = 0,
    brands_start:  i64  = 0,
    brands_end:    i64  = 0,
    is_segment:    bool = false,
    valid:         bool = false,
}

// Identified audio codec carried by an ISO BMFF sound track.
enum Mp4AudioCodec {
    Unknown,
    Aac,
    Opus,
    Flac,
    Mp3,
    Alac,
    Ac3,
    Eac3,
    Pcm,
    Adpcm,
}

// Sub-format encoding for ISO BMFF / QuickTime ADPCM audio sample entries.
enum Mp4AdpcmEncoding {
    Unknown,
    ImaQt,
    MsAdpcm,
    ImaWav,
}

// Explicit rejection / failure reason for unplayable or oversized MP4 containers.
enum Mp4RejectReason {
    None,
    DrmProtected,
    UnsupportedCodec,
    InvalidContainer,
    MoovTooLarge,
}

// Normalized sample encoding for ISO BMFF / QuickTime PCM sound sample entries.
enum Mp4PcmEncoding {
    Unknown,
    Lpcm,
    Ipcm,
    Sowt,
    Twos,
    Fl32,
    Fl64,
    RawU8,
    In24,
    In32,
    Ulaw,
    Alaw,
}

// Location outcome produced by `mp4_probe_moov_location` for progressive / Range streaming.
enum Mp4MoovLocation {
    Unknown,
    Found,
    AfterMdat,
    MoovTruncated,
    NeedMore,
    Invalid,
}

// `moov` / `mdat` layout probe result guiding Range requests when `mdat` precedes `moov`.
struct Mp4MoovProbe {
    location:           Mp4MoovLocation = Mp4MoovLocation.Unknown,
    moov_offset:        i64             = -1,
    moov_size:          i64             = 0,
    mdat_offset:        i64             = -1,
    mdat_size:          i64             = 0,
    hint_offset:        i64             = 0,
    hint_size:          i64             = 0,
    mdat_precedes_moov: bool            = false,
}

// Streaming compaction state machine for `Mp4MoovCompactor`.
enum Mp4CompactorState {
    ReadHeader,
    CopyLeaf,
    SkipBytes,
    Done,
    Failed,
}

// Open container frame on `Mp4MoovCompactor`'s fixed-depth ISO BMFF stack.
struct Mp4CompactFrame {
    box_type:  u32 = 0,
    src_end:   i64 = 0,
    out_start: i64 = 0,
}

// Streaming zero-allocation `moov` compactor preserving `mvhd`, `mvex`, and `"soun"`
// audio track sample tables while skipping `udta`/`meta`/`ilst`/`covr` artwork,
// `free`/`skip` padding, `edts`/`ctts`/`stss`, and non-audio tracks.
struct Mp4MoovCompactor {
    state:             Mp4CompactorState  = Mp4CompactorState.ReadHeader,
    reject_reason:     Mp4RejectReason    = Mp4RejectReason.None,
    stream_pos:        i64                = 0,
    out_cap:           i64                = MP4_COMPACT_MOOV_DEFAULT_CAP,
    depth:             i64                = 0,
    frames:            Mp4CompactFrame[8] = [Mp4CompactFrame { .. }; 8],
    hdr_buf:           u8[16]             = [0; 16],
    hdr_len:           i64                = 0,
    hdr_need:          i64                = MP4_BOX_HEADER_SIZE,
    pending_box_start: i64                = 0,
    pending_box_type:  u32                = 0,
    rem_bytes:         i64                = 0,
    leaf_out_start:    i64                = 0,
    leaf_hdr_len:      i64                = 0,
    trak_active:       bool               = false,
    trak_out_start:    i64                = 0,
    trak_src_end:      i64                = 0,
    trak_saw_soun:     bool               = false,
}

// Parsed MPEG-4 AudioSpecificConfig plus raw `DecoderSpecificInfo` bytes.
struct Mp4AudioSpecificConfig {
    object_type:         u8       = 0,
    sampling_freq_index: u8       = 0,
    sample_rate:         u32      = 0,
    channel_config:      u8       = 0,
    channels:            u8       = 0,
    frame_length_flag:   u8       = 0,
    raw_bytes:           u8[..64] = [],
    valid:               bool     = false,
}

// Parsed ISO BMFF `dOps` box plus synthesized RFC 7845 `OpusHead` bytes.
struct Mp4OpusConfig {
    version:           u8       = 0,
    channels:          u8       = 0,
    pre_skip:          u16      = 0,
    input_sample_rate: u32      = 0,
    output_gain_q8:    i16      = 0,
    mapping_family:    u8       = 0,
    stream_count:      u8       = 0,
    coupled_count:     u8       = 0,
    opus_head_bytes:   u8[..64] = [],
    valid:             bool     = false,
}

// Parsed ISO BMFF `dfLa` box exposing the 34-byte FLAC `STREAMINFO` span.
struct Mp4FlacConfig {
    min_block_size:  u16     = 0,
    max_block_size:  u16     = 0,
    sample_rate:     u32     = 0,
    channels:        u8      = 0,
    bits_per_sample: u8      = 0,
    total_samples:   u64     = 0,
    streaminfo_span: Mp4Span = Mp4Span { .. },
    valid:           bool    = false,
}

// Parsed Apple Lossless `alac` cookie (24-byte `ALACSpecificConfig`) and parameters.
struct Mp4AlacConfig {
    magic_cookie:       u8[..64] = [],
    frame_length:       u32      = 0,
    compatible_version: u8       = 0,
    bit_depth:          u8       = 0,
    pb:                 u8       = 0,
    mb:                 u8       = 0,
    kb:                 u8       = 0,
    channels:           u8       = 0,
    max_run:            u16      = 0,
    max_frame_bytes:    u32      = 0,
    avg_bitrate:        u32      = 0,
    sample_rate:        u32      = 0,
    valid:              bool     = false,
}

// Parsed Dolby `dac3` / `dec3` box metadata and raw config payload bytes.
struct Mp4Ac3Config {
    raw_bytes:      u8[..64] = [],
    is_eac3:        bool     = false,
    sample_rate:    u32      = 0,
    channels:       u8       = 0,
    bsid:           u8       = 0,
    bsmod:          u8       = 0,
    acmod:          u8       = 0,
    lfe_on:         bool     = false,
    data_rate_kbps: u16      = 0,
    num_ind_sub:    u8       = 0,
    valid:          bool     = false,
}

// Parsed PCM sample description metadata (`lpcm`/`ipcm`/`sowt`/`twos`/`fl32`/`fl64`/`raw `/`in24`/`in32`/`ulaw`/`alaw`).
struct Mp4PcmConfig {
    encoding:        Mp4PcmEncoding = Mp4PcmEncoding.Unknown,
    bits_per_sample: u8             = 0,
    channels:        u8             = 0,
    sample_rate:     u32            = 0,
    is_big_endian:   bool           = false,
    is_float:        bool           = false,
    is_signed:       bool           = false,
    valid:           bool           = false,
}

// Parsed QuickTime / ISO BMFF ADPCM metadata (`ima4`, `"ms\x00\x02"`, `"ms\x00\x11"`).
struct Mp4AdpcmConfig {
    encoding:          Mp4AdpcmEncoding = Mp4AdpcmEncoding.Unknown,
    sample_rate:       u32              = 0,
    channels:          u8               = 0,
    block_align:       u16              = 0,
    samples_per_block: u16              = 0,
    extra_data:        u8[..128]        = [],
    valid:             bool             = false,
}

// Audio track metadata, codec configs (`asc`/`dops`/`flac`/`alac`/`ac3`/`pcm`/`adpcm`), `stbl` spans, and optional `mvex/trex` defaults.
struct Mp4AudioTrack {
    track_id:               u32                    = 0,
    timescale:              u32                    = 0,
    duration:               u64                    = 0,
    codec:                  Mp4AudioCodec          = Mp4AudioCodec.Unknown,
    sample_entry_type:      u32                    = 0,
    object_type_indication: u8                     = 0,
    channels:               u8                     = 0,
    sample_rate:            u32                    = 0,
    avg_bitrate:            u32                    = 0,
    max_bitrate:            u32                    = 0,
    asc:                    Mp4AudioSpecificConfig = Mp4AudioSpecificConfig { .. },
    dops:                   Mp4OpusConfig          = Mp4OpusConfig { .. },
    flac:                   Mp4FlacConfig          = Mp4FlacConfig { .. },
    alac:                   Mp4AlacConfig          = Mp4AlacConfig { .. },
    ac3:                    Mp4Ac3Config           = Mp4Ac3Config { .. },
    pcm:                    Mp4PcmConfig           = Mp4PcmConfig { .. },
    adpcm:                  Mp4AdpcmConfig         = Mp4AdpcmConfig { .. },
    stts_entries:           Mp4Span                = Mp4Span { .. },
    stts_count:             u32                    = 0,
    stsc_entries:           Mp4Span                = Mp4Span { .. },
    stsc_count:             u32                    = 0,
    stsz_entries:           Mp4Span                = Mp4Span { .. },
    stsz_constant_size:     u32                    = 0,
    stsz_sample_count:      u32                    = 0,
    stsz_field_size:        u8                     = 32,
    stco_entries:           Mp4Span                = Mp4Span { .. },
    stco_count:             u32                    = 0,
    stco_is_64:             bool                   = false,
    trex_default_desc_idx:  u32                    = 1,
    trex_default_duration:  u32                    = 0,
    trex_default_size:      u32                    = 0,
    trex_default_flags:     u32                    = 0,
    has_trex:               bool                   = false,
    is_fragmented:          bool                   = false,
    is_encrypted:           bool                   = false,
    found:                  bool                   = false,
}

// Top-level summary produced by `mp4_parse`.
struct Mp4ContainerInfo {
    ftyp:            Mp4FtypInfo     = Mp4FtypInfo { .. },
    movie_timescale: u32             = 0,
    movie_duration:  u64             = 0,
    audio:           Mp4AudioTrack   = Mp4AudioTrack { .. },
    has_moov:        bool            = false,
    has_moof:        bool            = false,
    has_mdat:        bool            = false,
    mdat_span:       Mp4Span         = Mp4Span { .. },
    moov_end:        i64             = 0,
    reject_reason:   Mp4RejectReason = Mp4RejectReason.None,
}

// Single demuxed audio sample span and timing metadata.
struct Mp4Sample {
    data:       Mp4Span = Mp4Span { .. },
    dts:        u64     = 0,
    duration:   u32     = 0,
    pts_offset: i32     = 0,
    sample_idx: u32     = 0,
    desc_index: u32     = 1,
    flags:      u32     = 0,
}

// Cursor iteration mode across `stbl` tables or `moof`/`traf`/`trun` fragments.
enum Mp4CursorKind {
    None,
    Table,
    Fragment,
}

// Zero-allocation cursor yielding `Mp4Sample` spans in `src`.
struct Mp4SampleCursor {
    kind:             Mp4CursorKind = Mp4CursorKind.None,
    done:             bool          = false,
    track_id:         u32           = 0,
    timescale:        u32           = 0,
    sample_idx:       u32           = 0,
    dts:              u64           = 0,
    stts_entries:     Mp4Span       = Mp4Span { .. },
    stts_count:       u32           = 0,
    stts_idx:         u32           = 0,
    stts_rem:         u32           = 0,
    stts_delta:       u32           = 0,
    stsc_entries:     Mp4Span       = Mp4Span { .. },
    stsc_count:       u32           = 0,
    stsc_idx:         u32           = 0,
    stsc_chunk_rem:   u32           = 0,
    stsc_next_chunk:  u32           = 0,
    stsc_samples_pc:  u32           = 0,
    stsc_desc_idx:    u32           = 1,
    stsz_entries:     Mp4Span       = Mp4Span { .. },
    stsz_const_size:  u32           = 0,
    stsz_count:       u32           = 0,
    stsz_field_size:  u8            = 32,
    stco_entries:     Mp4Span       = Mp4Span { .. },
    stco_count:       u32           = 0,
    stco_is_64:       bool          = false,
    chunk_idx:        u32           = 0,
    cur_byte_offset:  i64           = 0,
    qt_pkt_samples:   u32           = 0,
    qt_pkt_bytes:     i64           = 0,
    moof_scan_pos:    i64           = 0,
    cur_moof_start:   i64           = 0,
    cur_moof_end:     i64           = 0,
    traf_scan_pos:    i64           = 0,
    cur_traf_end:     i64           = 0,
    trun_scan_pos:    i64           = 0,
    in_moof:          bool          = false,
    in_traf:          bool          = false,
    in_trun:          bool          = false,
    base_data_offset: i64           = 0,
    data_cursor_off:  i64           = 0,
    trex_def_desc:    u32           = 1,
    trex_def_dur:     u32           = 0,
    trex_def_size:    u32           = 0,
    trex_def_flags:   u32           = 0,
    tfhd_desc_idx:    u32           = 1,
    tfhd_def_dur:     u32           = 0,
    tfhd_def_size:    u32           = 0,
    tfhd_def_flags:   u32           = 0,
    trun_entries:     Mp4Span       = Mp4Span { .. },
    trun_flags:       u32           = 0,
    trun_version:     u8            = 0,
    trun_first_flags: u32           = 0,
    trun_idx:         u32           = 0,
    trun_count:       u32           = 0,
    trun_stride:      i64           = 0,
}

// Internal `mvex/trex` default record.
struct Mp4Trex {
    track_id:         u32 = 0,
    default_desc_idx: u32 = 1,
    default_duration: u32 = 0,
    default_size:     u32 = 0,
    default_flags:    u32 = 0,
}

// Internal `traf/tfhd` parsed header.
struct Mp4Tfhd {
    track_id:         u32  = 0,
    flags:            u32  = 0,
    base_data_offset: i64  = 0,
    has_base_offset:  bool = false,
    desc_idx:         u32  = 1,
    has_desc_idx:     bool = false,
    default_duration: u32  = 0,
    has_def_dur:      bool = false,
    default_size:     u32  = 0,
    has_def_size:     bool = false,
    default_flags:    u32  = 0,
    has_def_flags:    bool = false,
}

// Returns true when `st` is `Mp4Status.Ok`.
inline fn ok(st: Mp4Status) -> bool {
    return st == Mp4Status.Ok;
}

// Returns true when `reason` is `Mp4RejectReason.None`.
inline fn ok(reason: Mp4RejectReason) -> bool {
    return reason == Mp4RejectReason.None;
}

// Clamps `sp` to `src` bounds and returns the zero-copy byte slice.
checkfree inline fn slice(sp: Mp4Span, src: const u8[:]) -> const u8[:] {
    let n = src.len;
    let lo = clamp(sp.start, 0, n);
    let hi = clamp(sp.end, lo, n);
    guard lo >= 0 && lo <= hi && hi <= n else {
        return src[0..0];
    }
    return src[lo..hi];
}

// Returns the byte length of `sp`.
inline fn len(sp: Mp4Span) -> i64 {
    if sp.end <= sp.start {
        return 0;
    }
    return sp.end - sp.start;
}

// Returns the payload byte span of `box`.
inline fn payload_span(box: Mp4Box) -> Mp4Span {
    return Mp4Span { start: box.payload_start, end: box.end };
}

// Returns a zero-copy slice of `box`'s payload inside `src`.
inline fn payload(box: Mp4Box, src: const u8[:]) -> const u8[:] {
    return box.payload_span().slice(src);
}

// Returns a zero-copy slice of the raw `AudioSpecificConfig` bytes.
fn bytes(asc: const Mp4AudioSpecificConfig&) -> const u8[:] {
    return asc.raw_bytes[..];
}

// Returns a zero-copy slice of the synthesized RFC 7845 `OpusHead` bytes from `dOps`.
fn bytes(dops: const Mp4OpusConfig&) -> const u8[:] {
    return dops.opus_head_bytes[..];
}

// Returns a zero-copy slice of the 24-byte `ALACSpecificConfig` cookie.
fn bytes(alac: const Mp4AlacConfig&) -> const u8[:] {
    return alac.magic_cookie[..];
}

// Returns a zero-copy slice of the raw `dac3`/`dec3` box payload bytes.
fn bytes(ac3: const Mp4Ac3Config&) -> const u8[:] {
    return ac3.raw_bytes[..];
}

// Returns a zero-copy slice of the track's raw `AudioSpecificConfig` bytes.
fn asc_bytes(track: const Mp4AudioTrack&) -> const u8[:] {
    return track.asc.raw_bytes[..];
}

// Returns a zero-copy slice of the synthesized RFC 7845 `OpusHead` bytes (`empty` if not Opus).
fn opus_head_bytes(track: const Mp4AudioTrack&) -> const u8[:] {
    return track.dops.opus_head_bytes[..];
}

// Returns a zero-copy slice of the 24-byte `ALACSpecificConfig` cookie (`empty` if not ALAC).
fn alac_magic_cookie(track: const Mp4AudioTrack&) -> const u8[:] {
    return track.alac.magic_cookie[..];
}

// Returns a zero-copy slice of the raw `dac3`/`dec3` payload bytes (`empty` if not AC-3/E-AC-3).
fn ac3_config_bytes(track: const Mp4AudioTrack&) -> const u8[:] {
    return track.ac3.raw_bytes[..];
}

// Returns a zero-copy slice of the 34-byte FLAC `STREAMINFO` inside `src` (`empty` if not FLAC).
fn flac_streaminfo(track: const Mp4AudioTrack&, src: const u8[:]) -> const u8[:] {
    return track.flac.streaminfo_span.slice(src);
}

// Returns true when `track` is a clear `mp4a` AAC track with a valid `AudioSpecificConfig`.
fn is_aac(track: const Mp4AudioTrack&) -> bool {
    guard track.found && !track.is_encrypted && track.sample_entry_type == MP4_BOX_MP4A && track.asc.valid else {
        return false;
    }
    let oti = track.object_type_indication;
    return oti == MP4_OTI_MPEG4_AUDIO
        || oti == MP4_OTI_MPEG2_AAC_MAIN
        || oti == MP4_OTI_MPEG2_AAC_LC
        || oti == MP4_OTI_MPEG2_AAC_SSR;
}

// Returns true when `track` is a clear Apple Lossless (`alac`) track with a valid cookie.
fn is_alac(track: const Mp4AudioTrack&) -> bool {
    return track.found && !track.is_encrypted && track.codec == Mp4AudioCodec.Alac && track.alac.valid;
}

// Returns true when `track` is a clear Dolby Digital (`ac-3`) track.
fn is_ac3(track: const Mp4AudioTrack&) -> bool {
    return track.found && !track.is_encrypted && track.codec == Mp4AudioCodec.Ac3 && track.ac3.valid;
}

// Returns true when `track` is a clear Dolby Digital Plus (`ec-3`) track.
fn is_eac3(track: const Mp4AudioTrack&) -> bool {
    return track.found && !track.is_encrypted && track.codec == Mp4AudioCodec.Eac3 && track.ac3.valid;
}

// Returns true when `track` is a clear uncompressed/G.711 PCM track.
fn is_pcm(track: const Mp4AudioTrack&) -> bool {
    return track.found && !track.is_encrypted && track.codec == Mp4AudioCodec.Pcm && track.pcm.valid;
}

// Returns true when `track` is a clear QuickTime/MS ADPCM track (`ima4`, `ms\x00\x02`, `ms\x00\x11`).
fn is_adpcm(track: const Mp4AudioTrack&) -> bool {
    return track.found && !track.is_encrypted && track.codec == Mp4AudioCodec.Adpcm && track.adpcm.valid;
}

// Returns the raw WAVEFORMATEX extra codec bytes stored inside a QuickTime MS-ADPCM/IMA-ADPCM atom.
inline fn extra_bytes(cfg: const Mp4AdpcmConfig&) -> const u8[:] {
    return cfg.extra_data[..];
}

// Returns a zero-copy slice of `sample`'s encoded audio payload inside `src`.
inline fn slice(sample: Mp4Sample, src: const u8[:]) -> const u8[:] {
    return sample.data.slice(src);
}

// Converts `sample.dts` into microseconds using `timescale`.
inline fn time_us(sample: Mp4Sample, timescale: u32) -> u64 {
    guard timescale > 0 else {
        return 0;
    }
    let ts: u64 = timescale;
    let q = sample.dts / ts;
    let r = sample.dts % ts;
    return q * MP4_USEC_PER_SEC + (r * MP4_USEC_PER_SEC) / ts;
}

// Converts a 4-byte ASCII tag into a big-endian FourCC `u32`, or `0` if `tag.len != 4`.
checkfree fn mp4_fourcc(tag: const u8[:]) -> u32 {
    guard tag.len == 4 else {
        return 0;
    }
    let b0: u32 = tag[0];
    let b1: u32 = tag[1];
    let b2: u32 = tag[2];
    let b3: u32 = tag[3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

checkfree fn mp4_read_le_u16(buf: const u8[:], off: i64) -> u16 {
    guard off >= 0 && off <= buf.len - 2 else {
        return 0;
    }
    let b0: u16 = buf[off];
    let b1: u16 = buf[off + 1];
    return b0 | (b1 << 8);
}

checkfree fn mp4_read_le_u32(buf: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= buf.len - 4 else {
        return 0;
    }
    let b0: u32 = buf[off];
    let b1: u32 = buf[off + 1];
    let b2: u32 = buf[off + 2];
    let b3: u32 = buf[off + 3];
    return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
}

checkfree fn mp4_read_be_u16(buf: const u8[:], off: i64) -> u16 {
    guard off >= 0 && off <= buf.len - 2 else {
        return 0;
    }
    let b0: u16 = buf[off];
    let b1: u16 = buf[off + 1];
    return (b0 << 8) | b1;
}

checkfree fn mp4_read_be_u32(buf: const u8[:], off: i64) -> u32 {
    guard off >= 0 && off <= buf.len - 4 else {
        return 0;
    }
    let b0: u32 = buf[off];
    let b1: u32 = buf[off + 1];
    let b2: u32 = buf[off + 2];
    let b3: u32 = buf[off + 3];
    return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3;
}

checkfree fn mp4_read_be_i32(buf: const u8[:], off: i64) -> i32 {
    let raw = mp4_read_be_u32(buf, off);
    return raw as! i32;
}

checkfree fn mp4_read_be_u64(buf: const u8[:], off: i64) -> u64 {
    guard off >= 0 && off <= buf.len - 8 else {
        return 0;
    }
    let b0: u64 = buf[off];
    let b1: u64 = buf[off + 1];
    let b2: u64 = buf[off + 2];
    let b3: u64 = buf[off + 3];
    let b4: u64 = buf[off + 4];
    let b5: u64 = buf[off + 5];
    let b6: u64 = buf[off + 6];
    let b7: u64 = buf[off + 7];
    return (b0 << 56)
        | (b1 << 48)
        | (b2 << 40)
        | (b3 << 32)
        | (b4 << 24)
        | (b5 << 16)
        | (b6 << 8)
        | b7;
}

// Decodes a positive integer IEEE 754 `f64` from big-endian bytes without `libm`.
fn mp4_decode_f64_u32(buf: const u8[:], off: i64) -> u32 {
    let bits = mp4_read_be_u64(buf, off);
    let sign = bits >> 63;
    let exp_raw: i64 = ((bits >> 52) & 0x7FF) as! i64;
    let exp = exp_raw - 1023;
    guard sign == 0 && exp >= 0 && exp <= 31 else {
        return 0;
    }
    let mant:  u64 = (1 << 52) | (bits & 0x000F_FFFF_FFFF_FFFF);
    let shift: u64 = (52 - exp) as! u64;
    return (mant >> shift) as! u32;
}

fn mp4_peek_box_header(
    buf:           const u8[:],
    pos:           i64,
    container_end: i64,
    is_top_level:  bool,
) -> Mp4Box, i64, bool, Mp4Status {
    let trunc_st = if is_top_level { Mp4Status.NeedMore } else { Mp4Status.Invalid };
    guard pos >= 0 && container_end >= pos && container_end <= buf.len else {
        return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
    }
    if pos == container_end {
        return Mp4Box { .. }, 0, false, Mp4Status.End;
    }
    let avail = container_end - pos;
    guard avail >= MP4_BOX_HEADER_SIZE else {
        return Mp4Box { .. }, 0, false, trunc_st;
    }

    let size32 = mp4_read_be_u32(buf, pos);
    let box_type = mp4_read_be_u32(buf, pos + 4);
    guard box_type != 0 else {
        return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
    }

    var header_size = MP4_BOX_HEADER_SIZE;
    var box_size: i64 = 0;
    var is_large = false;
    var is_eof_sized = false;

    if size32 == 1 {
        is_large = true;
        header_size = MP4_LARGE_BOX_HEADER_SIZE;
        guard avail >= MP4_LARGE_BOX_HEADER_SIZE else {
            return Mp4Box { .. }, 0, false, trunc_st;
        }
        let large = mp4_read_be_u64(buf, pos + MP4_BOX_HEADER_SIZE);
        guard large >= (MP4_LARGE_BOX_HEADER_SIZE as! u64) && large <= MP4_MAX_I64_U64 else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        box_size = large as! i64;
    } else if size32 == 0 {
        guard is_top_level else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        is_eof_sized = true;
        box_size = avail;
    } else {
        let s64: i64 = size32;
        guard s64 >= MP4_BOX_HEADER_SIZE else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        box_size = s64;
    }

    var has_uuid = false;
    if box_type == MP4_BOX_UUID {
        has_uuid = true;
        guard box_size >= header_size + MP4_UUID_EXT_SIZE else {
            return Mp4Box { .. }, 0, false, Mp4Status.Invalid;
        }
        header_size += MP4_UUID_EXT_SIZE;
    }

    let clamped_end = if box_size <= avail { pos + box_size } else { container_end };
    return Mp4Box {
        box_type:      box_type,
        offset:        pos,
        payload_start: pos + header_size,
        end:           clamped_end,
        is_large:      is_large,
        has_uuid:      has_uuid,
    }, box_size, is_eof_sized, Mp4Status.Ok;
}

// Parses a single ISO BMFF box header at `pos`, bounded by `container_end`.
// When `is_top_level` is true, truncated boxes return `NeedMore` and `size == 0`
// extends to `container_end`; inside bounded parent boxes, truncation or
// overflow returns `Invalid`.
//
// Example:
//   let box, st = kometa::mp4_next_box(buf, 0, buf.len, true);
//   if st.ok() && box.box_type == kometa::MP4_BOX_FTYP { ... }
fn mp4_next_box(buf: const u8[:], pos: i64, container_end: i64, is_top_level: bool) -> Mp4Box, Mp4Status {
    let box, box_size, _, st = mp4_peek_box_header(buf, pos, container_end, is_top_level);
    if !st.ok() {
        return Mp4Box { .. }, st;
    }
    let avail = container_end - pos;
    guard box_size <= avail else {
        let trunc_st = if is_top_level { Mp4Status.NeedMore } else { Mp4Status.Invalid };
        return Mp4Box { .. }, trunc_st;
    }
    return box, Mp4Status.Ok;
}

// Parses an `ftyp` or `styp` box payload into `Mp4FtypInfo`.
//
// Example:
//   let ftyp, ok = kometa::mp4_parse_ftyp_box(src, box);
//   // ok == true, ftyp.major_brand == kometa::MP4_BRAND_M4A
fn mp4_parse_ftyp_box(src: const u8[:], box: Mp4Box) -> Mp4FtypInfo, bool {
    let is_seg = box.box_type == MP4_BOX_STYP;
    guard box.box_type == MP4_BOX_FTYP || is_seg else {
        return Mp4FtypInfo { .. }, false;
    }
    let payload_len = box.end - box.payload_start;
    guard payload_len >= 8 && (payload_len - 8) % 4 == 0 else {
        return Mp4FtypInfo { .. }, false;
    }
    return Mp4FtypInfo {
        major_brand:   mp4_read_be_u32(src, box.payload_start),
        minor_version: mp4_read_be_u32(src, box.payload_start + 4),
        brands_start:  box.payload_start + 8,
        brands_end:    box.end,
        is_segment:    is_seg,
        valid:         true,
    }, true;
}

// Returns true when `brand` matches `ftyp.major_brand` or any compatible brand.
checkfree fn has_brand(ftyp: Mp4FtypInfo, src: const u8[:], brand: u32) -> bool {
    guard ftyp.valid else {
        return false;
    }
    if ftyp.major_brand == brand {
        return true;
    }
    guard ftyp.brands_start >= 0 && ftyp.brands_end >= ftyp.brands_start && ftyp.brands_end <= src.len else {
        return false;
    }
    let count = (ftyp.brands_end - ftyp.brands_start) / 4;
    var off = ftyp.brands_start;
    for i in 0..count {
        if mp4_read_be_u32(src, off) == brand {
            return true;
        }
        off += 4;
    }
    return false;
}

// Probes leading bytes to detect an ISO BMFF container or fMP4 segment (`ftyp`/`styp`/`moov`/`moof`).
//
// Example:
//   if kometa::mp4_probe(chunk) { ... }
fn mp4_probe(src: const u8[:]) -> bool {
    let box, st = mp4_next_box(src, 0, src.len, true);
    if !st.ok() {
        return false;
    }
    if box.box_type == MP4_BOX_FTYP || box.box_type == MP4_BOX_STYP {
        let _, ok = mp4_parse_ftyp_box(src, box);
        return ok;
    }
    return box.box_type == MP4_BOX_MOOV
        || box.box_type == MP4_BOX_MOOF
        || box.box_type == MP4_BOX_SIDX;
}

// Probes top-level ISO BMFF boxes in a prefix `src` to locate `moov` or report
// the byte offset/size hint for HTTP Range requests when `mdat` precedes `moov`.
//
// Example:
//   let probe = kometa::mp4_probe_moov_location(prefix_bytes);
//   if probe.location == kometa::Mp4MoovLocation.AfterMdat {
//       // fetch Range starting at probe.hint_offset
//   }
fn mp4_probe_moov_location(src: const u8[:]) -> Mp4MoovProbe {
    guard src.len > 0 else {
        return Mp4MoovProbe { location: Mp4MoovLocation.NeedMore, .. };
    }
    var pos: i64 = 0;
    var has_mdat = false;
    var mdat_off: i64 = -1;
    var mdat_sz:  i64 = 0;

    let src_len = src.len;
    while pos < src_len {
        let box, box_size, is_eof_sized, st = mp4_peek_box_header(src, pos, src.len, true);
        if st == Mp4Status.End {
            break;
        }
        if st == Mp4Status.NeedMore {
            if has_mdat {
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.AfterMdat,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos,
                    mdat_precedes_moov: true,
                    ..
                };
            }
            return Mp4MoovProbe { location: Mp4MoovLocation.NeedMore, hint_offset: pos, .. };
        }
        if !st.ok() {
            return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
        }

        if box.box_type == MP4_BOX_MOOV {
            if !is_eof_sized && box_size > src.len - pos {
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.MoovTruncated,
                    moov_offset:        pos,
                    moov_size:          box_size,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos,
                    hint_size:          box_size,
                    mdat_precedes_moov: has_mdat,
                };
            }
            return Mp4MoovProbe {
                location:           Mp4MoovLocation.Found,
                moov_offset:        pos,
                moov_size:          box_size,
                mdat_offset:        mdat_off,
                mdat_size:          mdat_sz,
                hint_offset:        pos,
                hint_size:          box_size,
                mdat_precedes_moov: has_mdat,
            };
        }

        if box.box_type == MP4_BOX_MDAT {
            has_mdat = true;
            mdat_off = pos;
            mdat_sz = box_size;
            if is_eof_sized {
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.Invalid,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    mdat_precedes_moov: true,
                    ..
                };
            }
            if box_size > src.len - pos {
                guard pos <= (MP4_MAX_I64_U64 as! i64) - box_size else {
                    return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
                }
                return Mp4MoovProbe {
                    location:           Mp4MoovLocation.AfterMdat,
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos + box_size,
                    hint_size:          0,
                    mdat_precedes_moov: true,
                    ..
                };
            }
        } else {
            if is_eof_sized {
                return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
            }
            if box_size > src.len - pos {
                guard pos <= (MP4_MAX_I64_U64 as! i64) - box_size else {
                    return Mp4MoovProbe { location: Mp4MoovLocation.Invalid, .. };
                }
                return Mp4MoovProbe {
                    location:           if has_mdat { Mp4MoovLocation.AfterMdat } else { Mp4MoovLocation.NeedMore },
                    mdat_offset:        mdat_off,
                    mdat_size:          mdat_sz,
                    hint_offset:        pos + box_size,
                    hint_size:          0,
                    mdat_precedes_moov: has_mdat,
                    ..
                };
            }
        }

        pos += box_size;
    }

    if has_mdat {
        return Mp4MoovProbe {
            location:           Mp4MoovLocation.AfterMdat,
            mdat_offset:        mdat_off,
            mdat_size:          mdat_sz,
            hint_offset:        pos,
            hint_size:          0,
            mdat_precedes_moov: true,
            ..
        };
    }
    return Mp4MoovProbe { location: Mp4MoovLocation.NeedMore, hint_offset: pos, .. };
}

// Reads `n` MSB-first bits (0..32) from `raw` starting at `bit_pos`.
checkfree fn mp4_asc_read_bits(raw: const u8[:], bit_pos: i64&, n: i64) -> u32, bool {
    guard n >= 0 && n <= 32 else {
        return 0, false;
    }
    let total_bits = raw.len * 8;
    guard bit_pos >= 0 && n <= total_bits - bit_pos else {
        return 0, false;
    }
    var val: u32 = 0;
    var bp = bit_pos;
    for i in 0..n {
        let byte_idx = bp / 8;
        guard byte_idx >= 0 && byte_idx < raw.len else {
            return 0, false;
        }
        let bit_shift = 7 - (bp & 7);
        let bit: u32 = (raw[byte_idx] >> bit_shift) & 1;
        val = (val << 1) | bit;
        bp += 1;
    }
    bit_pos = bp;
    return val, true;
}

fn mp4_asc_read_aot(raw: const u8[:], bit_pos: i64&) -> u8, bool {
    let aot, ok = mp4_asc_read_bits(raw, bit_pos, 5);
    guard ok else {
        return 0, false;
    }
    if aot == 31 {
        let ext, ext_ok = mp4_asc_read_bits(raw, bit_pos, 6);
        guard ext_ok else {
            return 0, false;
        }
        return (32 + ext) as! u8, true;
    }
    guard aot > 0 else {
        return 0, false;
    }
    return aot as! u8, true;
}

fn mp4_asc_read_freq(raw: const u8[:], bit_pos: i64&) -> u8, u32, bool {
    let idx_u32, ok = mp4_asc_read_bits(raw, bit_pos, 4);
    guard ok else {
        return 0, 0, false;
    }
    let idx: u8 = idx_u32 as! u8;
    if idx == 15 {
        let hz, hz_ok = mp4_asc_read_bits(raw, bit_pos, 24);
        guard hz_ok && hz > 0 else {
            return 0, 0, false;
        }
        return idx, hz, true;
    }
    guard idx < 13 else {
        return 0, 0, false;
    }
    let idx_i64: i64 = idx;
    let sr = MP4_ASC_SAMPLE_RATES[idx_i64 % 16];
    guard sr > 0 else {
        return 0, 0, false;
    }
    return idx, sr, true;
}

// Parses a raw MPEG-4 `AudioSpecificConfig` (ISO/IEC 14496-3) into `Mp4AudioSpecificConfig`.
//
// Example:
//   let asc_raw: u8[2] = [0x12, 0x10];
//   let asc, ok = kometa::mp4_parse_asc(asc_raw);
//   // ok == true, asc.object_type == 2, asc.sample_rate == 44100, asc.channels == 2
fn mp4_parse_asc(raw: const u8[:]) -> Mp4AudioSpecificConfig, bool {
    guard raw.len >= 2 && raw.len <= MP4_MAX_ASC_BYTES else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    var bit_pos: i64 = 0;
    let aot, ok_aot = mp4_asc_read_aot(raw, bit_pos);
    guard ok_aot else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    var sr_idx, sr, ok_sr = mp4_asc_read_freq(raw, bit_pos);
    guard ok_sr else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    let ch_cfg_u32, ok_ch = mp4_asc_read_bits(raw, bit_pos, 4);
    guard ok_ch && ch_cfg_u32 < 8 else {
        return Mp4AudioSpecificConfig { .. }, false;
    }
    let ch_cfg: u8  = ch_cfg_u32 as! u8;
    let ch_i64: i64 = ch_cfg;
    let channels = MP4_ASC_CHANNEL_COUNTS[ch_i64 % 8];

    // Handle explicit SBR (5) or PS (29) extension sampling rate if present.
    if (aot == 5 || aot == 29) && (raw.len * 8 - bit_pos) >= 9 {
        let ext_idx, ext_sr, ok_ext = mp4_asc_read_freq(raw, bit_pos);
        guard ok_ext else {
            return Mp4AudioSpecificConfig { .. }, false;
        }
        sr_idx = ext_idx;
        sr = ext_sr;
        let _, ok_core = mp4_asc_read_aot(raw, bit_pos);
        guard ok_core else {
            return Mp4AudioSpecificConfig { .. }, false;
        }
    }

    var frame_len_flag: u8 = 0;
    if raw.len * 8 - bit_pos >= 1 {
        let fl, ok_fl = mp4_asc_read_bits(raw, bit_pos, 1);
        if ok_fl {
            frame_len_flag = fl as! u8;
        }
    }

    var out = Mp4AudioSpecificConfig {
        object_type:         aot,
        sampling_freq_index: sr_idx,
        sample_rate:         sr,
        channel_config:      ch_cfg,
        channels:            channels,
        frame_length_flag:   frame_len_flag,
        raw_bytes:           [],
        valid:               true,
    };
    out.raw_bytes.append(raw);
    return out, true;
}

// Reads an ISO/IEC 14496-1 expandable descriptor length (1..4 bytes).
checkfree fn mp4_read_descr_len(buf: const u8[:], pos: i64, end: i64) -> i64, i64, bool {
    guard pos >= 0 && end <= buf.len else {
        return 0, pos, false;
    }
    var p = pos;
    var total: i64 = 0;
    for i in 0..4 {
        guard p < end else {
            return 0, pos, false;
        }
        let b = buf[p];
        p += 1;
        let low: i64 = b & 0x7F;
        total = (total << 7) | low;
        if (b & 0x80) == 0 {
            return total, p, true;
        }
    }
    return 0, pos, false;
}

fn mp4_read_descr_header(buf: const u8[:], pos: i64, end: i64) -> u8, i64, i64, bool {
    guard pos >= 0 && pos < end && end <= buf.len else {
        return 0, 0, pos, false;
    }
    let tag = buf[pos];
    let dlen, next_pos, ok = mp4_read_descr_len(buf, pos + 1, end);
    guard ok && dlen >= 0 && dlen <= end - next_pos else {
        return 0, 0, pos, false;
    }
    return tag, next_pos, next_pos + dlen, true;
}

fn mp4_parse_decoder_cfg_descr(
    src:   const u8[:],
    start: i64,
    end:   i64,
    track: Mp4AudioTrack&,
) -> bool {
    guard start >= 0 && end <= src.len && end - start >= 13 else {
        return false;
    }
    let oti = src[start];
    track.object_type_indication = oti;
    track.max_bitrate = mp4_read_be_u32(src, start + 5);
    track.avg_bitrate = mp4_read_be_u32(src, start + 9);

    if oti == MP4_OTI_MPEG1_AUDIO || oti == MP4_OTI_MPEG2_AUDIO {
        track.codec = Mp4AudioCodec.Mp3;
    }

    var p = start + 13;
    while p < end {
        let sub_tag, sub_start, sub_end, ok = mp4_read_descr_header(src, p, end);
        guard ok && sub_start >= p && sub_end <= end else {
            return false;
        }
        if sub_tag == MP4_ESDS_TAG_DEC_SPEC_INF {
            let asc, ok_asc = mp4_parse_asc(src[sub_start..sub_end]);
            guard ok_asc else {
                return false;
            }
            track.asc = asc;
            if asc.sample_rate > 0 {
                track.sample_rate = asc.sample_rate;
            }
            if asc.channels > 0 {
                track.channels = asc.channels;
            }
            if oti == MP4_OTI_MPEG4_AUDIO
                || oti == MP4_OTI_MPEG2_AAC_MAIN
                || oti == MP4_OTI_MPEG2_AAC_LC
                || oti == MP4_OTI_MPEG2_AAC_SSR {
                track.codec = Mp4AudioCodec.Aac;
            }
            return true;
        }
        p = sub_end;
    }
    return true;
}

// Parses an `esds` FullBox payload to extract `DecoderConfigDescriptor` and `AudioSpecificConfig`.
//
// Example:
//   let ok = kometa::mp4_parse_esds_box(src, esds_box, track);
fn mp4_parse_esds_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let saved = track;
    var committed = false;
    defer if !committed {
        track = saved;
    }

    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= MP4_FULLBOX_HEADER_SIZE else {
        return false;
    }
    var p = box.payload_start + MP4_FULLBOX_HEADER_SIZE;
    let end = box.end;

    let es_tag, es_start, es_end, ok_es = mp4_read_descr_header(src, p, end);
    guard ok_es && es_tag == MP4_ESDS_TAG_ES_DESCR else {
        return false;
    }
    guard es_start >= p && es_end <= end && es_end - es_start >= 3 else {
        return false;
    }

    let es_flags = src[es_start + 2];
    p = es_start + 3;
    if (es_flags & MP4_ESDS_FLAG_STREAM_DEP) != 0 {
        guard es_end - p >= 2 else {
            return false;
        }
        p += 2;
    }
    if (es_flags & MP4_ESDS_FLAG_URL) != 0 {
        guard p >= 0 && p < es_end else {
            return false;
        }
        let url_len: i64 = src[p];
        p += 1;
        guard es_end - p >= url_len else {
            return false;
        }
        p += url_len;
    }
    if (es_flags & MP4_ESDS_FLAG_OCR) != 0 {
        guard es_end - p >= 2 else {
            return false;
        }
        p += 2;
    }

    while p < es_end {
        let sub_tag, sub_start, sub_end, ok_sub = mp4_read_descr_header(src, p, es_end);
        guard ok_sub else {
            return false;
        }
        if sub_tag == MP4_ESDS_TAG_DECODER_CFG {
            guard mp4_parse_decoder_cfg_descr(src, sub_start, sub_end, track) else {
                return false;
            }
            committed = true;
            return true;
        }
        p = sub_end;
    }
    return false;
}

// Scans a QuickTime `wave` extension atom for `esds`, `alac`, `enda`, or `sinf`/`schm`
// boxes, stopping cleanly at the QuickTime 8-byte zero terminator `[8, 0]`.
//
// Example:
//   let ok = kometa::mp4_scan_wave_for_esds(src, wave_box.payload_start, wave_box.end, track);
fn mp4_scan_wave_for_esds(src: const u8[:], start: i64, end: i64, track: Mp4AudioTrack&) -> bool {
    let saved = track;
    var committed = false;
    defer if !committed {
        track = saved;
    }

    var p = start;
    while p < end {
        if end - p == MP4_BOX_HEADER_SIZE && mp4_read_be_u32(src, p) == 8 && mp4_read_be_u32(src, p + 4) == 0 {
            committed = true;
            return true;
        }
        let child, st = mp4_next_box(src, p, end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_ESDS {
            if !track.is_encrypted {
                guard mp4_parse_esds_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_ALAC {
            if !track.is_encrypted {
                guard mp4_parse_alac_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_ENDA {
            guard mp4_parse_enda_box(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_MS_ADPCM || child.box_type == MP4_BOX_MS_IMA_ADPCM {
            if !track.is_encrypted {
                guard mp4_parse_wave_ms_adpcm_box(src, child, child.box_type, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_SINF || child.box_type == MP4_BOX_SCHM {
            track.is_encrypted = true;
            track.codec = Mp4AudioCodec.Unknown;
        }
        p = child.end;
    }
    committed = true;
    return true;
}

// Parses an Apple Lossless `alac` child box (either 4-byte FullBox header + 24-byte
// `ALACSpecificConfig` cookie, or raw 24-byte `ALACSpecificConfig`).
//
// Example:
//   let ok = kometa::mp4_parse_alac_box(src, alac_box, track);
fn mp4_parse_alac_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let saved = track;
    var committed = false;
    defer if !committed {
        track = saved;
    }

    let p_start = box.payload_start;
    let p_len = box.end - p_start;
    guard p_start >= 0 && box.end <= src.len && p_len >= 24 else {
        return false;
    }

    var cookie_off = p_start;
    if p_len >= 28 && mp4_read_be_u32(src, p_start) == 0 {
        cookie_off = p_start + MP4_FULLBOX_HEADER_SIZE;
    }
    guard box.end - cookie_off >= 24 else {
        return false;
    }

    let frame_len = mp4_read_be_u32(src, cookie_off);
    let compat_ver = src[cookie_off + 4];
    let bit_depth = src[cookie_off + 5];
    let pb = src[cookie_off + 6];
    let mb = src[cookie_off + 7];
    let kb = src[cookie_off + 8];
    let ch = src[cookie_off + 9];
    let max_run = mp4_read_be_u16(src, cookie_off + 10);
    let max_frame_bytes = mp4_read_be_u32(src, cookie_off + 12);
    let avg_bitrate = mp4_read_be_u32(src, cookie_off + 16);
    let sample_rate = mp4_read_be_u32(src, cookie_off + 20);

    guard frame_len > 0 && compat_ver == 0 && ch >= 1 && sample_rate > 0 else {
        return false;
    }
    guard bit_depth == 16 || bit_depth == 20 || bit_depth == 24 || bit_depth == 32 else {
        return false;
    }

    var cfg = Mp4AlacConfig {
        magic_cookie:       [],
        frame_length:       frame_len,
        compatible_version: compat_ver,
        bit_depth:          bit_depth,
        pb:                 pb,
        mb:                 mb,
        kb:                 kb,
        channels:           ch,
        max_run:            max_run,
        max_frame_bytes:    max_frame_bytes,
        avg_bitrate:        avg_bitrate,
        sample_rate:        sample_rate,
        valid:              true,
    };
    cfg.magic_cookie.append(src[cookie_off..cookie_off + 24]);

    track.alac = cfg;
    track.channels = ch;
    track.sample_rate = sample_rate;
    track.codec = Mp4AudioCodec.Alac;
    if track.avg_bitrate == 0 && avg_bitrate > 0 {
        track.avg_bitrate = avg_bitrate;
    }
    committed = true;
    return true;
}

// Parses a Dolby Digital `dac3` box (ETSI TS 102 366 Annex F.4).
fn mp4_parse_dac3_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let saved = track;
    var committed = false;
    defer if !committed {
        track = saved;
    }

    let p_start = box.payload_start;
    let p_len = box.end - p_start;
    guard p_start >= 0 && box.end <= src.len && p_len >= 3 && p_len <= MP4_MAX_AC3_CFG_BYTES else {
        return false;
    }

    let b0: u32 = src[p_start];
    let b1: u32 = src[p_start + 1];
    let b2: u32 = src[p_start + 2];
    let w = (b0 << 16) | (b1 << 8) | b2;
    let fscod:   i64  = (w >> 22) & 0x03;
    let bsid:    u8   = ((w >> 17) & 0x1F) as! u8;
    let bsmod:   u8   = ((w >> 14) & 0x07) as! u8;
    let acmod:   u8   = ((w >> 11) & 0x07) as! u8;
    let lfe_on:  bool = ((w >> 10) & 0x01) != 0;
    let br_code: i64  = (w >> 5) & 0x1F;

    let sr = MP4_AC3_SAMPLE_RATES[fscod % 4];
    guard sr > 0 else {
        return false;
    }
    let ch:   u8  = MP4_AC3_CHANNELS[(acmod as! i64) % 8] + (if lfe_on { 1 } else { 0 });
    let kbps: u16 = if br_code < 19 { MP4_AC3_BITRATES_KBPS[br_code] } else { 0 };

    var cfg = Mp4Ac3Config {
        raw_bytes:      [],
        is_eac3:        false,
        sample_rate:    sr,
        channels:       ch,
        bsid:           bsid,
        bsmod:          bsmod,
        acmod:          acmod,
        lfe_on:         lfe_on,
        data_rate_kbps: kbps,
        num_ind_sub:    1,
        valid:          true,
    };
    cfg.raw_bytes.append(src[p_start..box.end]);

    track.ac3 = cfg;
    track.sample_rate = sr;
    track.channels = ch;
    track.codec = Mp4AudioCodec.Ac3;
    committed = true;
    return true;
}

fn mp4_dec3_chan_loc_extra(chan_loc: u32) -> u8 {
    var extra: u8 = 0;
    if (chan_loc & 0x100) != 0 { extra += 2; } // Lc/Rc
    if (chan_loc & 0x080) != 0 { extra += 2; } // Lrs/Rrs
    if (chan_loc & 0x040) != 0 { extra += 1; } // Cs
    if (chan_loc & 0x020) != 0 { extra += 1; } // Ts
    if (chan_loc & 0x010) != 0 { extra += 2; } // Lsd/Rsd
    if (chan_loc & 0x008) != 0 { extra += 2; } // Lw/Rw
    if (chan_loc & 0x004) != 0 { extra += 2; } // Lvh/Rvh
    if (chan_loc & 0x002) != 0 { extra += 1; } // Cvh
    if (chan_loc & 0x001) != 0 { extra += 1; } // LFE2
    return extra;
}

// Parses a Dolby Digital Plus `dec3` box (ETSI TS 102 366 Annex F.6).
fn mp4_parse_dec3_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let saved = track;
    var committed = false;
    defer if !committed {
        track = saved;
    }

    let p_start = box.payload_start;
    let p_len = box.end - p_start;
    guard p_start >= 0 && box.end <= src.len && p_len >= 5 && p_len <= MP4_MAX_AC3_CFG_BYTES else {
        return false;
    }

    let hdr = mp4_read_be_u16(src, p_start);
    let data_rate:   u16 = (hdr >> 3) & 0x1FFF;
    let num_ind_sub: u8  = ((hdr & 0x07) as! u8) + 1;

    let b0: u32 = src[p_start + 2];
    let b1: u32 = src[p_start + 3];
    let b2: u32 = src[p_start + 4];
    let w = (b0 << 16) | (b1 << 8) | b2;
    let fscod:       i64  = (w >> 22) & 0x03;
    let bsid:        u8   = ((w >> 17) & 0x1F) as! u8;
    let bsmod:       u8   = ((w >> 12) & 0x07) as! u8;
    let acmod:       u8   = ((w >> 9) & 0x07) as! u8;
    let lfe_on:      bool = ((w >> 8) & 0x01) != 0;
    let num_dep_sub: u32  = (w >> 1) & 0x0F;

    let sr = MP4_AC3_SAMPLE_RATES[fscod % 4];
    guard sr > 0 else {
        return false;
    }

    var ch: u8 = MP4_AC3_CHANNELS[(acmod as! i64) % 8] + (if lfe_on { 1 } else { 0 });
    if num_dep_sub > 0 && p_len >= 6 {
        let low_bit: u32 = w & 0x01;
        let next_b:  u32 = src[p_start + 5];
        let chan_loc = (low_bit << 8) | next_b;
        ch += mp4_dec3_chan_loc_extra(chan_loc);
    }

    var cfg = Mp4Ac3Config {
        raw_bytes:      [],
        is_eac3:        true,
        sample_rate:    sr,
        channels:       ch,
        bsid:           bsid,
        bsmod:          bsmod,
        acmod:          acmod,
        lfe_on:         lfe_on,
        data_rate_kbps: data_rate,
        num_ind_sub:    num_ind_sub,
        valid:          true,
    };
    cfg.raw_bytes.append(src[p_start..box.end]);

    track.ac3 = cfg;
    track.sample_rate = sr;
    track.channels = ch;
    track.codec = Mp4AudioCodec.Eac3;
    committed = true;
    return true;
}

// Parses a QuickTime `enda` endianness child box (`littleEndian != 0`).
fn mp4_parse_enda_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= 2 else {
        return false;
    }
    let little = mp4_read_be_u16(src, box.payload_start) != 0;
    track.pcm.is_big_endian = !little;
    return true;
}

// Parses an ISO/IEC 23003-5 `pcmC` FullBox inside an `ipcm` sample entry.
fn mp4_parse_pcmc_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= MP4_FULLBOX_HEADER_SIZE + 2 else {
        return false;
    }
    let fmt_flags = src[box.payload_start + MP4_FULLBOX_HEADER_SIZE];
    let sample_size = src[box.payload_start + MP4_FULLBOX_HEADER_SIZE + 1];
    guard sample_size == 8 || sample_size == 16 || sample_size == 24 || sample_size == 32 else {
        return false;
    }
    guard track.channels > 0 && track.sample_rate > 0 else {
        return false;
    }
    track.pcm = Mp4PcmConfig {
        encoding:        Mp4PcmEncoding.Ipcm,
        bits_per_sample: sample_size,
        channels:        track.channels,
        sample_rate:     track.sample_rate,
        is_big_endian:   (fmt_flags & 0x01) == 0,
        is_float:        false,
        is_signed:       sample_size > 8,
        valid:           true,
    };
    track.codec = Mp4AudioCodec.Pcm;
    return true;
}

fn mp4_init_pcm_entry(
    entry_type:      u32,
    hdr_sample_bits: u16,
    v2_bits:         u32,
    v2_flags:        u32,
    track:           Mp4AudioTrack&,
) -> bool {
    var enc = Mp4PcmEncoding.Unknown;
    var bits: u8 = 0;
    var is_be = false;
    var is_fl = false;
    var is_sg = false;
    var ready = false;

    if entry_type == MP4_BOX_LPCM {
        enc = Mp4PcmEncoding.Lpcm;
        let raw_bits: u32 = if v2_bits > 0 { v2_bits } else { hdr_sample_bits };
        guard raw_bits == 8 || raw_bits == 16 || raw_bits == 24 || raw_bits == 32 || raw_bits == 64 else {
            return false;
        }
        bits = raw_bits as! u8;
        is_fl = (v2_flags & MP4_LPCM_FLAG_FLOAT) != 0;
        is_be = (v2_flags & MP4_LPCM_FLAG_BIG_END) != 0;
        is_sg = (v2_flags & MP4_LPCM_FLAG_SIGNED) != 0;
        ready = true;
    } else if entry_type == MP4_BOX_IPCM {
        enc = Mp4PcmEncoding.Ipcm;
        track.codec = Mp4AudioCodec.Pcm;
        track.pcm.encoding = enc;
        return true;
    } else if entry_type == MP4_BOX_SOWT || entry_type == MP4_BOX_TWOS {
        enc = if entry_type == MP4_BOX_SOWT { Mp4PcmEncoding.Sowt } else { Mp4PcmEncoding.Twos };
        bits = if hdr_sample_bits == 8 || hdr_sample_bits == 16 || hdr_sample_bits == 24 || hdr_sample_bits == 32 {
            hdr_sample_bits as! u8
        } else {
            16
        };
        is_be = entry_type == MP4_BOX_TWOS;
        is_sg = true;
        ready = true;
    } else if entry_type == MP4_BOX_FL32 || entry_type == MP4_BOX_FL64 {
        enc = if entry_type == MP4_BOX_FL32 { Mp4PcmEncoding.Fl32 } else { Mp4PcmEncoding.Fl64 };
        bits = if entry_type == MP4_BOX_FL32 { 32 } else { 64 };
        is_be = true;
        is_fl = true;
        is_sg = true;
        ready = true;
    } else if entry_type == MP4_BOX_RAW {
        enc = Mp4PcmEncoding.RawU8;
        bits = 8;
        ready = true;
    } else if entry_type == MP4_BOX_IN24 || entry_type == MP4_BOX_IN32 {
        enc = if entry_type == MP4_BOX_IN24 { Mp4PcmEncoding.In24 } else { Mp4PcmEncoding.In32 };
        bits = if entry_type == MP4_BOX_IN24 { 24 } else { 32 };
        is_be = true;
        is_sg = true;
        ready = true;
    } else if entry_type == MP4_BOX_ULAW || entry_type == MP4_BOX_ALAW {
        enc = if entry_type == MP4_BOX_ULAW { Mp4PcmEncoding.Ulaw } else { Mp4PcmEncoding.Alaw };
        bits = 8;
        ready = true;
    } else {
        return false;
    }

    guard ready && track.channels > 0 && track.sample_rate > 0 else {
        return false;
    }
    track.pcm = Mp4PcmConfig {
        encoding:        enc,
        bits_per_sample: bits,
        channels:        track.channels,
        sample_rate:     track.sample_rate,
        is_big_endian:   is_be,
        is_float:        is_fl,
        is_signed:       is_sg,
        valid:           true,
    };
    track.codec = Mp4AudioCodec.Pcm;
    return true;
}

fn mp4_is_pcm_sample_entry(box_type: u32) -> bool {
    return box_type == MP4_BOX_LPCM
        || box_type == MP4_BOX_IPCM
        || box_type == MP4_BOX_SOWT
        || box_type == MP4_BOX_TWOS
        || box_type == MP4_BOX_FL32
        || box_type == MP4_BOX_FL64
        || box_type == MP4_BOX_RAW
        || box_type == MP4_BOX_IN24
        || box_type == MP4_BOX_IN32
        || box_type == MP4_BOX_ULAW
        || box_type == MP4_BOX_ALAW;
}

fn mp4_is_adpcm_sample_entry(box_type: u32) -> bool {
    return box_type == MP4_BOX_IMA4
        || box_type == MP4_BOX_MS_ADPCM
        || box_type == MP4_BOX_MS_IMA_ADPCM;
}

fn mp4_init_adpcm_entry(
    entry_type:      u32,
    samples_per_pkt: u32,
    bytes_per_pkt:   u32,
    bytes_per_frame: u32,
    track:           Mp4AudioTrack&,
) -> bool {
    guard track.channels > 0 && track.channels <= 8 && track.sample_rate > 0 else {
        return false;
    }
    if entry_type == MP4_BOX_IMA4 {
        let ba: u16 = ((track.channels as i64) * 34) as! u16;
        track.adpcm = Mp4AdpcmConfig {
            encoding:          Mp4AdpcmEncoding.ImaQt,
            sample_rate:       track.sample_rate,
            channels:          track.channels,
            block_align:       ba,
            samples_per_block: 64,
            extra_data:        [],
            valid:             true,
        };
        track.codec = Mp4AudioCodec.Adpcm;
        return true;
    }
    let enc = if entry_type == MP4_BOX_MS_ADPCM {
        Mp4AdpcmEncoding.MsAdpcm
    } else if entry_type == MP4_BOX_MS_IMA_ADPCM {
        Mp4AdpcmEncoding.ImaWav
    } else {
        Mp4AdpcmEncoding.Unknown
    };
    guard enc != Mp4AdpcmEncoding.Unknown else { return false; }

    var ba_u32 = bytes_per_frame;
    if ba_u32 == 0 && bytes_per_pkt > 0 {
        ba_u32 = bytes_per_pkt * track.channels;
    }
    let has_v1 = ba_u32 > 0 && ba_u32 <= 0xFFFF && samples_per_pkt <= 0xFFFF;
    track.adpcm = Mp4AdpcmConfig {
        encoding:          enc,
        sample_rate:       track.sample_rate,
        channels:          track.channels,
        block_align:       if has_v1 { ba_u32 as! u16 } else { 0 },
        samples_per_block: if samples_per_pkt <= 0xFFFF { samples_per_pkt as! u16 } else { 0 },
        extra_data:        [],
        valid:             has_v1,
    };
    track.codec = Mp4AudioCodec.Adpcm;
    return true;
}

// Parses a `WAVEFORMATEX` child box inside QuickTime `wave` for `"ms\x00\x02"` / `"ms\x00\x11"`.
//
// Example:
//   // [wFormatTag(2 LE), nChannels(2 LE), nSamplesPerSec(4 LE), ..., nBlockAlign(2 LE), wBits(2 LE), cbSize(2 LE), extra...]
fn mp4_parse_wave_ms_adpcm_box(src: const u8[:], box: Mp4Box, box_type: u32, track: Mp4AudioTrack&) -> bool {
    let ps = box.payload_start;
    let plen = box.end - ps;
    guard ps >= 0 && box.end <= src.len && plen >= 16 else {
        return false;
    }
    let fmt_tag = mp4_read_le_u16(src, ps);
    let ch = mp4_read_le_u16(src, ps + 2);
    let sr = mp4_read_le_u32(src, ps + 4);
    let block_align = mp4_read_le_u16(src, ps + 12);
    guard ch >= 1 && ch <= 8 && sr > 0 && block_align > 0 else {
        return false;
    }

    var enc = Mp4AdpcmEncoding.Unknown;
    if fmt_tag == 0x0002 || (fmt_tag == 0 && box_type == MP4_BOX_MS_ADPCM) {
        enc = Mp4AdpcmEncoding.MsAdpcm;
    } else if fmt_tag == 0x0011 || (fmt_tag == 0 && box_type == MP4_BOX_MS_IMA_ADPCM) {
        enc = Mp4AdpcmEncoding.ImaWav;
    } else {
        return false;
    }

    var cb_size: i64 = 0;
    if plen >= 18 {
        cb_size = mp4_read_le_u16(src, ps + 16);
    }
    guard cb_size >= 0 && plen >= 18 + cb_size && cb_size <= 128 else {
        return false;
    }

    var cfg = Mp4AdpcmConfig {
        encoding:          enc,
        sample_rate:       sr,
        channels:          ch as! u8,
        block_align:       block_align,
        samples_per_block: track.adpcm.samples_per_block,
        extra_data:        [],
        valid:             true,
    };
    if cb_size > 0 {
        cfg.extra_data.append(src[ps + 18..ps + 18 + cb_size]);
        if cb_size >= 2 {
            let spb = mp4_read_le_u16(src, ps + 18);
            if spb > 0 {
                cfg.samples_per_block = spb;
            }
        }
    }
    track.channels = ch as! u8;
    track.sample_rate = sr;
    track.adpcm = cfg;
    track.codec = Mp4AudioCodec.Adpcm;
    return true;
}

fn mp4_write_le_u16<B>(out: B&, v: u16) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
}

fn mp4_write_le_u32<B>(out: B&, v: u32) {
    out.push((v & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 24) & 0xFF) as! u8);
}

// Parses an ISO BMFF `dOps` box inside an `Opus` sample entry and synthesizes
// RFC 7845 `OpusHead` bytes into `track.dops.opus_head_bytes`.
fn mp4_parse_dops_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_start = box.payload_start;
    let p_len = box.end - p_start;
    guard p_start >= 0 && box.end <= src.len && p_len >= 11 else {
        return false;
    }
    let ver = src[p_start];
    let ch = src[p_start + 1];
    guard ver == 0 && ch >= 1 else {
        return false;
    }
    let pre_skip = mp4_read_be_u16(src, p_start + 2);
    let in_sr = mp4_read_be_u32(src, p_start + 4);
    let gain_q8 = mp4_read_be_u16(src, p_start + 8) as! i16;
    let map_fam = src[p_start + 10];

    var sc: u8 = if map_fam == 0 { 1 } else { 0 };
    var cc: u8 = if map_fam == 0 && ch == 2 { 1 } else { 0 };
    let ch_i64: i64 = ch;
    if map_fam != 0 {
        guard p_len >= 13 + ch_i64 else {
            return false;
        }
        sc = src[p_start + 11];
        cc = src[p_start + 12];
        guard sc >= 1 && cc <= sc else {
            return false;
        }
    }

    var cfg = Mp4OpusConfig {
        version:           ver,
        channels:          ch,
        pre_skip:          pre_skip,
        input_sample_rate: in_sr,
        output_gain_q8:    gain_q8,
        mapping_family:    map_fam,
        stream_count:      sc,
        coupled_count:     cc,
        opus_head_bytes:   [],
        valid:             true,
    };

    let head_len: i64 = if map_fam == 0 { 19 } else { 21 + ch_i64 };
    guard head_len <= MP4_MAX_OPUS_HEAD_BYTES else {
        return false;
    }
    cfg.opus_head_bytes.append("OpusHead");
    cfg.opus_head_bytes.push(1);
    cfg.opus_head_bytes.push(ch);
    mp4_write_le_u16(cfg.opus_head_bytes, pre_skip);
    mp4_write_le_u32(cfg.opus_head_bytes, in_sr);
    mp4_write_le_u16(cfg.opus_head_bytes, gain_q8 as! u16);
    cfg.opus_head_bytes.push(map_fam);
    if map_fam != 0 {
        cfg.opus_head_bytes.push(sc);
        cfg.opus_head_bytes.push(cc);
        for i in 0..ch_i64 {
            cfg.opus_head_bytes.push(src[p_start + 13 + i]);
        }
    }

    track.dops = cfg;
    track.channels = ch;
    track.sample_rate = 48000;
    track.codec = Mp4AudioCodec.Opus;
    return true;
}

inline fn mp4_dfla_total_samples(bps_b: u8, lo: u32) -> u64 {
    let tot_hi: u64 = bps_b & 0x0F;
    let tot_lo: u64 = lo;
    return (tot_hi << 32) | tot_lo;
}

// Parses an ISO BMFF `dfLa` FullBox inside an `fLaC` sample entry, extracting
// the 34-byte FLAC `STREAMINFO` span and stream parameters.
fn mp4_parse_dfla_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE + 4 + 34 else {
        return false;
    }
    var p = box.payload_start + MP4_FULLBOX_HEADER_SIZE;
    var is_last = false;
    var first_block = true;
    var cfg = Mp4FlacConfig { .. };

    while !is_last {
        guard box.end - p >= 4 else {
            return false;
        }
        let hdr0 = src[p];
        is_last = (hdr0 & 0x80) != 0;
        let btype: u8  = hdr0 & 0x7F;
        let b1:    i64 = src[p + 1];
        let b2:    i64 = src[p + 2];
        let b3:    i64 = src[p + 3];
        let blen:  i64 = (b1 << 16) | (b2 << 8) | b3;
        p += 4;
        guard blen >= 0 && blen <= box.end - p else {
            return false;
        }
        if first_block {
            guard btype == 0 && blen == 34 else {
                return false;
            }
            let min_bs = mp4_read_be_u16(src, p);
            let max_bs = mp4_read_be_u16(src, p + 2);
            let sr0: u32 = src[p + 10];
            let sr1: u32 = src[p + 11];
            let sr2: u32 = src[p + 12];
            let sr = (sr0 << 12) | (sr1 << 4) | (sr2 >> 4);
            let ch_b = src[p + 12];
            let bps_b = src[p + 13];
            let ch:  u8 = ((ch_b >> 1) & 0x07) + 1;
            let bps: u8 = (((ch_b & 0x01) << 4) | (bps_b >> 4)) + 1;
            let total_samples = mp4_dfla_total_samples(bps_b, mp4_read_be_u32(src, p + 14));
            guard min_bs >= 16 && max_bs >= min_bs && sr > 0 else {
                return false;
            }
            cfg = Mp4FlacConfig {
                min_block_size:  min_bs,
                max_block_size:  max_bs,
                sample_rate:     sr,
                channels:        ch,
                bits_per_sample: bps,
                total_samples:   total_samples,
                streaminfo_span: Mp4Span { start: p, end: p + 34 },
                valid:           true,
            };
            first_block = false;
        } else if btype == 0 || btype == 127 {
            return false;
        }
        p += blen;
    }

    guard cfg.valid else {
        return false;
    }
    track.flac = cfg;
    track.sample_rate = cfg.sample_rate;
    track.channels = cfg.channels;
    track.codec = Mp4AudioCodec.Flac;
    return true;
}

fn mp4_parse_btrt_box(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= 12 else {
        return false;
    }
    let max_br = mp4_read_be_u32(src, box.payload_start + 4);
    let avg_br = mp4_read_be_u32(src, box.payload_start + 8);
    if track.max_bitrate == 0 {
        track.max_bitrate = max_br;
    }
    if track.avg_bitrate == 0 {
        track.avg_bitrate = avg_br;
    }
    return true;
}

fn mp4_parse_audio_sample_entry(src: const u8[:], entry: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_start = entry.payload_start;
    let p_len = entry.end - p_start;
    guard p_len >= MP4_AUDIO_ENTRY_V0_LEN else {
        return false;
    }

    let version = mp4_read_be_u16(src, p_start + 8);
    var hdr_len = MP4_AUDIO_ENTRY_V0_LEN;
    var hdr_sample_bits:    u16 = 0;
    var v1_samples_per_pkt: u32 = 0;
    var v1_bytes_per_pkt:   u32 = 0;
    var v1_bytes_per_frame: u32 = 0;
    var v2_bits:            u32 = 0;
    var v2_flags:           u32 = 0;

    if version == 0 {
        track.channels = mp4_read_be_u16(src, p_start + 16) as! u8;
        hdr_sample_bits = mp4_read_be_u16(src, p_start + 18);
        track.sample_rate = mp4_read_be_u32(src, p_start + 24) >> 16;
    } else if version == 1 {
        guard p_len >= MP4_AUDIO_ENTRY_V1_LEN else {
            return false;
        }
        hdr_len = MP4_AUDIO_ENTRY_V1_LEN;
        track.channels = mp4_read_be_u16(src, p_start + 16) as! u8;
        hdr_sample_bits = mp4_read_be_u16(src, p_start + 18);
        track.sample_rate = mp4_read_be_u32(src, p_start + 24) >> 16;
        v1_samples_per_pkt = mp4_read_be_u32(src, p_start + 28);
        v1_bytes_per_pkt = mp4_read_be_u32(src, p_start + 32);
        v1_bytes_per_frame = mp4_read_be_u32(src, p_start + 36);
    } else if version == 2 {
        guard p_len >= MP4_AUDIO_ENTRY_V2_LEN else {
            return false;
        }
        hdr_len = MP4_AUDIO_ENTRY_V2_LEN;
        track.sample_rate = mp4_decode_f64_u32(src, p_start + 32);
        track.channels = mp4_read_be_u32(src, p_start + 40) as! u8;
        v2_bits = mp4_read_be_u32(src, p_start + 48);
        v2_flags = mp4_read_be_u32(src, p_start + 52);
    } else {
        return false;
    }

    if entry.box_type == MP4_BOX_ENCA || entry.box_type == MP4_BOX_DRMS {
        track.is_encrypted = true;
        track.codec = Mp4AudioCodec.Unknown;
    } else if mp4_is_pcm_sample_entry(entry.box_type) {
        guard mp4_init_pcm_entry(entry.box_type, hdr_sample_bits, v2_bits, v2_flags, track) else {
            return false;
        }
    } else if mp4_is_adpcm_sample_entry(entry.box_type) {
        guard mp4_init_adpcm_entry(entry.box_type, v1_samples_per_pkt, v1_bytes_per_pkt, v1_bytes_per_frame, track) else {
            return false;
        }
    }

    var p = p_start + hdr_len;
    while p < entry.end {
        let child, st = mp4_next_box(src, p, entry.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_SINF || child.box_type == MP4_BOX_SCHM {
            track.is_encrypted = true;
            track.codec = Mp4AudioCodec.Unknown;
        } else if child.box_type == MP4_BOX_ESDS {
            if !track.is_encrypted {
                guard mp4_parse_esds_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_WAVE {
            guard mp4_scan_wave_for_esds(src, child.payload_start, child.end, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_ALAC {
            if !track.is_encrypted {
                guard mp4_parse_alac_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_DAC3 {
            if !track.is_encrypted {
                guard mp4_parse_dac3_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_DEC3 {
            if !track.is_encrypted {
                guard mp4_parse_dec3_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_PCMC {
            if !track.is_encrypted {
                guard mp4_parse_pcmc_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_ENDA {
            guard mp4_parse_enda_box(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_DOPS {
            if !track.is_encrypted {
                guard mp4_parse_dops_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_DFLA {
            if !track.is_encrypted {
                guard mp4_parse_dfla_box(src, child, track) else {
                    return false;
                }
            }
        } else if child.box_type == MP4_BOX_BTRT {
            guard mp4_parse_btrt_box(src, child, track) else {
                return false;
            }
        }
        p = child.end;
    }

    if track.is_encrypted {
        track.codec = Mp4AudioCodec.Unknown;
        return true;
    }
    if entry.box_type == MP4_BOX_OPUS {
        return track.dops.valid;
    }
    if entry.box_type == MP4_BOX_FLAC {
        return track.flac.valid;
    }
    if entry.box_type == MP4_BOX_ALAC {
        return track.alac.valid;
    }
    if entry.box_type == MP4_BOX_AC3 || entry.box_type == MP4_BOX_EC3 {
        return track.ac3.valid;
    }
    if mp4_is_pcm_sample_entry(entry.box_type) {
        return track.pcm.valid;
    }
    if mp4_is_adpcm_sample_entry(entry.box_type) {
        return track.adpcm.valid;
    }
    if entry.box_type == MP4_BOX_DOT_MP3 {
        track.codec = Mp4AudioCodec.Mp3;
    }
    return true;
}

fn mp4_parse_stsd(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= 8 else {
        return false;
    }
    let entry_count = mp4_read_be_u32(src, box.payload_start + 4);
    let count_i64: i64 = entry_count;
    guard entry_count > 0 && count_i64 <= (box.end - (box.payload_start + 8)) / 8 else {
        return false;
    }

    var p = box.payload_start + 8;
    for i in 0..count_i64 {
        let entry, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if i == 0 {
            track.sample_entry_type = entry.box_type;
            if entry.box_type == MP4_BOX_MP4A
                || entry.box_type == MP4_BOX_OPUS
                || entry.box_type == MP4_BOX_FLAC
                || entry.box_type == MP4_BOX_DOT_MP3
                || entry.box_type == MP4_BOX_ALAC
                || entry.box_type == MP4_BOX_AC3
                || entry.box_type == MP4_BOX_EC3
                || entry.box_type == MP4_BOX_ENCA
                || entry.box_type == MP4_BOX_DRMS
                || mp4_is_pcm_sample_entry(entry.box_type)
                || mp4_is_adpcm_sample_entry(entry.box_type) {
                guard mp4_parse_audio_sample_entry(src, entry, track) else {
                    return false;
                }
            }
        }
        p = entry.end;
    }
    return true;
}

fn mp4_parse_stts(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 8 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 4);
    let entries_start = box.payload_start + 8;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;
    guard count_i64 <= avail / 8 else {
        return false;
    }
    track.stts_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * 8 };
    track.stts_count = count;
    return true;
}

fn mp4_parse_stsc(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 8 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 4);
    let entries_start = box.payload_start + 8;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;
    guard count_i64 <= avail / 12 else {
        return false;
    }
    track.stsc_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * 12 };
    track.stsc_count = count;
    return true;
}

fn mp4_parse_stsz(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 12 else {
        return false;
    }
    let const_size = mp4_read_be_u32(src, box.payload_start + 4);
    let count = mp4_read_be_u32(src, box.payload_start + 8);
    let entries_start = box.payload_start + 12;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;

    track.stsz_constant_size = const_size;
    track.stsz_sample_count = count;
    track.stsz_field_size = 32;
    if const_size == 0 {
        guard count_i64 <= avail / 4 else {
            return false;
        }
        track.stsz_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * 4 };
    } else {
        track.stsz_entries = Mp4Span { .. };
    }
    return true;
}

fn mp4_parse_stz2(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    guard box.payload_start >= 0 && box.end <= src.len && box.end - box.payload_start >= 12 else {
        return false;
    }
    let field_size = src[box.payload_start + 7];
    guard field_size == 4 || field_size == 8 || field_size == 16 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 8);
    let entries_start = box.payload_start + 12;
    let avail = box.end - entries_start;
    let count_i64: i64 = count;

    var needed: i64 = 0;
    if field_size == 16 {
        guard count_i64 <= avail / 2 else {
            return false;
        }
        needed = count_i64 * 2;
    } else if field_size == 8 {
        guard count_i64 <= avail else {
            return false;
        }
        needed = count_i64;
    } else {
        let pairs = (count_i64 + 1) / 2;
        guard pairs <= avail else {
            return false;
        }
        needed = pairs;
    }

    track.stsz_constant_size = 0;
    track.stsz_sample_count = count;
    track.stsz_field_size = field_size;
    track.stsz_entries = Mp4Span { start: entries_start, end: entries_start + needed };
    return true;
}

fn mp4_parse_stco(src: const u8[:], box: Mp4Box, is_64: bool, track: Mp4AudioTrack&) -> bool {
    guard box.end - box.payload_start >= 8 else {
        return false;
    }
    let count = mp4_read_be_u32(src, box.payload_start + 4);
    let entries_start = box.payload_start + 8;
    let avail = box.end - entries_start;
    let stride:    i64 = if is_64 { 8 } else { 4 };
    let count_i64: i64 = count;
    guard count_i64 <= avail / stride else {
        return false;
    }
    track.stco_entries = Mp4Span { start: entries_start, end: entries_start + count_i64 * stride };
    track.stco_count = count;
    track.stco_is_64 = is_64;
    return true;
}

fn mp4_parse_stbl(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_STSD {
            guard mp4_parse_stsd(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STTS {
            guard mp4_parse_stts(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STSC {
            guard mp4_parse_stsc(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STSZ {
            guard mp4_parse_stsz(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STZ2 {
            guard mp4_parse_stz2(src, child, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_STCO {
            guard mp4_parse_stco(src, child, false, track) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_CO64 {
            guard mp4_parse_stco(src, child, true, track) else {
                return false;
            }
        }
        p = child.end;
    }
    return true;
}

fn mp4_parse_tkhd(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE else {
        return false;
    }
    let ver = src[box.payload_start];
    if ver == 0 {
        guard p_len >= 24 else {
            return false;
        }
        track.track_id = mp4_read_be_u32(src, box.payload_start + 12);
        return true;
    }
    if ver == 1 {
        guard p_len >= 36 else {
            return false;
        }
        track.track_id = mp4_read_be_u32(src, box.payload_start + 20);
        return true;
    }
    return false;
}

fn mp4_read_versioned_timescale_duration(src: const u8[:], box: Mp4Box) -> u32, u64, bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE else {
        return 0, 0, false;
    }
    let ver = src[box.payload_start];
    if ver == 0 {
        guard p_len >= 20 else {
            return 0, 0, false;
        }
        return mp4_read_be_u32(src, box.payload_start + 12),
            mp4_read_be_u32(src, box.payload_start + 16),
            true;
    }
    if ver == 1 {
        guard p_len >= 32 else {
            return 0, 0, false;
        }
        return mp4_read_be_u32(src, box.payload_start + 20),
            mp4_read_be_u64(src, box.payload_start + 24),
            true;
    }
    return 0, 0, false;
}

fn mp4_parse_mdhd(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    let ts, dur, ok = mp4_read_versioned_timescale_duration(src, box);
    guard ok else {
        return false;
    }
    track.timescale = ts;
    track.duration = dur;
    return true;
}

fn mp4_parse_hdlr(src: const u8[:], box: Mp4Box) -> u32, bool {
    let p_len = box.end - box.payload_start;
    guard p_len >= 24 else {
        return 0, false;
    }
    return mp4_read_be_u32(src, box.payload_start + 8), true;
}

fn mp4_parse_minf(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool {
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_STBL {
            guard mp4_parse_stbl(src, child, track) else {
                return false;
            }
        }
        p = child.end;
    }
    return true;
}

fn mp4_parse_mdia(src: const u8[:], box: Mp4Box, track: Mp4AudioTrack&) -> bool, bool {
    var is_sound = false;
    var has_hdlr = false;
    var has_minf = false;
    var minf_box = Mp4Box { .. };

    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false, false;
        }
        if child.box_type == MP4_BOX_MDHD {
            guard mp4_parse_mdhd(src, child, track) else {
                return false, false;
            }
        } else if child.box_type == MP4_BOX_HDLR {
            let htype, ok_h = mp4_parse_hdlr(src, child);
            guard ok_h else {
                return false, false;
            }
            has_hdlr = true;
            is_sound = htype == MP4_HANDLER_SOUN;
        } else if child.box_type == MP4_BOX_MINF {
            has_minf = true;
            minf_box = child;
        }
        p = child.end;
    }

    guard has_hdlr else {
        return false, false;
    }
    if !is_sound {
        return false, true;
    }
    if has_minf {
        guard mp4_parse_minf(src, minf_box, track) else {
            return false, false;
        }
    }
    return true, true;
}

fn mp4_parse_trak(src: const u8[:], box: Mp4Box) -> Mp4AudioTrack, bool, bool {
    var track = Mp4AudioTrack { .. };
    var is_sound = false;
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return Mp4AudioTrack { .. }, false, false;
        }
        if child.box_type == MP4_BOX_TKHD {
            guard mp4_parse_tkhd(src, child, track) else {
                return Mp4AudioTrack { .. }, false, false;
            }
        } else if child.box_type == MP4_BOX_MDIA {
            let snd, ok_mdia = mp4_parse_mdia(src, child, track);
            guard ok_mdia else {
                return Mp4AudioTrack { .. }, false, false;
            }
            is_sound = snd;
        }
        p = child.end;
    }
    if is_sound {
        track.found = true;
    }
    return track, is_sound, true;
}

fn mp4_parse_mvhd(src: const u8[:], box: Mp4Box, info: Mp4ContainerInfo&) -> bool {
    let ts, dur, ok = mp4_read_versioned_timescale_duration(src, box);
    guard ok else {
        return false;
    }
    info.movie_timescale = ts;
    info.movie_duration = dur;
    return true;
}

fn mp4_parse_mvex(src: const u8[:], box: Mp4Box, trexs: Mp4Trex[..8]&) -> bool {
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_TREX {
            guard child.end - child.payload_start >= 24 else {
                return false;
            }
            if trexs.len < trexs.cap {
                let ps = child.payload_start;
                trexs.push(
                    Mp4Trex {
                        track_id:         mp4_read_be_u32(src, ps + 4),
                        default_desc_idx: mp4_read_be_u32(src, ps + 8),
                        default_duration: mp4_read_be_u32(src, ps + 12),
                        default_size:     mp4_read_be_u32(src, ps + 16),
                        default_flags:    mp4_read_be_u32(src, ps + 20),
                    },
                );
            }
        }
        p = child.end;
    }
    return true;
}

fn mp4_apply_trex(trexs: const Mp4Trex[:], track: Mp4AudioTrack&) {
    guard track.found else {
        return;
    }
    for &t in trexs {
        if t.track_id == track.track_id {
            track.trex_default_desc_idx = t.default_desc_idx;
            track.trex_default_duration = t.default_duration;
            track.trex_default_size = t.default_size;
            track.trex_default_flags = t.default_flags;
            track.has_trex = true;
            track.is_fragmented = true;
            return;
        }
    }
}

fn mp4_track_priority(trk: const Mp4AudioTrack&) -> i64 {
    var score: i64 = 0;
    if trk.found {
        score += 1;
    }
    if !trk.is_encrypted {
        score += 16;
    }
    if trk.codec != Mp4AudioCodec.Unknown {
        score += 2;
    }
    if trk.asc.valid || trk.dops.valid || trk.flac.valid || trk.alac.valid || trk.ac3.valid || trk.pcm.valid || trk.adpcm.valid {
        score += 4;
    }
    if trk.stsz_sample_count > 0 {
        score += 8;
    }
    return score;
}

fn mp4_parse_moov(src: const u8[:], box: Mp4Box, info: Mp4ContainerInfo&) -> bool {
    var trexs: Mp4Trex[..8] = [];
    var p = box.payload_start;
    while p < box.end {
        let child, st = mp4_next_box(src, p, box.end, false);
        guard st.ok() else {
            return false;
        }
        if child.box_type == MP4_BOX_MVHD {
            guard mp4_parse_mvhd(src, child, info) else {
                return false;
            }
        } else if child.box_type == MP4_BOX_TRAK {
            let trk, is_snd, ok_trk = mp4_parse_trak(src, child);
            guard ok_trk else {
                return false;
            }
            if is_snd {
                if !info.audio.found || mp4_track_priority(trk) > mp4_track_priority(info.audio) {
                    info.audio = trk;
                }
            }
        } else if child.box_type == MP4_BOX_MVEX {
            guard mp4_parse_mvex(src, child, trexs) else {
                return false;
            }
        }
        p = child.end;
    }
    mp4_apply_trex(trexs, info.audio);
    info.has_moov = true;
    info.moov_end = box.end;
    return true;
}

// Parses top-level ISO BMFF boxes in `src`, discovering `ftyp`/`styp`, `moov`
// audio track metadata (`mp4a` + `esds`/`AudioSpecificConfig`), `stbl` spans,
// `mvex/trex` defaults, `moof`, and `mdat` bounds.
//
// Example:
//   let info, st = kometa::mp4_parse(m4a_bytes);
//   if st.ok() && info.audio.is_aac() {
//       // info.audio.asc.sample_rate, info.audio.asc_bytes()
//   }
fn mp4_parse(src: const u8[:]) -> Mp4ContainerInfo, Mp4Status {
    guard src.len > 0 else {
        return Mp4ContainerInfo { .. }, Mp4Status.NeedMore;
    }
    var info = Mp4ContainerInfo { .. };
    var pos: i64 = 0;
    var recognized = false;

    let src_len = src.len;
    while pos < src_len {
        let box, st = mp4_next_box(src, pos, src.len, true);
        if st == Mp4Status.End {
            break;
        }
        if !st.ok() {
            let rej = if st == Mp4Status.Invalid {
                Mp4RejectReason.InvalidContainer
            } else {
                Mp4RejectReason.None
            };
            return Mp4ContainerInfo { reject_reason: rej, .. }, st;
        }
        if box.box_type == MP4_BOX_FTYP || box.box_type == MP4_BOX_STYP {
            let ftyp, ok = mp4_parse_ftyp_box(src, box);
            guard ok else {
                return Mp4ContainerInfo { reject_reason: Mp4RejectReason.InvalidContainer, .. }, Mp4Status.Invalid;
            }
            info.ftyp = ftyp;
            recognized = true;
        } else if box.box_type == MP4_BOX_MOOV {
            guard mp4_parse_moov(src, box, info) else {
                return Mp4ContainerInfo { reject_reason: Mp4RejectReason.InvalidContainer, .. }, Mp4Status.Invalid;
            }
            recognized = true;
        } else if box.box_type == MP4_BOX_MOOF {
            info.has_moof = true;
            if info.audio.found {
                info.audio.is_fragmented = true;
            }
            recognized = true;
        } else if box.box_type == MP4_BOX_MDAT {
            info.has_mdat = true;
            info.mdat_span = box.payload_span();
            recognized = true;
        } else if box.box_type == MP4_BOX_SIDX {
            recognized = true;
        }
        pos = box.end;
    }

    guard recognized else {
        return Mp4ContainerInfo { reject_reason: Mp4RejectReason.InvalidContainer, .. }, Mp4Status.Invalid;
    }
    if info.has_moov {
        if info.audio.found && info.audio.is_encrypted {
            info.reject_reason = Mp4RejectReason.DrmProtected;
        } else if !info.audio.found || info.audio.codec == Mp4AudioCodec.Unknown {
            info.reject_reason = Mp4RejectReason.UnsupportedCodec;
        }
    }
    return info, Mp4Status.Ok;
}

// Opens a zero-allocation `Mp4SampleCursor` from parsed `Mp4ContainerInfo`.
// Selects `stbl` table playback for regular `.m4a`/`.mp4` or `moof`/`mdat`
// iteration for fragmented MP4. Rejects DRM-protected tracks.
//
// Example:
//   var cur, ok = kometa::mp4_open_samples(src, info);
//   assert(ok);
fn mp4_open_samples(src: const u8[:], info: const Mp4ContainerInfo&) -> Mp4SampleCursor, bool {
    guard src.len >= 0 && !info.audio.is_encrypted else {
        return Mp4SampleCursor { .. }, false;
    }
    let trk .= info.audio;
    if trk.found && trk.stsz_sample_count > 0 {
        guard trk.stsc_count > 0 && trk.stco_count > 0 else {
            return Mp4SampleCursor { .. }, false;
        }
        var qt_pkt_samples: u32 = 0;
        var qt_pkt_bytes:   i64 = 0;
        if trk.codec == Mp4AudioCodec.Adpcm && trk.adpcm.valid
            && trk.adpcm.encoding != Mp4AdpcmEncoding.ImaQt
            && trk.stsz_constant_size == 1
            && trk.adpcm.samples_per_block > 1
            && trk.adpcm.block_align > 0 {
            qt_pkt_samples = trk.adpcm.samples_per_block;
            qt_pkt_bytes = trk.adpcm.block_align;
        }
        return Mp4SampleCursor {
            kind:            Mp4CursorKind.Table,
            track_id:        trk.track_id,
            timescale:       trk.timescale,
            stts_entries:    trk.stts_entries,
            stts_count:      trk.stts_count,
            stsc_entries:    trk.stsc_entries,
            stsc_count:      trk.stsc_count,
            stsz_entries:    trk.stsz_entries,
            stsz_const_size: trk.stsz_constant_size,
            stsz_count:      trk.stsz_sample_count,
            stsz_field_size: trk.stsz_field_size,
            stco_entries:    trk.stco_entries,
            stco_count:      trk.stco_count,
            stco_is_64:      trk.stco_is_64,
            qt_pkt_samples:  qt_pkt_samples,
            qt_pkt_bytes:    qt_pkt_bytes,
            ..
        }, true;
    }

    if info.has_moof {
        return Mp4SampleCursor {
            kind:           Mp4CursorKind.Fragment,
            track_id:       if trk.found { trk.track_id } else { 0 },
            timescale:      trk.timescale,
            trex_def_desc:  trk.trex_default_desc_idx,
            trex_def_dur:   trk.trex_default_duration,
            trex_def_size:  trk.trex_default_size,
            trex_def_flags: trk.trex_default_flags,
            ..
        }, true;
    }

    if trk.found {
        return Mp4SampleCursor {
            kind:     Mp4CursorKind.Table,
            done:     true,
            track_id: trk.track_id,
            ..
        }, true;
    }

    return Mp4SampleCursor { .. }, false;
}

// Opens a fragment cursor over an HLS `.m4s` media segment using `track`
// metadata (`track_id`, `timescale`, and `trex` defaults) from an init segment.
// Pass an empty `Mp4AudioTrack {}` (`track_id == 0`) to demux the first `traf`.
//
// Example:
//   var cur, ok = kometa::mp4_open_fragment_cursor(seg_bytes, init_info.audio);
//   assert(ok);
fn mp4_open_fragment_cursor(seg: const u8[:], track: const Mp4AudioTrack&) -> Mp4SampleCursor, bool {
    guard seg.len > 0 else {
        return Mp4SampleCursor { .. }, false;
    }
    return Mp4SampleCursor {
        kind:           Mp4CursorKind.Fragment,
        track_id:       if track.found { track.track_id } else { 0 },
        timescale:      track.timescale,
        trex_def_desc:  if track.found { track.trex_default_desc_idx } else { 1 },
        trex_def_dur:   track.trex_default_duration,
        trex_def_size:  track.trex_default_size,
        trex_def_flags: track.trex_default_flags,
        ..
    }, true;
}

checkfree fn mp4_table_advance_chunk_ext(cur: Mp4SampleCursor&, src: const u8[:], payload_extent: i64) -> bool {
    guard cur.chunk_idx < cur.stco_count else {
        return false;
    }
    cur.chunk_idx += 1;

    if cur.chunk_idx == 1 || (cur.stsc_idx + 1 < cur.stsc_count && cur.chunk_idx >= cur.stsc_next_chunk) {
        if cur.chunk_idx > 1 {
            cur.stsc_idx += 1;
        }
        guard cur.stsc_idx < cur.stsc_count else {
            return false;
        }
        let rec_off = cur.stsc_entries.start + (cur.stsc_idx as! i64) * 12;
        guard rec_off >= 0 && rec_off <= cur.stsc_entries.end - 12 else {
            return false;
        }
        let first_chunk = mp4_read_be_u32(src, rec_off);
        let samples_pc = mp4_read_be_u32(src, rec_off + 4);
        let desc_idx = mp4_read_be_u32(src, rec_off + 8);
        guard first_chunk > 0 && first_chunk <= cur.chunk_idx && samples_pc > 0 else {
            return false;
        }
        cur.stsc_samples_pc = samples_pc;
        cur.stsc_desc_idx = desc_idx;

        if cur.stsc_idx + 1 < cur.stsc_count {
            let next_off = rec_off + 12;
            let nf = mp4_read_be_u32(src, next_off);
            guard nf > first_chunk else {
                return false;
            }
            cur.stsc_next_chunk = nf;
        }
    }

    cur.stsc_chunk_rem = cur.stsc_samples_pc;
    let c_idx: i64 = cur.chunk_idx - 1;
    if cur.stco_is_64 {
        let off_pos = cur.stco_entries.start + c_idx * 8;
        guard off_pos >= 0 && off_pos <= cur.stco_entries.end - 8 else {
            return false;
        }
        let off_u64 = mp4_read_be_u64(src, off_pos);
        guard off_u64 <= MP4_MAX_I64_U64 else {
            return false;
        }
        cur.cur_byte_offset = off_u64 as! i64;
    } else {
        let off_pos = cur.stco_entries.start + c_idx * 4;
        guard off_pos >= 0 && off_pos <= cur.stco_entries.end - 4 else {
            return false;
        }
        cur.cur_byte_offset = mp4_read_be_u32(src, off_pos);
    }
    guard cur.cur_byte_offset >= 0 && cur.cur_byte_offset <= payload_extent else {
        return false;
    }
    return true;
}

checkfree fn mp4_table_read_size(cur: const Mp4SampleCursor&, src: const u8[:]) -> i64, bool {
    if cur.stsz_const_size != 0 {
        return cur.stsz_const_size, true;
    }
    let idx: i64 = cur.sample_idx;
    if cur.stsz_field_size == 32 {
        let off = cur.stsz_entries.start + idx * 4;
        guard off >= 0 && off <= cur.stsz_entries.end - 4 && off <= src.len - 4 else {
            return 0, false;
        }
        return mp4_read_be_u32(src, off), true;
    }
    if cur.stsz_field_size == 16 {
        let off = cur.stsz_entries.start + idx * 2;
        guard off >= 0 && off <= cur.stsz_entries.end - 2 && off <= src.len - 2 else {
            return 0, false;
        }
        return mp4_read_be_u16(src, off), true;
    }
    if cur.stsz_field_size == 8 {
        let off = cur.stsz_entries.start + idx;
        guard off >= 0 && off < cur.stsz_entries.end && off < src.len else {
            return 0, false;
        }
        return src[off], true;
    }
    if cur.stsz_field_size == 4 {
        let off = cur.stsz_entries.start + (idx / 2);
        guard off >= 0 && off < cur.stsz_entries.end && off < src.len else {
            return 0, false;
        }
        let b = src[off];
        let nib = if (idx & 1) == 0 { (b >> 4) & 0x0F } else { b & 0x0F };
        return nib, true;
    }
    return 0, false;
}

checkfree fn mp4_table_next_duration(cur: Mp4SampleCursor&, src: const u8[:]) -> u32, bool {
    if cur.stts_count == 0 {
        return 0, true;
    }
    while cur.stts_rem == 0 {
        guard cur.stts_idx < cur.stts_count else {
            return 0, true;
        }
        let off = cur.stts_entries.start + (cur.stts_idx as! i64) * 8;
        guard off >= 0 && off <= cur.stts_entries.end - 8 && off <= src.len - 8 else {
            return 0, false;
        }
        cur.stts_rem = mp4_read_be_u32(src, off);
        cur.stts_delta = mp4_read_be_u32(src, off + 4);
        cur.stts_idx += 1;
    }
    cur.stts_rem -= 1;
    return cur.stts_delta, true;
}

checkfree fn mp4_step_table_ext(cur: Mp4SampleCursor&, src: const u8[:], payload_extent: i64) -> Mp4Sample, Mp4Status {
    if cur.sample_idx >= cur.stsz_count {
        cur.done = true;
        return Mp4Sample { .. }, Mp4Status.End;
    }
    if cur.stsc_chunk_rem == 0 {
        guard mp4_table_advance_chunk_ext(cur, src, payload_extent) else {
            return Mp4Sample { .. }, Mp4Status.Invalid;
        }
    }
    if cur.qt_pkt_samples > 1 && cur.qt_pkt_bytes > 0 && cur.stsz_const_size == 1 {
        let avail_chunk = cur.stsc_chunk_rem;
        let avail_tot = cur.stsz_count - cur.sample_idx;
        let take_u32 = if avail_chunk < avail_tot { min(cur.qt_pkt_samples, avail_chunk) } else { min(cur.qt_pkt_samples, avail_tot) };
        let avail_bytes = payload_extent - cur.cur_byte_offset;
        guard take_u32 > 0 && avail_bytes > 0 else {
            return Mp4Sample { .. }, Mp4Status.Invalid;
        }
        var sz: i64 = 0;
        if take_u32 == cur.qt_pkt_samples {
            guard cur.qt_pkt_bytes <= avail_bytes else {
                return Mp4Sample { .. }, Mp4Status.Invalid;
            }
            sz = cur.qt_pkt_bytes;
        } else {
            sz = min(cur.qt_pkt_bytes, avail_bytes);
        }
        var dur_acc: i64 = 0;
        if cur.stts_rem >= take_u32 {
            cur.stts_rem -= take_u32;
            let u_d: i64 = (take_u32 as i64) * cur.stts_delta;
            dur_acc = u_d;
        } else {
            for _ in 0..(take_u32 as! i64) {
                let d, ok_d = mp4_table_next_duration(cur, src);
                guard ok_d else {
                    return Mp4Sample { .. }, Mp4Status.Invalid;
                }
                let d_i64: i64 = d;
                dur_acc = if d_i64 <= 0x7FFF_FFFF_FFFF_FFFF - dur_acc {
                    dur_acc + d_i64
                } else {
                    0x7FFF_FFFF_FFFF_FFFF
                };
            }
        }
        let sample = Mp4Sample {
            data:       Mp4Span { start: cur.cur_byte_offset, end: cur.cur_byte_offset + sz },
            dts:        cur.dts,
            duration:   if dur_acc <= 0xFFFF_FFFF { dur_acc as! u32 } else { 0xFFFF_FFFF },
            pts_offset: 0,
            sample_idx: cur.sample_idx,
            desc_index: cur.stsc_desc_idx,
            flags:      0,
        };
        cur.cur_byte_offset += sz;
        cur.stsc_chunk_rem -= take_u32;
        cur.dts += dur_acc as u64;
        cur.sample_idx += take_u32;
        return sample, Mp4Status.Ok;
    }
    let sz, ok_sz = mp4_table_read_size(cur, src);
    guard ok_sz && sz >= 0 && sz <= payload_extent - cur.cur_byte_offset else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }
    let dur, ok_dur = mp4_table_next_duration(cur, src);
    guard ok_dur else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }

    let sample = Mp4Sample {
        data:       Mp4Span { start: cur.cur_byte_offset, end: cur.cur_byte_offset + sz },
        dts:        cur.dts,
        duration:   dur,
        pts_offset: 0,
        sample_idx: cur.sample_idx,
        desc_index: cur.stsc_desc_idx,
        flags:      0,
    };
    cur.cur_byte_offset += sz;
    cur.stsc_chunk_rem -= 1;
    cur.dts += dur;
    cur.sample_idx += 1;
    return sample, Mp4Status.Ok;
}

fn mp4_parse_tfhd(src: const u8[:], box: Mp4Box) -> Mp4Tfhd, bool {
    let p_len = box.end - box.payload_start;
    guard p_len >= 8 else {
        return Mp4Tfhd { .. }, false;
    }
    let flags = mp4_read_be_u32(src, box.payload_start) & 0x00FF_FFFF;
    var out = Mp4Tfhd {
        track_id: mp4_read_be_u32(src, box.payload_start + 4),
        flags:    flags,
        ..
    };
    var p = box.payload_start + 8;

    if (flags & MP4_TFHD_BASE_DATA_OFFSET) != 0 {
        guard box.end - p >= 8 else {
            return Mp4Tfhd { .. }, false;
        }
        let off_u64 = mp4_read_be_u64(src, p);
        guard off_u64 <= MP4_MAX_I64_U64 else {
            return Mp4Tfhd { .. }, false;
        }
        out.base_data_offset = off_u64 as! i64;
        out.has_base_offset = true;
        p += 8;
    }
    if (flags & MP4_TFHD_SAMPLE_DESC_INDEX) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.desc_idx = mp4_read_be_u32(src, p);
        out.has_desc_idx = true;
        p += 4;
    }
    if (flags & MP4_TFHD_DEFAULT_DURATION) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.default_duration = mp4_read_be_u32(src, p);
        out.has_def_dur = true;
        p += 4;
    }
    if (flags & MP4_TFHD_DEFAULT_SIZE) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.default_size = mp4_read_be_u32(src, p);
        out.has_def_size = true;
        p += 4;
    }
    if (flags & MP4_TFHD_DEFAULT_FLAGS) != 0 {
        guard box.end - p >= 4 else {
            return Mp4Tfhd { .. }, false;
        }
        out.default_flags = mp4_read_be_u32(src, p);
        out.has_def_flags = true;
    }
    return out, true;
}

fn mp4_parse_tfdt(src: const u8[:], box: Mp4Box) -> u64, bool {
    let p_len = box.end - box.payload_start;
    guard box.payload_start >= 0 && box.end <= src.len && p_len >= MP4_FULLBOX_HEADER_SIZE else {
        return 0, false;
    }
    let ver = src[box.payload_start];
    if ver == 0 {
        guard p_len >= 8 else {
            return 0, false;
        }
        return mp4_read_be_u32(src, box.payload_start + 4), true;
    }
    if ver == 1 {
        guard p_len >= 12 else {
            return 0, false;
        }
        return mp4_read_be_u64(src, box.payload_start + 4), true;
    }
    return 0, false;
}

fn mp4_enter_traf(cur: Mp4SampleCursor&, src: const u8[:], traf_box: Mp4Box) -> bool, bool {
    var has_tfhd = false;
    var tfhd = Mp4Tfhd { .. };
    var has_tfdt = false;
    var tfdt_box = Mp4Box { .. };

    var p = traf_box.payload_start;
    while p < traf_box.end {
        let child, st = mp4_next_box(src, p, traf_box.end, false);
        guard st.ok() else {
            return false, false;
        }
        if child.box_type == MP4_BOX_TFHD {
            let parsed, ok = mp4_parse_tfhd(src, child);
            guard ok else {
                return false, false;
            }
            tfhd = parsed;
            has_tfhd = true;
        } else if child.box_type == MP4_BOX_TFDT {
            let _, ok = mp4_parse_tfdt(src, child);
            guard ok else {
                return false, false;
            }
            tfdt_box = child;
            has_tfdt = true;
        }
        p = child.end;
    }

    guard has_tfhd else {
        return false, false;
    }
    if cur.track_id != 0 && tfhd.track_id != cur.track_id {
        return false, true;
    }
    if cur.track_id == 0 && tfhd.track_id != 0 {
        cur.track_id = tfhd.track_id;
    }

    cur.base_data_offset = if tfhd.has_base_offset { tfhd.base_data_offset } else { cur.cur_moof_start };
    cur.data_cursor_off = cur.base_data_offset;
    cur.tfhd_desc_idx = if tfhd.has_desc_idx { tfhd.desc_idx } else { cur.trex_def_desc };
    cur.tfhd_def_dur = if tfhd.has_def_dur { tfhd.default_duration } else { cur.trex_def_dur };
    cur.tfhd_def_size = if tfhd.has_def_size { tfhd.default_size } else { cur.trex_def_size };
    cur.tfhd_def_flags = if tfhd.has_def_flags { tfhd.default_flags } else { cur.trex_def_flags };
    if has_tfdt {
        let base_dts, ok = mp4_parse_tfdt(src, tfdt_box);
        guard ok else {
            return false, false;
        }
        cur.dts = base_dts;
    }
    cur.cur_traf_end = traf_box.end;
    cur.trun_scan_pos = traf_box.payload_start;
    cur.in_traf = true;
    return true, true;
}

fn mp4_enter_trun(cur: Mp4SampleCursor&, src: const u8[:], trun_box: Mp4Box) -> bool {
    let p_len = trun_box.end - trun_box.payload_start;
    guard trun_box.payload_start >= 0 && trun_box.end <= src.len && p_len >= 8 else {
        return false;
    }
    let ver = src[trun_box.payload_start];
    let flags = mp4_read_be_u32(src, trun_box.payload_start) & 0x00FF_FFFF;
    let sample_count = mp4_read_be_u32(src, trun_box.payload_start + 4);
    var p = trun_box.payload_start + 8;

    if (flags & MP4_TRUN_DATA_OFFSET) != 0 {
        guard trun_box.end - p >= 4 else {
            return false;
        }
        let rel_off: i64 = mp4_read_be_i32(src, p);
        p += 4;
        if rel_off < 0 {
            guard cur.base_data_offset >= -rel_off else {
                return false;
            }
            let target = cur.base_data_offset + rel_off;
            guard target <= src.len else {
                return false;
            }
            cur.data_cursor_off = target;
        } else {
            guard cur.base_data_offset >= 0 && cur.base_data_offset <= src.len && rel_off <= src.len - cur.base_data_offset else {
                return false;
            }
            cur.data_cursor_off = cur.base_data_offset + rel_off;
        }
    }

    var first_flags = cur.tfhd_def_flags;
    if (flags & MP4_TRUN_FIRST_SAMPLE_FLAGS) != 0 {
        guard trun_box.end - p >= 4 else {
            return false;
        }
        first_flags = mp4_read_be_u32(src, p);
        p += 4;
    }

    var stride: i64 = 0;
    if (flags & MP4_TRUN_SAMPLE_DURATION) != 0 { stride += 4; }
    if (flags & MP4_TRUN_SAMPLE_SIZE) != 0 { stride += 4; }
    if (flags & MP4_TRUN_SAMPLE_FLAGS) != 0 { stride += 4; }
    if (flags & MP4_TRUN_SAMPLE_CTO) != 0 { stride += 4; }

    let count_i64: i64 = sample_count;
    let avail = trun_box.end - p;
    guard stride == 0 || count_i64 <= avail / stride else {
        return false;
    }
    if (flags & MP4_TRUN_SAMPLE_SIZE) == 0 && cur.tfhd_def_size == 0 && sample_count > 0 {
        return false;
    }

    cur.trun_entries = Mp4Span { start: p, end: p + count_i64 * stride };
    cur.trun_flags = flags;
    cur.trun_version = ver;
    cur.trun_first_flags = first_flags;
    cur.trun_idx = 0;
    cur.trun_count = sample_count;
    cur.trun_stride = stride;
    cur.in_trun = sample_count > 0;
    return true;
}

checkfree fn mp4_emit_trun_sample(cur: Mp4SampleCursor&, src: const u8[:]) -> Mp4Sample, Mp4Status {
    let trun_idx_i64: i64 = cur.trun_idx;
    var p = cur.trun_entries.start + trun_idx_i64 * cur.trun_stride;
    guard p >= 0 && p + cur.trun_stride <= cur.trun_entries.end && p + cur.trun_stride <= src.len else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }

    var dur = cur.tfhd_def_dur;
    if (cur.trun_flags & MP4_TRUN_SAMPLE_DURATION) != 0 {
        dur = mp4_read_be_u32(src, p);
        p += 4;
    }
    var sz_u32 = cur.tfhd_def_size;
    if (cur.trun_flags & MP4_TRUN_SAMPLE_SIZE) != 0 {
        sz_u32 = mp4_read_be_u32(src, p);
        p += 4;
    }
    var sflags = if cur.trun_idx == 0 && (cur.trun_flags & MP4_TRUN_FIRST_SAMPLE_FLAGS) != 0 {
        cur.trun_first_flags
    } else {
        cur.tfhd_def_flags
    };
    if (cur.trun_flags & MP4_TRUN_SAMPLE_FLAGS) != 0 {
        sflags = mp4_read_be_u32(src, p);
        p += 4;
    }
    var pts_off: i32 = 0;
    if (cur.trun_flags & MP4_TRUN_SAMPLE_CTO) != 0 {
        if cur.trun_version == 0 {
            let cto_u = mp4_read_be_u32(src, p);
            guard cto_u <= 0x7FFF_FFFF else {
                return Mp4Sample { .. }, Mp4Status.Invalid;
            }
            pts_off = cto_u as! i32;
        } else {
            pts_off = mp4_read_be_i32(src, p);
        }
    }

    let sz: i64 = sz_u32;
    guard cur.data_cursor_off >= 0 && sz <= src.len - cur.data_cursor_off else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }

    let sample = Mp4Sample {
        data:       Mp4Span { start: cur.data_cursor_off, end: cur.data_cursor_off + sz },
        dts:        cur.dts,
        duration:   dur,
        pts_offset: pts_off,
        sample_idx: cur.sample_idx,
        desc_index: cur.tfhd_desc_idx,
        flags:      sflags,
    };
    cur.data_cursor_off += sz;
    cur.dts += dur;
    cur.sample_idx += 1;
    cur.trun_idx += 1;
    if cur.trun_idx >= cur.trun_count {
        cur.in_trun = false;
    }
    return sample, Mp4Status.Ok;
}

fn mp4_step_fragment(cur: Mp4SampleCursor&, src: const u8[:]) -> Mp4Sample, Mp4Status {
    loop {
        if cur.in_trun {
            return mp4_emit_trun_sample(cur, src);
        }
        if cur.in_traf {
            let child, st = mp4_next_box(src, cur.trun_scan_pos, cur.cur_traf_end, false);
            if st == Mp4Status.End {
                cur.in_traf = false;
                continue;
            }
            guard st.ok() else {
                return Mp4Sample { .. }, st;
            }
            cur.trun_scan_pos = child.end;
            if child.box_type == MP4_BOX_TRUN {
                guard mp4_enter_trun(cur, src, child) else {
                    return Mp4Sample { .. }, Mp4Status.Invalid;
                }
            }
            continue;
        }
        if cur.in_moof {
            let child, st = mp4_next_box(src, cur.traf_scan_pos, cur.cur_moof_end, false);
            if st == Mp4Status.End {
                cur.in_moof = false;
                continue;
            }
            guard st.ok() else {
                return Mp4Sample { .. }, st;
            }
            cur.traf_scan_pos = child.end;
            if child.box_type == MP4_BOX_TRAF {
                let _, ok = mp4_enter_traf(cur, src, child);
                guard ok else {
                    return Mp4Sample { .. }, Mp4Status.Invalid;
                }
            }
            continue;
        }

        let top, st = mp4_next_box(src, cur.moof_scan_pos, src.len, true);
        if st == Mp4Status.End {
            cur.done = true;
            return Mp4Sample { .. }, Mp4Status.End;
        }
        guard st.ok() else {
            return Mp4Sample { .. }, st;
        }
        cur.moof_scan_pos = top.end;
        if top.box_type == MP4_BOX_MOOF {
            cur.cur_moof_start = top.offset;
            cur.cur_moof_end = top.end;
            cur.traf_scan_pos = top.payload_start;
            cur.in_moof = true;
        }
    }
}

fn mp4_next_bounded(cur: Mp4SampleCursor&, src: const u8[:], payload_extent: i64) -> Mp4Sample, Mp4Status {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    if cur.done || cur.kind == Mp4CursorKind.None {
        committed = true;
        return Mp4Sample { .. }, Mp4Status.End;
    }

    if cur.kind == Mp4CursorKind.Table {
        let sample, st = mp4_step_table_ext(cur, src, payload_extent);
        if st == Mp4Status.Ok || st == Mp4Status.End {
            committed = true;
        }
        return sample, st;
    }

    let sample, st = mp4_step_fragment(cur, src);
    if st == Mp4Status.Ok || st == Mp4Status.End {
        committed = true;
    }
    return sample, st;
}

// Advances `cur` to the next audio sample in `src`, yielding a zero-copy
// `Mp4Sample` byte span (`data.slice(src)`) and timing metadata.
// Rolls `cur` back to its pre-call state on `NeedMore` or `Invalid`.
//
// Example:
//   loop {
//       let sample, st = cur.next(src);
//       if st == kometa::Mp4Status.End { break; }
//       guard st.ok() else { break; }
//       let raw_frame = sample.slice(src);
//   }
fn next(cur: Mp4SampleCursor&, src: const u8[:]) -> Mp4Sample, Mp4Status {
    return mp4_next_bounded(cur, src, src.len);
}

// Advances `cur` using isolated `moov`/`stbl` table bytes `table_src` for a file of
// total byte length `file_size`, returning file-offset spans in `[0, file_size]`.
//
// Example:
//   let sample, st = kometa::mp4_next_sample_in_file(cur, moov_buf, file_size);
fn mp4_next_sample_in_file(cur: Mp4SampleCursor&, table_src: const u8[:], file_size: i64) -> Mp4Sample, Mp4Status {
    guard file_size >= 0 else {
        return Mp4Sample { .. }, Mp4Status.Invalid;
    }
    return mp4_next_bounded(cur, table_src, file_size);
}

fn mp4_us_to_ticks(target_us: u64, timescale: u32) -> u64 {
    guard timescale > 0 else {
        return 0;
    }
    let ts: u64 = timescale;
    let sec = target_us / MP4_USEC_PER_SEC;
    let rem_us = target_us % MP4_USEC_PER_SEC;
    let rem_ticks = (rem_us * ts) / MP4_USEC_PER_SEC;
    let max_sec = (MP4_MAX_U64 - rem_ticks) / ts;
    if sec > max_sec {
        return MP4_MAX_U64;
    }
    return sec * ts + rem_ticks;
}

fn mp4_stts_step(cur_dts: u64&, target_ticks: u64, used_cnt: u32, delta: u32) -> u32, bool {
    let u64_cnt:   u64 = used_cnt;
    let u64_delta: u64 = delta;
    if u64_delta == 0 {
        if target_ticks == cur_dts {
            return 0, true;
        }
        return 0, false;
    }
    let diff = target_ticks - cur_dts;
    let in_run = diff / u64_delta;
    if in_run < u64_cnt {
        let off_run = in_run as! u32;
        cur_dts += in_run * u64_delta;
        return off_run, true;
    }
    cur_dts += u64_cnt * u64_delta;
    return 0, false;
}

fn mp4_seek_set_stts_sample(work: Mp4SampleCursor&, src: const u8[:], target_sample_idx: u32) -> bool {
    if work.stts_count == 0 {
        work.dts = 0;
        work.stts_idx = 0;
        work.stts_rem = 0;
        work.stts_delta = 0;
        return true;
    }
    let saved_dts = work.dts;
    var ok_seek = false;
    defer if !ok_seek { work.dts = saved_dts; }
    work.dts = 0;
    let stts_cnt_i64: i64 = work.stts_count;
    var s_idx: u32 = 0;
    for i in 0..stts_cnt_i64 {
        let off = work.stts_entries.start + i * 8;
        guard off >= 0 && off <= work.stts_entries.end - 8 && off <= src.len - 8 else {
            return false;
        }
        let cnt = mp4_read_be_u32(src, off);
        let delta = mp4_read_be_u32(src, off + 4);
        if cnt == 0 {
            continue;
        }
        if target_sample_idx - s_idx < cnt {
            let off_run = target_sample_idx - s_idx;
            let u64_off: u64 = off_run;
            work.dts += u64_off * delta;
            work.stts_idx = (i as! u32) + 1;
            work.stts_rem = cnt - off_run;
            work.stts_delta = delta;
            ok_seek = true;
            return true;
        }
        let u64_cnt: u64 = cnt;
        work.dts += u64_cnt * delta;
        s_idx += cnt;
    }
    return false;
}

fn mp4_seek_table_ticks_ext(work: Mp4SampleCursor&, src: const u8[:], target_ticks: u64, payload_extent: i64) -> bool {
    if work.stsz_count == 0 {
        work.done = true;
        return true;
    }

    var target_sample_idx: u32 = 0;
    var found = false;
    work.dts = 0;

    if work.stts_count == 0 {
        if target_ticks == 0 {
            target_sample_idx = 0;
            found = true;
        }
    } else {
        let stts_cnt_i64: i64 = work.stts_count;
        var s_idx: u32 = 0;
        for i in 0..stts_cnt_i64 {
            let off = work.stts_entries.start + i * 8;
            guard off >= 0 && off <= work.stts_entries.end - 8 && off <= src.len - 8 else {
                return false;
            }
            let cnt = mp4_read_be_u32(src, off);
            let delta = mp4_read_be_u32(src, off + 4);
            if cnt == 0 {
                continue;
            }
            let rem_samples = work.stsz_count - s_idx;
            let used_cnt = if cnt <= rem_samples { cnt } else { rem_samples };
            if used_cnt == 0 {
                break;
            }
            let off_run, hit = mp4_stts_step(work.dts, target_ticks, used_cnt, delta);
            if hit {
                target_sample_idx = s_idx + off_run;
                work.stts_idx = (i as! u32) + 1;
                work.stts_rem = cnt - off_run;
                work.stts_delta = delta;
                found = true;
                break;
            }
            s_idx += used_cnt;
            if s_idx >= work.stsz_count {
                break;
            }
        }
    }

    if !found || target_sample_idx >= work.stsz_count {
        work.sample_idx = work.stsz_count;
        work.done = true;
        return true;
    }

    var rem_in_stsc: i64 = target_sample_idx;
    let stsc_cnt_i64: i64 = work.stsc_count;
    var located_chunk = false;

    for i in 0..stsc_cnt_i64 {
        let rec_off = work.stsc_entries.start + i * 12;
        guard rec_off >= 0 && rec_off <= work.stsc_entries.end - 12 && rec_off <= src.len - 12 else {
            return false;
        }
        let first_chunk = mp4_read_be_u32(src, rec_off);
        let samples_pc = mp4_read_be_u32(src, rec_off + 4);
        let desc_idx = mp4_read_be_u32(src, rec_off + 8);
        guard first_chunk > 0 && samples_pc > 0 else {
            return false;
        }
        if i == 0 && first_chunk != 1 {
            return false;
        }

        var has_next_chunk = false;
        var next_first_chunk: u32 = 0;
        if i + 1 < stsc_cnt_i64 {
            let next_off = rec_off + 12;
            guard next_off <= work.stsc_entries.end - 12 && next_off <= src.len - 12 else {
                return false;
            }
            next_first_chunk = mp4_read_be_u32(src, next_off);
            guard next_first_chunk > first_chunk else {
                return false;
            }
            has_next_chunk = true;
        }

        guard first_chunk <= work.stco_count else {
            return false;
        }
        let stco_i64:      i64 = work.stco_count;
        let first_i64:     i64 = first_chunk;
        let next_i64:      i64 = next_first_chunk;
        let max_end_chunk: i64 = stco_i64 + 1;
        let end_chunk: i64 = if has_next_chunk {
            min(next_i64, max_end_chunk)
        } else {
            max_end_chunk
        };
        let chunks_in_run: i64 = end_chunk - first_i64;
        let spc_i64:       i64 = samples_pc;
        let rem_chunks:    i64 = rem_in_stsc / spc_i64;

        if chunks_in_run <= rem_chunks {
            rem_in_stsc -= chunks_in_run * spc_i64;
            continue;
        }

        let chunk_off_in_run = rem_chunks as! u32;
        let sample_in_chunk = (rem_in_stsc % spc_i64) as! u32;
        work.chunk_idx = first_chunk + chunk_off_in_run;
        work.stsc_idx = i as! u32;
        work.stsc_samples_pc = samples_pc;
        work.stsc_desc_idx = desc_idx;
        work.stsc_next_chunk = if i + 1 < stsc_cnt_i64 { next_first_chunk } else { 0 };
        work.stsc_chunk_rem = samples_pc - sample_in_chunk;

        let c_idx: i64 = work.chunk_idx - 1;
        if work.stco_is_64 {
            let off_pos = work.stco_entries.start + c_idx * 8;
            guard off_pos >= 0 && off_pos <= work.stco_entries.end - 8 && off_pos <= src.len - 8 else {
                return false;
            }
            let off_u64 = mp4_read_be_u64(src, off_pos);
            guard off_u64 <= MP4_MAX_I64_U64 else {
                return false;
            }
            work.cur_byte_offset = off_u64 as! i64;
        } else {
            let off_pos = work.stco_entries.start + c_idx * 4;
            guard off_pos >= 0 && off_pos <= work.stco_entries.end - 4 && off_pos <= src.len - 4 else {
                return false;
            }
            work.cur_byte_offset = mp4_read_be_u32(src, off_pos);
        }
        guard work.cur_byte_offset >= 0 && work.cur_byte_offset <= payload_extent else {
            return false;
        }

        let chunk_start_sample = target_sample_idx - sample_in_chunk;
        let sic_i64: i64 = sample_in_chunk;
        if work.qt_pkt_samples > 1 && work.qt_pkt_bytes > 0 && work.stsz_const_size == 1 {
            let blk_idx = sample_in_chunk / work.qt_pkt_samples;
            let aligned_sic = blk_idx * work.qt_pkt_samples;
            let blk_off_bytes = blk_idx * work.qt_pkt_bytes;
            guard blk_off_bytes <= payload_extent - work.cur_byte_offset else {
                return false;
            }
            work.cur_byte_offset += blk_off_bytes;
            let aligned_sample = chunk_start_sample + aligned_sic;
            if aligned_sample != target_sample_idx {
                guard mp4_seek_set_stts_sample(work, src, aligned_sample) else {
                    return false;
                }
            }
            work.sample_idx = aligned_sample;
            work.stsc_chunk_rem = samples_pc - aligned_sic;
            located_chunk = true;
            break;
        }
        if work.stsz_const_size != 0 {
            let csz: i64 = work.stsz_const_size;
            guard sic_i64 <= (payload_extent - work.cur_byte_offset) / csz else {
                return false;
            }
            work.cur_byte_offset += sic_i64 * csz;
        } else {
            for j in 0..sic_i64 {
                work.sample_idx = chunk_start_sample + (j as! u32);
                let sz, ok_sz = mp4_table_read_size(work, src);
                guard ok_sz && sz >= 0 && sz <= payload_extent - work.cur_byte_offset else {
                    return false;
                }
                work.cur_byte_offset += sz;
            }
        }
        work.sample_idx = target_sample_idx;
        let target_sz, ok_target_sz = mp4_table_read_size(work, src);
        guard ok_target_sz && target_sz >= 0 && target_sz <= payload_extent - work.cur_byte_offset else {
            return false;
        }
        located_chunk = true;
        break;
    }

    return located_chunk;
}

fn mp4_seek_frag_skip_const_trun(
    work:         Mp4SampleCursor&,
    src:          const u8[:],
    target_ticks: u64,
    best_cur:     Mp4SampleCursor&,
    best_dts:     u64&,
    best_end_dts: u64&,
    has_best:     bool&,
) -> bool, bool {
    guard work.in_trun && work.trun_stride == 0 else {
        return false, true;
    }
    if work.trun_idx >= work.trun_count || work.dts > target_ticks {
        return false, true;
    }
    let sz: i64 = work.tfhd_def_size;
    let rem = work.trun_count - work.trun_idx;
    let rem_i64: i64 = rem;
    let rem_u64: u64 = rem;
    guard rem > 0 else { return false, true; }
    guard work.data_cursor_off >= 0 && work.data_cursor_off <= src.len else {
        return true, false;
    }
    let avail_bytes = src.len - work.data_cursor_off;
    let dur: u64 = work.tfhd_def_dur;

    if dur == 0 {
        guard sz == 0 || rem_i64 <= avail_bytes / sz else {
            return true, false;
        }
        if !has_best || work.dts > best_dts {
            best_cur = work;
            best_dts = work.dts;
            best_end_dts = work.dts;
            has_best = true;
        }
        work.data_cursor_off += rem_i64 * sz;
        work.sample_idx += rem;
        work.trun_idx = work.trun_count;
        work.in_trun = false;
        return true, true;
    }

    let diff = target_ticks - work.dts;
    let steps_in = diff / dur;
    if steps_in == 0 || rem <= 1 {
        return false, true;
    }
    let skip_n:   u32 = if steps_in < rem_u64 { steps_in as! u32 } else { rem - 1 };
    let skip_i64: i64 = skip_n;
    let skip_u64: u64 = skip_n;
    guard skip_n > 0 else { return false, true; }
    guard sz == 0 || skip_i64 <= avail_bytes / sz else {
        return true, false;
    }
    work.data_cursor_off += skip_i64 * sz;
    work.dts += skip_u64 * dur;
    work.sample_idx += skip_n;
    work.trun_idx += skip_n;
    return true, true;
}

struct Mp4FragSeekBest {
    dts:     u64  = 0,
    end_dts: u64  = 0,
    has:     bool = false,
}

fn mp4_frag_track_sample(
    sample_dts:   u64,
    sample_dur:   u32,
    target_ticks: u64,
    best:         Mp4FragSeekBest&,
) -> i64 {
    if sample_dts <= target_ticks {
        if !best.has || sample_dts > best.dts {
            best.dts = sample_dts;
            let dur_u64: u64 = sample_dur;
            best.end_dts = if dur_u64 <= MP4_MAX_U64 - sample_dts {
                sample_dts + dur_u64
            } else {
                MP4_MAX_U64
            };
            best.has = true;
            return 1;
        }
        return 0;
    }
    return -1;
}

fn mp4_seek_fragment_ticks(work: Mp4SampleCursor&, src: const u8[:], target_ticks: u64) -> bool {
    var best_cur = work;
    var best = Mp4FragSeekBest { .. };

    loop {
        let skipped, ok_skip = mp4_seek_frag_skip_const_trun(
            work, src, target_ticks, best_cur, best.dts, best.end_dts, best.has,
        );
        guard ok_skip else {
            return false;
        }
        if skipped {
            continue;
        }
        let prev = work;
        let sample, st = mp4_step_fragment(work, src);
        if st == Mp4Status.End {
            if best.has && (target_ticks < best.end_dts || best.end_dts == best.dts) {
                work = best_cur;
            } else {
                work.done = true;
            }
            return true;
        }
        guard st.ok() else {
            return false;
        }
        let act = mp4_frag_track_sample(sample.dts, sample.duration, target_ticks, best);
        if act > 0 {
            best_cur = prev;
        } else if act < 0 {
            work = if best.has && target_ticks < best.end_dts { best_cur } else { prev };
            return true;
        }
    }
}

fn mp4_seek_time_us_ext(
    cur:            Mp4SampleCursor&,
    src:            const u8[:],
    info:           const Mp4ContainerInfo&,
    target_us:      u64,
    payload_extent: i64,
) -> bool {
    let saved = cur;
    var committed = false;
    defer if !committed {
        cur = saved;
    }

    let was_frag = cur.kind == Mp4CursorKind.Fragment;
    var work = Mp4SampleCursor { .. };
    var ok_open = false;
    if was_frag && !info.has_moof {
        work, ok_open = mp4_open_fragment_cursor(src, info.audio);
    } else {
        work, ok_open = mp4_open_samples(src, info);
    }
    guard ok_open else {
        return false;
    }

    let eff_ts = if work.timescale > 0 { work.timescale } else { info.movie_timescale };
    if eff_ts == 0 && target_us > 0 {
        return false;
    }
    let target_ticks = if target_us == 0 { 0 } else { mp4_us_to_ticks(target_us, eff_ts) };

    if work.kind == Mp4CursorKind.Table {
        guard mp4_seek_table_ticks_ext(work, src, target_ticks, payload_extent) else {
            return false;
        }
        cur = work;
        committed = true;
        return true;
    }

    if work.kind == Mp4CursorKind.Fragment {
        guard mp4_seek_fragment_ticks(work, src, target_ticks) else {
            return false;
        }
        cur = work;
        committed = true;
        return true;
    }

    return false;
}

// Seeks `cur` to the MP4/fMP4 audio sample covering `target_us` using `stts`/`stsc`/`stco`/`co64`
// for regular containers or `moof`/`traf`/`trun` timestamps for fragmented streams.
// Rolls `cur` back on invalid tables or missing track timing.
//
// Example:
//   assert(kometa::mp4_seek_time_us(cur, m4a_bytes, info, 25_000));
//   let sample, st = cur.next(m4a_bytes);
fn mp4_seek_time_us(
    cur:       Mp4SampleCursor&,
    src:       const u8[:],
    info:      const Mp4ContainerInfo&,
    target_us: u64,
) -> bool {
    return mp4_seek_time_us_ext(cur, src, info, target_us, src.len);
}

// Seeks `cur` over isolated `moov`/`stbl` table bytes `table_src` with file length `file_size`.
//
// Example:
//   assert(kometa::mp4_seek_time_us_in_file(cur, moov_buf, info, 43_000, file_size));
fn mp4_seek_time_us_in_file(
    cur:       Mp4SampleCursor&,
    table_src: const u8[:],
    info:      const Mp4ContainerInfo&,
    target_us: u64,
    file_size: i64,
) -> bool {
    guard file_size >= 0 else {
        return false;
    }
    return mp4_seek_time_us_ext(cur, table_src, info, target_us, file_size);
}

fn mp4_write_be_u32<B>(out: B&, v: u32) {
    out.push(((v >> 24) & 0xFF) as! u8);
    out.push(((v >> 16) & 0xFF) as! u8);
    out.push(((v >> 8) & 0xFF) as! u8);
    out.push((v & 0xFF) as! u8);
}

fn mp4_patch_be_u32<B>(out: B&, pos: i64, v: u32) {
    guard pos >= 0 && pos <= out.len - 4 else {
        return;
    }
    out[pos] = ((v >> 24) & 0xFF) as! u8;
    out[pos + 1] = ((v >> 16) & 0xFF) as! u8;
    out[pos + 2] = ((v >> 8) & 0xFF) as! u8;
    out[pos + 3] = (v & 0xFF) as! u8;
}

// Initializes an `Mp4MoovCompactor` bounded by `out_cap` bytes
// (defaults to `MP4_COMPACT_MOOV_DEFAULT_CAP` when `out_cap <= 0`).
//
// Example:
//   var comp = kometa::mp4_moov_compactor_init(kometa::MP4_COMPACT_MOOV_DEFAULT_CAP);
fn mp4_moov_compactor_init(out_cap: i64) -> Mp4MoovCompactor {
    let cap = if out_cap > 0 { out_cap } else { MP4_COMPACT_MOOV_DEFAULT_CAP };
    return Mp4MoovCompactor { out_cap: cap, .. };
}

// Resets `c` to compact a fresh `moov` stream bounded by `out_cap` bytes.
fn reset(c: Mp4MoovCompactor&, out_cap: i64) {
    let cap = if out_cap > 0 { out_cap } else { MP4_COMPACT_MOOV_DEFAULT_CAP };
    c = Mp4MoovCompactor { out_cap: cap, .. };
}

fn mp4_compact_fail(c: Mp4MoovCompactor&, reason: Mp4RejectReason) -> Mp4Status {
    c.state = Mp4CompactorState.Failed;
    c.reject_reason = reason;
    return Mp4Status.Invalid;
}

fn mp4_compact_close_containers<B>(c: Mp4MoovCompactor&, out: B&) -> bool {
    while c.depth > 0 && c.depth <= 8 && c.stream_pos == c.frames[c.depth - 1].src_end {
        let top = c.frames[c.depth - 1];
        if top.box_type == MP4_BOX_TRAK {
            if !c.trak_saw_soun {
                out.resize(c.trak_out_start);
            } else {
                let sz = out.len - top.out_start;
                guard sz >= MP4_BOX_HEADER_SIZE && sz <= 0xFFFF_FFFF else {
                    let _ = mp4_compact_fail(c, Mp4RejectReason.MoovTooLarge);
                    return false;
                }
                mp4_patch_be_u32(out, top.out_start, sz as! u32);
            }
            c.trak_active = false;
        } else {
            let sz = out.len - top.out_start;
            guard sz >= MP4_BOX_HEADER_SIZE && sz <= 0xFFFF_FFFF else {
                let _ = mp4_compact_fail(c, Mp4RejectReason.MoovTooLarge);
                return false;
            }
            mp4_patch_be_u32(out, top.out_start, sz as! u32);
        }
        c.depth -= 1;
        if c.depth == 0 {
            c.state = Mp4CompactorState.Done;
            c.reject_reason = Mp4RejectReason.None;
            return true;
        }
    }
    return false;
}

fn mp4_compact_on_leaf_done<B>(c: Mp4MoovCompactor&, out: B&) -> bool {
    if c.pending_box_type == MP4_BOX_HDLR && c.depth == 3 && c.frames[2].box_type == MP4_BOX_MDIA && c.trak_active {
        let p_start = c.leaf_out_start + c.leaf_hdr_len;
        guard p_start >= 0 && out.len - p_start >= 12 else {
            let _ = mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            return false;
        }
        let handler = mp4_read_be_u32(out[..], p_start + 8);
        if handler == MP4_HANDLER_SOUN {
            c.trak_saw_soun = true;
        } else {
            out.resize(c.trak_out_start);
            let skip_n = c.trak_src_end - c.stream_pos;
            c.depth = 1;
            c.trak_active = false;
            c.hdr_len = 0;
            c.hdr_need = MP4_BOX_HEADER_SIZE;
            if skip_n > 0 {
                c.rem_bytes = skip_n;
                c.state = Mp4CompactorState.SkipBytes;
                return true;
            }
            c.state = Mp4CompactorState.ReadHeader;
            return true;
        }
    }
    c.state = Mp4CompactorState.ReadHeader;
    c.hdr_len = 0;
    c.hdr_need = MP4_BOX_HEADER_SIZE;
    return true;
}

fn mp4_compact_box_action(depth: i64, box_type: u32) -> i64 {
    // Returns 1 = container, 2 = kept leaf, 0 = skip payload.
    if depth == 0 {
        return if box_type == MP4_BOX_MOOV { 1 } else { 0 };
    }
    if depth == 1 {
        if box_type == MP4_BOX_TRAK { return 1; }
        if box_type == MP4_BOX_MVHD || box_type == MP4_BOX_MVEX { return 2; }
        return 0;
    }
    if depth == 2 {
        if box_type == MP4_BOX_MDIA { return 1; }
        if box_type == MP4_BOX_TKHD { return 2; }
        return 0;
    }
    if depth == 3 {
        if box_type == MP4_BOX_MINF { return 1; }
        if box_type == MP4_BOX_MDHD || box_type == MP4_BOX_HDLR { return 2; }
        return 0;
    }
    if depth == 4 {
        if box_type == MP4_BOX_STBL { return 1; }
        if box_type == MP4_BOX_SMHD { return 2; }
        return 0;
    }
    if depth == 5 {
        if box_type == MP4_BOX_STSD
            || box_type == MP4_BOX_STTS
            || box_type == MP4_BOX_STSC
            || box_type == MP4_BOX_STSZ
            || box_type == MP4_BOX_STZ2
            || box_type == MP4_BOX_STCO
            || box_type == MP4_BOX_CO64 {
            return 2;
        }
        return 0;
    }
    return 0;
}

fn mp4_read_large_box_size(buf: const u8[:], off: i64) -> i64, bool {
    let size64 = mp4_read_be_u64(buf, off);
    guard size64 >= (MP4_LARGE_BOX_HEADER_SIZE as! u64) && size64 <= MP4_MAX_I64_U64 else {
        return 0, false;
    }
    return size64 as! i64, true;
}

// Streams MP4/moov bytes `chunk` into `c`, appending compacted `moov` boxes into `out`.
// Returns `(consumed_bytes, status)`:
// - `Mp4Status.NeedMore` when more input bytes are needed (`c.reject_reason == None`)
// - `Mp4Status.Ok` once the complete compacted `moov` box is finalized in `out`
// - `Mp4Status.Invalid` on malformed containers (`InvalidContainer`) or cap overflow (`MoovTooLarge`).
//
// Example:
//   var comp = kometa::mp4_moov_compactor_init(kometa::MP4_COMPACT_MOOV_DEFAULT_CAP);
//   let used, st = comp.feed(chunk, out_buf);
fn feed<B>(c: Mp4MoovCompactor&, chunk: const u8[:], out: B&) -> i64, Mp4Status {
    if c.state == Mp4CompactorState.Done {
        return 0, Mp4Status.Ok;
    }
    if c.state == Mp4CompactorState.Failed {
        return 0, Mp4Status.Invalid;
    }
    let eff_cap = min(if c.out_cap > 0 { c.out_cap } else { MP4_COMPACT_MOOV_DEFAULT_CAP }, out.cap);
    if c.stream_pos == 0 && c.hdr_len == 0 && c.depth == 0 {
        out.clear();
        if eff_cap < MP4_BOX_HEADER_SIZE {
            return 0, mp4_compact_fail(c, Mp4RejectReason.MoovTooLarge);
        }
    }

    var pos: i64 = 0;
    loop {
        if c.state == Mp4CompactorState.SkipBytes {
            if c.rem_bytes > 0 {
                if pos >= chunk.len {
                    return pos, Mp4Status.NeedMore;
                }
                let take = min(c.rem_bytes, chunk.len - pos);
                pos += take;
                c.stream_pos += take;
                c.rem_bytes -= take;
            }
            if c.rem_bytes == 0 {
                c.state = Mp4CompactorState.ReadHeader;
                c.hdr_len = 0;
                c.hdr_need = MP4_BOX_HEADER_SIZE;
                if mp4_compact_close_containers(c, out) {
                    return pos, Mp4Status.Ok;
                }
                if c.state == Mp4CompactorState.Failed {
                    return pos, Mp4Status.Invalid;
                }
            }
            continue;
        }

        if c.state == Mp4CompactorState.CopyLeaf {
            if c.rem_bytes > 0 {
                if pos >= chunk.len {
                    return pos, Mp4Status.NeedMore;
                }
                let take = min(c.rem_bytes, chunk.len - pos);
                guard take <= eff_cap - out.len && take <= out.cap - out.len else {
                    return pos, mp4_compact_fail(c, Mp4RejectReason.MoovTooLarge);
                }
                out.append(chunk[pos..pos + take]);
                pos += take;
                c.stream_pos += take;
                c.rem_bytes -= take;
            }
            if c.rem_bytes == 0 {
                if !mp4_compact_on_leaf_done(c, out) {
                    return pos, Mp4Status.Invalid;
                }
                if c.state == Mp4CompactorState.ReadHeader {
                    if mp4_compact_close_containers(c, out) {
                        return pos, Mp4Status.Ok;
                    }
                    if c.state == Mp4CompactorState.Failed {
                        return pos, Mp4Status.Invalid;
                    }
                }
            }
            continue;
        }

        if mp4_compact_close_containers(c, out) {
            return pos, Mp4Status.Ok;
        }
        if c.state == Mp4CompactorState.Failed {
            return pos, Mp4Status.Invalid;
        }
        if pos >= chunk.len {
            return pos, Mp4Status.NeedMore;
        }

        let need = c.hdr_need - c.hdr_len;
        let take = min(need, chunk.len - pos);
        for i in 0..take {
            c.hdr_buf[c.hdr_len + i] = chunk[pos + i];
        }
        c.hdr_len += take;
        c.stream_pos += take;
        pos += take;
        if c.hdr_len < c.hdr_need {
            return pos, Mp4Status.NeedMore;
        }

        let size32 = mp4_read_be_u32(c.hdr_buf[..], 0);
        let box_type = mp4_read_be_u32(c.hdr_buf[..], 4);
        if box_type == 0 {
            return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
        }
        if c.hdr_need == MP4_BOX_HEADER_SIZE && size32 == 1 {
            c.hdr_need = MP4_LARGE_BOX_HEADER_SIZE;
            continue;
        }

        let box_start = c.stream_pos - c.hdr_len;
        let max_i64 = MP4_MAX_I64_U64 as! i64;
        var box_size: i64 = 0;
        var box_end:  i64 = 0;
        if c.hdr_need == MP4_LARGE_BOX_HEADER_SIZE {
            let lsz, ok_sz = mp4_read_large_box_size(c.hdr_buf[..], MP4_BOX_HEADER_SIZE);
            guard ok_sz else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            }
            box_size = lsz;
            guard box_start <= max_i64 - box_size else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            }
            box_end = box_start + box_size;
        } else if size32 == 0 {
            guard c.depth == 0 && box_type == MP4_BOX_MOOV else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            }
            box_size = 0;
            box_end = max_i64;
        } else {
            let s64: i64 = size32;
            guard s64 >= MP4_BOX_HEADER_SIZE else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            }
            box_size = s64;
            guard box_start <= max_i64 - box_size else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            }
            box_end = box_start + box_size;
        }

        if box_type == MP4_BOX_UUID && box_size != 0 && box_size < c.hdr_len + MP4_UUID_EXT_SIZE {
            return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
        }
        if c.depth > 0 {
            let parent_end = c.frames[c.depth - 1].src_end;
            guard box_end <= parent_end else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            }
        }

        let action = mp4_compact_box_action(c.depth, box_type);
        if action == 1 {
            guard c.depth < 8 else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
            }
            guard out.len + MP4_BOX_HEADER_SIZE <= eff_cap && out.len + MP4_BOX_HEADER_SIZE <= out.cap else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.MoovTooLarge);
            }
            let out_start = out.len;
            mp4_write_be_u32(out, 0);
            mp4_write_be_u32(out, box_type);
            c.frames[c.depth] = Mp4CompactFrame {
                box_type:  box_type,
                src_end:   box_end,
                out_start: out_start,
            };
            c.depth += 1;
            if box_type == MP4_BOX_TRAK {
                c.trak_active = true;
                c.trak_out_start = out_start;
                c.trak_src_end = box_end;
                c.trak_saw_soun = false;
            }
            c.hdr_len = 0;
            c.hdr_need = MP4_BOX_HEADER_SIZE;
            if mp4_compact_close_containers(c, out) {
                return pos, Mp4Status.Ok;
            }
            if c.state == Mp4CompactorState.Failed {
                return pos, Mp4Status.Invalid;
            }
            continue;
        }

        if action == 2 {
            guard box_size <= eff_cap - out.len && box_size <= out.cap - out.len else {
                return pos, mp4_compact_fail(c, Mp4RejectReason.MoovTooLarge);
            }
            c.leaf_out_start = out.len;
            c.leaf_hdr_len = c.hdr_len;
            c.pending_box_type = box_type;
            out.append(c.hdr_buf[..c.hdr_len]);
            c.rem_bytes = box_size - c.hdr_len;
            c.hdr_len = 0;
            c.hdr_need = MP4_BOX_HEADER_SIZE;
            c.state = Mp4CompactorState.CopyLeaf;
            continue;
        }

        c.rem_bytes = box_size - c.hdr_len;
        c.hdr_len = 0;
        c.hdr_need = MP4_BOX_HEADER_SIZE;
        c.state = Mp4CompactorState.SkipBytes;
    }
}

// Finalizes `c` at EOF (needed only when top-level `moov` used `size == 0`).
fn finish<B>(c: Mp4MoovCompactor&, out: B&) -> Mp4Status {
    if c.state == Mp4CompactorState.Done {
        return Mp4Status.Ok;
    }
    if c.state == Mp4CompactorState.Failed {
        return Mp4Status.Invalid;
    }
    let max_i64 = MP4_MAX_I64_U64 as! i64;
    if c.depth == 1
        && c.frames[0].src_end == max_i64
        && c.state == Mp4CompactorState.ReadHeader
        && c.hdr_len == 0 {
        let sz = out.len - c.frames[0].out_start;
        guard sz >= MP4_BOX_HEADER_SIZE && sz <= 0xFFFF_FFFF else {
            return mp4_compact_fail(c, Mp4RejectReason.MoovTooLarge);
        }
        mp4_patch_be_u32(out, c.frames[0].out_start, sz as! u32);
        c.depth = 0;
        c.state = Mp4CompactorState.Done;
        c.reject_reason = Mp4RejectReason.None;
        return Mp4Status.Ok;
    }
    return mp4_compact_fail(c, Mp4RejectReason.InvalidContainer);
}

// One-shot compaction of a full MP4 prefix or standalone `moov` box `src` into `out`.
// Returns `Mp4RejectReason.None` on success, or `MoovTooLarge` / `InvalidContainer`.
//
// Example:
//   var compact: u8[..524288] = [];
//   let rej = kometa::mp4_compact_moov(big_mp4_bytes, compact);
fn mp4_compact_moov<B>(src: const u8[:], out: B&) -> Mp4RejectReason {
    out.clear();
    var c = mp4_moov_compactor_init(out.cap);
    let _, st = c.feed(src, out);
    if st == Mp4Status.Ok {
        return Mp4RejectReason.None;
    }
    if st == Mp4Status.NeedMore {
        let fst = c.finish(out);
        if fst.ok() {
            return Mp4RejectReason.None;
        }
    }
    out.clear();
    return if c.reject_reason != Mp4RejectReason.None {
        c.reject_reason
    } else {
        Mp4RejectReason.InvalidContainer
    };
}

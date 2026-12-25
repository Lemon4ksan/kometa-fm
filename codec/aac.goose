// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose ISO/IEC 13818-7 & 14496-3 AAC-LC decoder (ADTS & raw AudioSpecificConfig).
// Zero heap allocations, zero libm, freestanding `wasm32`-clean, UFCS method API.
namespace kometa_codec;

import std;
import .types;
import .bitreader;
import .aac_tables;

const AAC_FRAME_SAMPLES:     i64 = 1024;
const AAC_960_SAMPLES:       i64 = 960;
const AAC_SBR_FRAME_SAMPLES: i64 = 2048;
const AAC_SBR_960_SAMPLES:   i64 = 1920;
const AAC_SHORT_SAMPLES:     i64 = 128;
const AAC_SHORT_960_SAMPLES: i64 = 120;
const AAC_MAX_CHANNELS:      i64 = 8;
const AAC_MAX_SWB_LONG:      i64 = 51;
const AAC_MAX_SWB_SHORT:     i64 = 15;
const AAC_MAX_GROUPS:        i64 = 8;
const AAC_MAX_TNS_FILTS:     i64 = 8;
const AAC_MAX_TNS_ORDER:     i64 = 20;
const AAC_MAX_SFB_SLOTS:     i64 = 416; // 8 groups * 52 slots
const AAC_DOWNMIX_INV_SQRT2: f32 = 0.70710678;
const AAC_DOWNMIX_HALF:      f32 = 0.5;

// MPEG-4 Audio Object Type & ADTS constants.
const AAC_AOT_LC:            u8  = 2;
const AAC_AOT_SBR:           u8  = 5;
const AAC_AOT_PS:            u8  = 29;
const AAC_ADTS_MIN_HDR:      i64 = 7;
const AAC_ADTS_CRC_HDR:      i64 = 9;
const AAC_ADTS_SYNC_B1_MASK: u8  = 0xF6;
const AAC_ADTS_SYNC_B1_VAL:  u8  = 0xF0;

// Syntax element IDs (ISO/IEC 14496-3 Table 4.10).
const AAC_ID_SCE: u32 = 0;
const AAC_ID_CPE: u32 = 1;
const AAC_ID_CCE: u32 = 2;
const AAC_ID_LFE: u32 = 3;
const AAC_ID_DSE: u32 = 4;
const AAC_ID_PCE: u32 = 5;
const AAC_ID_FIL: u32 = 6;
const AAC_ID_END: u32 = 7;

// Transform window sequence identifiers.
const AAC_WIN_ONLY_LONG:   u8 = 0;
const AAC_WIN_LONG_START:  u8 = 1;
const AAC_WIN_EIGHT_SHORT: u8 = 2;
const AAC_WIN_LONG_STOP:   u8 = 3;

// Huffman / special scalefactor band codebooks.
const AAC_HCB_ZERO:           u8  = 0;
const AAC_HCB_ESC:            u8  = 11;
const AAC_HCB_RESERVED:       u8  = 12;
const AAC_HCB_NOISE:          u8  = 13;
const AAC_HCB_INTENSITY2:     u8  = 14;
const AAC_HCB_INTENSITY:      u8  = 15;
const AAC_HUFF_INVALID:       u32 = 0xFFFFFFFF;
const AAC_HUFF_DELTA_INVALID: i32 = -9999;

// SBR constants (ISO/IEC 14496-3 Section 4.6.18).
const AAC_SBR_MAX_BANDS:     i64 = 48;
const AAC_SBR_MAX_Q:         i64 = 5;
const AAC_SBR_MAX_ENV:       i64 = 5;
const AAC_SBR_MAX_NOISE_ENV: i64 = 2;
const AAC_SBR_MAX_ELEM:      i64 = 4;
const AAC_SBR_MAX_FIL:       i64 = 512;
const AAC_SBR_ANA_SCALE:     f32 = 32768.0;
const AAC_SBR_GAIN_BOOST:    f32 = 1.58489319;
const AAC_SBR_INVF_HYST_MIN: f32 = 0.015625;

// Parametric Stereo (HE-AAC v2 / AOT 29) constants (ISO/IEC 14496-3 Subpart 8).
const AAC_PS_EXT_ID:     u32 = 2;
const AAC_PS_MAX_ENV:    i64 = 5;
const AAC_PS_MAX_BANDS:  i64 = 34;
const AAC_PS_MAX_IPDOPD: i64 = 17;
const AAC_PS_MAX_HYB:    i64 = 32;
const AAC_PS_AP_CHANS:   i64 = 55;
const AAC_PS_PEAK_DECAY: f32 = 0.76592834;

// Parsed 7/9-byte ADTS frame header.
struct AacAdtsHeader {
    is_mpeg2:          bool = false,
    protection_absent: bool = true,
    profile:           u8   = 1,
    sr_idx:            i64  = 0,
    sample_rate:       u32  = 0,
    channel_config:    u8   = 0,
    channels:          u8   = 0,
    frame_bytes:       i64  = 0,
    header_bytes:      i64  = 0,
    num_raw_blocks:    i64  = 1,
    samples_per_frame: i64  = 1024,
}

// Parsed MPEG-4 `AudioSpecificConfig` (for raw MP4/M4A/fMP4 access units).
struct AacAudioConfig {
    object_type:       u8    = 2,
    ext_aot:           u8    = 0,
    sr_idx:            i64   = 0,
    core_sr_idx:       i64   = 0,
    ext_sr_idx:        i64   = -1,
    sample_rate:       u32   = 0,
    core_sample_rate:  u32   = 0,
    ext_sample_rate:   u32   = 0,
    channel_config:    u8    = 0,
    channels:          u8    = 0,
    frame_length_flag: u8    = 0,
    frame_length:      i64   = 1024,
    sbr_present:       i8    = -1,
    ps_present:        i8    = -1,
    has_pce_map:       bool  = false,
    pce_map:           u8[8] = [0, 1, 2, 3, 4, 5, 6, 7],
}

// Pulse coding descriptor within an individual channel stream.
struct AacPulseData {
    present:   bool  = false,
    num_pulse: i64   = 0,
    start_sfb: i64   = 0,
    offset:    u8[4] = [0; 4],
    amp:       u8[4] = [0; 4],
}

// Temporal Noise Shaping (TNS) filter set for one channel.
struct AacTnsData {
    present:       bool    = false,
    filt_count:    i64     = 0,
    n_filt:        u8[8]   = [0; 8],
    coef_res:      u8[8]   = [0; 8],
    filt_len:      u8[8]   = [0; 8],
    filt_order:    u8[8]   = [0; 8],
    filt_dir:      u8[8]   = [0; 8],
    filt_compress: u8[8]   = [0; 8],
    filt_coef:     u8[160] = [0; 160],
}

// Individual channel stream (ICS) metadata and decoded scalefactors.
struct AacIcsState {
    global_gain:       i32          = 0,
    window_seq:        u8           = 0,
    window_shape:      u8           = 0,
    max_sfb:           i64          = 0,
    num_windows:       i64          = 1,
    num_window_groups: i64          = 1,
    num_swb:           i64          = 0,
    tns_max_bands:     i64          = 0,
    group_len:         u8[8]        = [1, 0, 0, 0, 0, 0, 0, 0],
    sfb_cb:            u8[416]      = [0; 416],
    sf:                i16[416]     = [0; 416],
    pulse:             AacPulseData = AacPulseData { .. },
    tns:               AacTnsData   = AacTnsData { .. },
    has_is:            bool         = false,
}

// Parsed SBR extension header fields (`sbr_header`).
struct AacSbrHeader {
    amp_res:        u8 = 1,
    start_freq:     u8 = 0,
    stop_freq:      u8 = 0,
    xover_band:     u8 = 0,
    freq_scale:     u8 = 2,
    alter_scale:    u8 = 1,
    noise_bands:    u8 = 2,
    limiter_bands:  u8 = 2,
    limiter_gains:  u8 = 2,
    interp_freq:    u8 = 1,
    smoothing_mode: u8 = 0,
}

// Derived SBR frequency, noise, limiter, and HF patch tables.
struct AacSbrTables {
    k0:          u8     = 0,
    k2:          u8     = 0,
    kx:          u8     = 0,
    m_bands:     u8     = 0,
    nh:          u8     = 0,
    nl:          u8     = 0,
    nq:          u8     = 0,
    n_lim:       u8     = 0,
    num_patches: u8     = 0,
    fh:          u8[49] = [0; 49],
    fl:          u8[26] = [0; 26],
    f_noise:     u8[6]  = [0; 6],
    f_lim:       u8[32] = [0; 32],
    patch_num:   u8[6]  = [0; 6],
    patch_start: u8[6]  = [0; 6],
}

// Time/frequency SBR envelope grid for one channel.
struct AacSbrGrid {
    frame_class: u8    = 0,
    num_env:     u8    = 0,
    num_noise:   u8    = 0,
    amp_res:     u8    = 1,
    l_a:         i8    = -1,
    fres:        u8[5] = [0; 5],
    t_e:         u8[6] = [0; 6],
    t_q:         u8[3] = [0; 3],
}

// Persistent SBR configuration per audio element (`SCE`/`CPE`).
struct AacSbrElemState {
    has_hdr: bool         = false,
    hdr:     AacSbrHeader = AacSbrHeader { .. },
    tbls:    AacSbrTables = AacSbrTables { .. },
}

// Persistent QMF, envelope/noise delta, and smoothing state for one SBR channel.
struct AacSbrChanState {
    x_ana:         f32[512]  = [0.0; 512],
    v_syn:         f32[2048] = [0.0; 2048],
    x_head:        i64       = 0,
    v_head:        i64       = 0,
    x_low_tail_re: f32[256]  = [0.0; 256],
    x_low_tail_im: f32[256]  = [0.0; 256],
    y_tail_re:     f32[384]  = [0.0; 384],
    y_tail_im:     f32[384]  = [0.0; 384],
    g_temp_hist:   f32[256]  = [0.0; 256],
    q_temp_hist:   f32[256]  = [0.0; 256],
    e_prev:        i16[48]   = [0; 48],
    q_prev:        i16[5]    = [0; 5],
    bw_prev:       f32[5]    = [0.0; 5],
    s_prev:        u8[48]    = [0; 48],
    fres_prev:     u8        = 1,
    index_noise:   u16       = 0,
    index_sine:    u8        = 0,
    l_a_prev:      i8        = -1,
    g_hist_head:   i64       = 0,
    reset_flag:    bool      = true,
}

// Staged SBR parse output for one element before atomic commit.
struct AacSbrElemWork {
    used:        bool          = false,
    is_cpe:      bool          = false,
    ch_base:     u8            = 0,
    elem_idx:    u8            = 0,
    has_new_hdr: bool          = false,
    hdr:         AacSbrHeader  = AacSbrHeader { .. },
    tbls:        AacSbrTables  = AacSbrTables { .. },
    grid:        AacSbrGrid[2] = [AacSbrGrid { .. }; 2],
    invf:        u8[10]        = [0; 10],
    sins:        u8[96]        = [0; 96],
    e_orig:      f32[480]      = [0.0; 480],
    q_orig:      f32[20]       = [0.0; 20],
    last_e:      i16[96]       = [0; 96],
    last_q:      i16[10]       = [0; 10],
    last_fres:   u8[2]         = [1; 2],
}

// Staged Parametric Stereo (`ps_data`) parse result prior to atomic frame commit.
struct AacPsWork {
    seen:          bool    = false,
    has_header:    bool    = false,
    enable_iid:    bool    = false,
    enable_icc:    bool    = false,
    enable_ext:    bool    = false,
    enable_ipdopd: bool    = false,
    iid_mode:      u8      = 0,
    icc_mode:      u8      = 0,
    iid_quant:     bool    = false,
    use34:         bool    = false,
    nr_iid:        u8      = 0,
    nr_icc:        u8      = 0,
    nr_ipdopd:     u8      = 0,
    num_env:       u8      = 0,
    border_pos:    u8[6]   = [0; 6],
    iid:           i8[170] = [0; 170],
    icc:           i8[170] = [0; 170],
    ipd:           i8[85]  = [0; 85],
    opd:           i8[85]  = [0; 85],
    last_iid:      i8[34]  = [0; 34],
    last_icc:      i8[34]  = [0; 34],
    last_ipd:      i8[17]  = [0; 17],
    last_opd:      i8[17]  = [0; 17],
}

// Persistent Parametric Stereo state across frames embedded inside `AacDecoder`.
struct AacPsState {
    has_header:    bool      = false,
    prev_use34:    bool      = false,
    dsp_init:      bool      = false,
    enable_iid:    bool      = false,
    enable_icc:    bool      = false,
    enable_ext:    bool      = false,
    enable_ipdopd: bool      = false,
    iid_mode:      u8        = 0,
    icc_mode:      u8        = 0,
    iid_quant:     bool      = false,
    use34:         bool      = false,
    nr_iid:        u8        = 0,
    nr_icc:        u8        = 0,
    nr_ipdopd:     u8        = 0,
    num_env:       u8        = 0,
    border_pos:    u8[6]     = [0; 6],
    iid:           i8[170]   = [0; 170],
    icc:           i8[170]   = [0; 170],
    ipd:           i8[85]    = [0; 85],
    opd:           i8[85]    = [0; 85],
    iid_prev:      i8[34]    = [0; 34],
    icc_prev:      i8[34]    = [0; 34],
    ipd_prev:      i8[17]    = [0; 17],
    opd_prev:      i8[17]    = [0; 17],
    hyb_hist_re:   f32[65]   = [0.0; 65],
    hyb_hist_im:   f32[65]   = [0.0; 65],
    ap_d0_re:      f32[110]  = [0.0; 110],
    ap_d0_im:      f32[110]  = [0.0; 110],
    ap_link0_re:   f32[165]  = [0.0; 165],
    ap_link0_im:   f32[165]  = [0.0; 165],
    ap_link1_re:   f32[220]  = [0.0; 220],
    ap_link1_im:   f32[220]  = [0.0; 220],
    ap_link2_re:   f32[275]  = [0.0; 275],
    ap_link2_im:   f32[275]  = [0.0; 275],
    ap_d0_pos:     u8        = 0,
    ap_idx0:       u8        = 0,
    ap_idx1:       u8        = 0,
    ap_idx2:       u8        = 0,
    hi_delay_re:   f32[656]  = [0.0; 656],
    hi_delay_im:   f32[656]  = [0.0; 656],
    hi_delay_pos:  u8        = 0,
    ipd_hist:      u8[17]    = [0; 17],
    opd_hist:      u8[17]    = [0; 17],
    peak_decay:    f32[34]   = [0.0; 34],
    peak_diff:     f32[34]   = [0.0; 34],
    nrg_smooth:    f32[34]   = [0.0; 34],
    prev_h11_re:   f32[34]   = [0.0; 34],
    prev_h12_re:   f32[34]   = [0.0; 34],
    prev_h21_re:   f32[34]   = [0.0; 34],
    prev_h22_re:   f32[34]   = [0.0; 34],
    prev_h11_im:   f32[34]   = [0.0; 34],
    prev_h12_im:   f32[34]   = [0.0; 34],
    prev_h21_im:   f32[34]   = [0.0; 34],
    prev_h22_im:   f32[34]   = [0.0; 34],
    r_qmf_re:      f32[2048] = [0.0; 2048],
    r_qmf_im:      f32[2048] = [0.0; 2048],
    v_syn_r:       f32[2048] = [0.0; 2048],
    v_head_r:      i64       = 0,
    work:          AacPsWork = AacPsWork { .. },
}

// Shared per-frame scratch buffers for SBR table building, parsing, and QMF DSP.
struct AacSbrScratch {
    stage_buf:  u8[2048]  = [0; 2048],
    stage_len:  u16[4]    = [0; 4],
    stage_ch:   u8[4]     = [0; 4],
    stage_cpe:  bool[4]   = [false; 4],
    stage_elem: u8[4]     = [0; 4],
    stage_cnt:  u8        = 0,
    ch_work:    i8[8]     = [-1; 8],
    ch_sub:     u8[8]     = [0; 8],
    x_low_re:   f32[1280] = [0.0; 1280],
    x_low_im:   f32[1280] = [0.0; 1280],
    x_high_re:  f32[2560] = [0.0; 2560],
    x_high_im:  f32[2560] = [0.0; 2560],
    x64_re:     f32[2048] = [0.0; 2048],
    x64_im:     f32[2048] = [0.0; 2048],
    qmf_u:      f32[64]   = [0.0; 64],
    fft_in_re:  f32[64]   = [0.0; 64],
    fft_in_im:  f32[64]   = [0.0; 64],
    fft_out_re: f32[64]   = [0.0; 64],
    fft_out_im: f32[64]   = [0.0; 64],
    a0_re:      f32[32]   = [0.0; 32],
    a0_im:      f32[32]   = [0.0; 32],
    a1_re:      f32[32]   = [0.0; 32],
    a1_im:      f32[32]   = [0.0; 32],
    e_curr:     f32[48]   = [0.0; 48],
    q_vec:      f32[48]   = [0.0; 48],
    g_arr:      f32[48]   = [0.0; 48],
    q_arr:      f32[48]   = [0.0; 48],
    s_arr:      f32[48]   = [0.0; 48],
    s_m:        u8[240]   = [0; 240],
    bw:         f32[5]    = [0.0; 5],
    de:         u8[10]    = [0; 10],
    dq:         u8[4]     = [0; 4],
    e_row:      i32[48]   = [0; 48],
    q_row:      i32[5]    = [0; 5],
    t_fm:       i32[65]   = [0; 65],
    t_v0:       i32[65]   = [0; 65],
    t_v1:       i32[65]   = [0; 65],
    t_dk:       i32[16]   = [0; 16],
    t_pb:       i32[16]   = [0; 16],
    t_lim:      i32[32]   = [0; 32],
    e_raw:      i16[480]  = [0; 480],
    q_raw:      i16[20]   = [0; 20],
}

// Persistent SBR state across frames embedded inside `AacDecoder`.
struct AacSbrState {
    elem:    AacSbrElemState[4] = [AacSbrElemState { .. }; 4],
    ch:      AacSbrChanState[8] = [AacSbrChanState { .. }; 8],
    work:    AacSbrElemWork[4]  = [AacSbrElemWork { .. }; 4],
    scratch: AacSbrScratch      = AacSbrScratch { .. },
    ps:      AacPsState         = AacPsState { .. },
}

// Stateful zero-allocation AAC-LC / HE-AAC decoder (plain `struct` for clean embedding in `AudioDecoder`).
// Pass by reference (`AacDecoder&`) and call `init_raw_asc`, `decode_adts_frame`, or `decode_raw_block`.
struct AacDecoder {
    last_header:       AacAdtsHeader = AacAdtsHeader { .. },
    sample_rate:       u32           = 0,
    core_sample_rate:  u32           = 0,
    sbr_sample_rate:   u32           = 0,
    sr_idx:            i64           = 0,
    sbr_sr_idx:        i64           = -1,
    channels:          u8            = 0,
    raw_channels:      u8            = 0,
    channel_config:    u8            = 0,
    is_adts:           bool          = false,
    initialized:       bool          = false,
    sbr_present:       bool          = false,
    sbr_explicit_off:  bool          = false,
    ps_present:        bool          = false,
    ps_explicit_off:   bool          = false,
    has_asc_pce:       bool          = false,
    downmix_stereo:    bool          = false,
    core_frame_len:    i64           = 1024,
    samples_per_frame: i64           = 1024,
    frames_seen:       u64           = 0,
    ch_map:            u8[8]         = [0, 1, 2, 3, 4, 5, 6, 7],
    prev_win_shape:    u8[8]         = [0; 8],
    pns_rng:           u32           = 0x13579BDF,
    overlap:           f32[8192]     = [0.0; 8192],
    ics0:              AacIcsState   = AacIcsState { .. },
    ics1:              AacIcsState   = AacIcsState { .. },
    ms_used:           u8[416]       = [0; 416],
    quant0:            i32[1024]     = [0; 1024],
    quant1:            i32[1024]     = [0; 1024],
    chan_spec:         f32[8192]     = [0.0; 8192],
    chan_wseq:         u8[8]         = [0; 8],
    chan_wshp:         u8[8]         = [0; 8],
    chan_is_lfe:       bool[8]       = [false; 8],
    core_pcm:          f32[1024]     = [0.0; 1024],
    time_buf:          f32[4096]     = [0.0; 4096],
    work_re:           f32[512]      = [0.0; 512],
    work_im:           f32[512]      = [0.0; 512],
    overlap_dirty:     bool          = false,
    sbr_ch_dirty:      u8            = 0,
    ps_dirty:          bool          = false,
    sbr:               AacSbrState   = AacSbrState { .. },
}

// Fills standard ISO/IEC 14496-3 coded->PCM channel slot map for `ch_cfg` (1..7 / 8ch).
fn aac_fill_ch_map(ch_cfg: u8, dst: u8[:]) {
    guard dst.len >= 8 else { return; }
    for i in 8 {
        dst[i] = i as! u8;
    }
    if ch_cfg == 3 {
        dst[0] = 2; dst[1] = 0; dst[2] = 1;
    } else if ch_cfg == 4 {
        dst[0] = 2; dst[1] = 0; dst[2] = 1; dst[3] = 3;
    } else if ch_cfg == 5 {
        dst[0] = 2; dst[1] = 0; dst[2] = 1; dst[3] = 3; dst[4] = 4;
    } else if ch_cfg == 6 {
        dst[0] = 2; dst[1] = 0; dst[2] = 1; dst[3] = 4; dst[4] = 5; dst[5] = 3;
    } else if ch_cfg == 7 || ch_cfg == 8 || ch_cfg == 12 {
        // Coded: SCE0(C), CPE0(FL,FR), CPE1(SL,SR), CPE2(BL,BR), LFE0
        // SMPTE PCM: FL(0), FR(1), C(2), LFE(3), BL(4), BR(5), SL(6), SR(7)
        dst[0] = 2; dst[1] = 0; dst[2] = 1; dst[3] = 6;
        dst[4] = 7; dst[5] = 4; dst[6] = 5; dst[7] = 3;
    }
}

// Enables or disables ITU-R BS.775 stereo downmix for multichannel (>2 ch) streams.
fn set_downmix_stereo(dec: AacDecoder&, enabled: bool) {
    dec.downmix_stereo = enabled;
    if dec.initialized && dec.raw_channels > 2 {
        dec.channels = if enabled { 2 } else { dec.raw_channels };
    }
}

// Resets one SBR channel QMF history and smoothing state in place (`&` reference, no struct copy).
fn sbr_reset_one_chan(ch: AacSbrChanState&) {
    for i in 512 { ch.x_ana[i] = 0.0; }
    for i in 2048 { ch.v_syn[i] = 0.0; }
    ch.x_head = 0;
    ch.v_head = 0;
    for i in 256 { ch.x_low_tail_re[i] = 0.0; }
    for i in 256 { ch.x_low_tail_im[i] = 0.0; }
    for i in 256 { ch.g_temp_hist[i] = 0.0; }
    for i in 256 { ch.q_temp_hist[i] = 0.0; }
    for i in 384 { ch.y_tail_re[i] = 0.0; }
    for i in 384 { ch.y_tail_im[i] = 0.0; }
    for i in 48 { ch.e_prev[i] = 0; }
    for i in 48 { ch.s_prev[i] = 0; }
    for i in 5 { ch.q_prev[i] = 0; }
    for i in 5 { ch.bw_prev[i] = 0.0; }
    ch.fres_prev = 1;
    ch.index_noise = 0;
    ch.index_sine = 0;
    ch.l_a_prev = -1;
    ch.g_hist_head = 0;
    ch.reset_flag = true;
}

inline fn sbr_reset_one_chan_scalars(ch: AacSbrChanState&) {
    ch.x_head = 0;
    ch.v_head = 0;
    ch.fres_prev = 1;
    ch.index_noise = 0;
    ch.index_sine = 0;
    ch.l_a_prev = -1;
    ch.g_hist_head = 0;
    ch.reset_flag = true;
}

// Resets Parametric Stereo delay/filterbank history and interpolation memory in place.
fn ps_reset_channels(ps: AacPsState&) {
    ps.dsp_init = false;
    ps.ap_d0_pos = 0;
    ps.ap_idx0 = 0;
    ps.ap_idx1 = 0;
    ps.ap_idx2 = 0;
    ps.hi_delay_pos = 0;
    for i in 65 { ps.hyb_hist_re[i] = 0.0; }
    for i in 65 { ps.hyb_hist_im[i] = 0.0; }
    for i in 17 { ps.ipd_hist[i] = 0; }
    for i in 17 { ps.opd_hist[i] = 0; }
    ps_reset_decorrelator(ps);
    for i in 34 { ps.prev_h11_re[i] = 0.0; }
    for i in 34 { ps.prev_h12_re[i] = 0.0; }
    for i in 34 { ps.prev_h21_re[i] = 0.0; }
    for i in 34 { ps.prev_h22_re[i] = 0.0; }
    for i in 34 { ps.prev_h11_im[i] = 0.0; }
    for i in 34 { ps.prev_h12_im[i] = 0.0; }
    for i in 34 { ps.prev_h21_im[i] = 0.0; }
    for i in 34 { ps.prev_h22_im[i] = 0.0; }
    for i in 2048 { ps.r_qmf_re[i] = 0.0; }
    for i in 2048 { ps.r_qmf_im[i] = 0.0; }
    for i in 2048 { ps.v_syn_r[i] = 0.0; }
    ps.v_head_r = 0;
}

// Clears PS allpass/delay lines and transient detector memory (on reset or 20 <-> 34 band switch).
fn ps_reset_decorrelator(ps: AacPsState&) {
    for i in 110 { ps.ap_d0_re[i] = 0.0; }
    for i in 110 { ps.ap_d0_im[i] = 0.0; }
    for i in 165 { ps.ap_link0_re[i] = 0.0; }
    for i in 165 { ps.ap_link0_im[i] = 0.0; }
    for i in 220 { ps.ap_link1_re[i] = 0.0; }
    for i in 220 { ps.ap_link1_im[i] = 0.0; }
    for i in 275 { ps.ap_link2_re[i] = 0.0; }
    for i in 275 { ps.ap_link2_im[i] = 0.0; }
    for i in 656 { ps.hi_delay_re[i] = 0.0; }
    for i in 656 { ps.hi_delay_im[i] = 0.0; }
    for i in 34 { ps.peak_decay[i] = 0.0; }
    for i in 34 { ps.peak_diff[i] = 0.0; }
    for i in 34 { ps.nrg_smooth[i] = 0.0; }
}

// Resets all Parametric Stereo header, delta history, and DSP state in place.
fn ps_reset_state(ps: AacPsState&) {
    ps.has_header = false;
    ps.prev_use34 = false;
    ps.enable_iid = false;
    ps.enable_icc = false;
    ps.enable_ext = false;
    ps.enable_ipdopd = false;
    ps.iid_mode = 0;
    ps.icc_mode = 0;
    ps.iid_quant = false;
    ps.use34 = false;
    ps.nr_iid = 0;
    ps.nr_icc = 0;
    ps.nr_ipdopd = 0;
    ps.num_env = 0;
    for i in 6 { ps.border_pos[i] = 0; }
    for i in 170 { ps.iid[i] = 0; ps.icc[i] = 0; }
    for i in 85 { ps.ipd[i] = 0; ps.opd[i] = 0; }
    for i in 34 { ps.iid_prev[i] = 0; ps.icc_prev[i] = 0; }
    for i in 17 { ps.ipd_prev[i] = 0; ps.opd_prev[i] = 0; }
    ps_reset_channels(ps);
}

// Commits staged `ps.work` parameters into persistent `ps` state once frame validation passes.
fn ps_commit_work(ps: AacPsState&, num_slots: i64) {
    if ps.work.seen {
        ps.has_header = ps.work.has_header;
        ps.enable_iid = ps.work.enable_iid;
        ps.enable_icc = ps.work.enable_icc;
        ps.enable_ext = ps.work.enable_ext;
        ps.enable_ipdopd = ps.work.enable_ipdopd;
        ps.iid_mode = ps.work.iid_mode;
        ps.icc_mode = ps.work.icc_mode;
        ps.iid_quant = ps.work.iid_quant;
        ps.use34 = ps.work.use34;
        ps.nr_iid = ps.work.nr_iid;
        ps.nr_icc = ps.work.nr_icc;
        ps.nr_ipdopd = ps.work.nr_ipdopd;
        ps.num_env = ps.work.num_env;
        for i in 6 { ps.border_pos[i] = ps.work.border_pos[i]; }
        for i in 170 { ps.iid[i] = ps.work.iid[i]; ps.icc[i] = ps.work.icc[i]; }
        for i in 85 { ps.ipd[i] = ps.work.ipd[i]; ps.opd[i] = ps.work.opd[i]; }
        for i in 34 { ps.iid_prev[i] = ps.work.last_iid[i]; ps.icc_prev[i] = ps.work.last_icc[i]; }
        for i in 17 { ps.ipd_prev[i] = ps.work.last_ipd[i]; ps.opd_prev[i] = ps.work.last_opd[i]; }
        return;
    }
    if ps.has_header {
        // Missing `ps_data` in this frame: hold the last envelope across all slots.
        let last: i64 = if ps.num_env >= 1 { (ps.num_env as i64) - 1 } else { 0 };
        if last > 0 {
            for b in AAC_PS_MAX_BANDS {
                ps.iid[b] = ps.iid[last * AAC_PS_MAX_BANDS + b];
                ps.icc[b] = ps.icc[last * AAC_PS_MAX_BANDS + b];
            }
            for b in AAC_PS_MAX_IPDOPD {
                ps.ipd[b] = ps.ipd[last * AAC_PS_MAX_IPDOPD + b];
                ps.opd[b] = ps.opd[last * AAC_PS_MAX_IPDOPD + b];
            }
        }
        ps.num_env = 1;
        ps.border_pos[0] = 0;
        ps.border_pos[1] = num_slots as! u8;
    }
}

// Evaluates 13-tap complex hybrid FIR bank on QMF band `qmf_k` into `dst[dst_off..dst_off + m_ch]`.
fn ps_hyb_fir(
    ps:      const AacPsState&,
    qmf_k:   i64,
    m_ch:    i64,
    w_re:    const f32[:],
    w_im:    const f32[:],
    out_re:  f32[:],
    out_im:  f32[:],
    dst_off: i64,
) {
    let h_base = qmf_k * 13;
    for q in m_ch {
        let w_base = q * 13;
        var ar: f32 = 0.0;
        var ai: f32 = 0.0;
        for n in 13 {
            let xr = ps.hyb_hist_re[h_base + n];
            let xi = ps.hyb_hist_im[h_base + n];
            let wr = w_re[w_base + n];
            let wi = w_im[w_base + n];
            ar += xr * wr - xi * wi;
            ai += xr * wi + xi * wr;
        }
        out_re[dst_off + q] = ar;
        out_im[dst_off + q] = ai;
    }
}

// Runs one QMF slot through PS hybrid analysis (`P8+P2+P2` in 20b or `P12+P8+P4+P4+P4` in 34b).
// `ahead_re/im[0..hyb_k]` carry the QMF samples 6 slots ahead, so the 13-tap FIR stays centered on the current slot.
fn ps_hybrid_analyze_slot(
    ps:       AacPsState&,
    ahead_re: const f32[:],
    ahead_im: const f32[:],
    use34:    bool,
    m_hyb_re: f32[:],
    m_hyb_im: f32[:],
) {
    let hyb_k: i64 = if use34 { 5 } else { 3 };
    for k in hyb_k {
        let hb = k * 13;
        var n: i64 = 12;
        while n >= 1 {
            ps.hyb_hist_re[hb + n] = ps.hyb_hist_re[hb + n - 1];
            ps.hyb_hist_im[hb + n] = ps.hyb_hist_im[hb + n - 1];
            n -= 1;
        }
        ps.hyb_hist_re[hb] = ahead_re[k];
        ps.hyb_hist_im[hb] = ahead_im[k];
    }

    if !use34 {
        // FFmpeg/ISO 20-band order: [t6, t7, t0, t1, t2 + t5, t3 + t4].
        var c8r: f32[8] = [0.0; 8];
        var c8i: f32[8] = [0.0; 8];
        ps_hyb_fir(ps, 0, 8, PS_P8_W_RE[..], PS_P8_W_IM[..], c8r[..], c8i[..], 0);
        m_hyb_re[0] = c8r[6];          m_hyb_im[0] = c8i[6];
        m_hyb_re[1] = c8r[7];          m_hyb_im[1] = c8i[7];
        m_hyb_re[2] = c8r[0];          m_hyb_im[2] = c8i[0];
        m_hyb_re[3] = c8r[1];          m_hyb_im[3] = c8i[1];
        m_hyb_re[4] = c8r[2] + c8r[5]; m_hyb_im[4] = c8i[2] + c8i[5];
        m_hyb_re[5] = c8r[3] + c8r[4]; m_hyb_im[5] = c8i[3] + c8i[4];

        for band in 1..3 {
            let hb = band * 13;
            let er = 0.5 * ps.hyb_hist_re[hb + 6];
            let ei = 0.5 * ps.hyb_hist_im[hb + 6];
            var or_v: f32 = 0.0;
            var oi_v: f32 = 0.0;
            var n:    i64 = 1;
            while n < 13 {
                let t = PS_P2_13[n];
                or_v += t * ps.hyb_hist_re[hb + n];
                oi_v += t * ps.hyb_hist_im[hb + n];
                n += 2;
            }
            if band == 1 {
                m_hyb_re[6] = er - or_v; m_hyb_im[6] = ei - oi_v;
                m_hyb_re[7] = er + or_v; m_hyb_im[7] = ei + oi_v;
            } else {
                m_hyb_re[8] = er + or_v; m_hyb_im[8] = ei + oi_v;
                m_hyb_re[9] = er - or_v; m_hyb_im[9] = ei - oi_v;
            }
        }
        return;
    }

    ps_hyb_fir(ps, 0, 12, PS_P12_W_RE[..], PS_P12_W_IM[..], m_hyb_re, m_hyb_im, 0);
    ps_hyb_fir(ps, 1, 8, PS_P8_W_RE[..], PS_P8_W_IM[..], m_hyb_re, m_hyb_im, 12);
    ps_hyb_fir(ps, 2, 4, PS_P4_W_RE[..], PS_P4_W_IM[..], m_hyb_re, m_hyb_im, 20);
    ps_hyb_fir(ps, 3, 4, PS_P4_W_RE[..], PS_P4_W_IM[..], m_hyb_re, m_hyb_im, 24);
    ps_hyb_fir(ps, 4, 4, PS_P4_W_RE[..], PS_P4_W_IM[..], m_hyb_re, m_hyb_im, 28);
}

// Steps one 3-stage fractional allpass decorrelator channel `u` (`0 <= u < AAC_PS_AP_CHANS`).
fn ps_allpass_step(
    ps:     AacPsState&,
    u:      i64,
    xr:     f32,
    xi:     f32,
    phi_r:  f32,
    phi_i:  f32,
    q_re:   const f32[:],
    q_im:   const f32[:],
    q_base: i64,
    g:      f32,
) -> f32, f32 {
    guard u >= 0 && u < AAC_PS_AP_CHANS else { return 0.0, 0.0; }
    guard q_base >= 0 && q_base + 3 <= q_re.len && q_base + 3 <= q_im.len else { return 0.0, 0.0; }
    let d0_p = (ps.ap_d0_pos as i64) & 1;
    let d0_i = u * 2 + d0_p;
    guard d0_i >= 0 && d0_i < 110 else { return 0.0, 0.0; }
    let d0r = ps.ap_d0_re[d0_i];
    let d0i = ps.ap_d0_im[d0_i];
    ps.ap_d0_re[d0_i] = xr;
    ps.ap_d0_im[d0_i] = xi;
    var vr = d0r * phi_r - d0i * phi_i;
    var vi = d0r * phi_i + d0i * phi_r;

    let i0 = ps.ap_idx0 as i64;
    let i1 = ps.ap_idx1 as i64;
    let i2 = ps.ap_idx2 as i64;
    guard i0 >= 0 && i0 < 3 && i1 >= 0 && i1 < 4 && i2 >= 0 && i2 < 5 else { return 0.0, 0.0; }
    let qb = q_re[q_base..q_base + 3];
    let qbi = q_im[q_base..q_base + 3];

    for m in 3 {
        let a = g * PS_ALLPASS_A[m];
        let qr = qb[m];
        let qi = qbi[m];
        var vor: f32 = 0.0;
        var voi: f32 = 0.0;
        var idx: i64 = 0;
        if m == 0 {
            idx = u * 3 + i0;
            guard idx >= 0 && idx < 165 else { break; }
            vor = ps.ap_link0_re[idx]; voi = ps.ap_link0_im[idx];
        } else if m == 1 {
            idx = u * 4 + i1;
            guard idx >= 0 && idx < 220 else { break; }
            vor = ps.ap_link1_re[idx]; voi = ps.ap_link1_im[idx];
        } else {
            idx = u * 5 + i2;
            guard idx >= 0 && idx < 275 else { break; }
            vor = ps.ap_link2_re[idx]; voi = ps.ap_link2_im[idx];
        }
        let cqr = qr * vor + qi * voi;
        let cqi = qr * voi - qi * vor;
        let vnr = vr - a * cqr;
        let vni = vi - a * cqi;
        if m == 0 {
            ps.ap_link0_re[idx] = vnr; ps.ap_link0_im[idx] = vni;
        } else if m == 1 {
            ps.ap_link1_re[idx] = vnr; ps.ap_link1_im[idx] = vni;
        } else {
            ps.ap_link2_re[idx] = vnr; ps.ap_link2_im[idx] = vni;
        }
        let qnr = qr * vnr - qi * vni;
        let qni = qr * vni + qi * vnr;
        vr = a * qnr + vor;
        vi = a * qni + voi;
    }
    return vr, vi;
}

// Freestanding `sqrt(x)` in `f64` (one `f32` seed + Newton refinement, zero libm).
inline fn ps_sqrt_f64(x: f64) -> f64 {
    guard x > 0.0 else { return 0.0; }
    var r: f64 = aac_sqrt_f32(x as f32);
    if r > 0.0 {
        r = 0.5 * (r + x / r);
        r = 0.5 * (r + x / r);
    }
    return r;
}

struct PsComplex {
    re: f64 = 0.0,
    im: f64 = 0.0,
}

// Returns the smoothed unit phasor for IPD/OPD indices `(older, old, cur)` weighted `0.25, 0.5, 1.0`.
inline fn ps_pd_smooth(hist: u8, cur: i64) -> PsComplex {
    let p0 = ((hist as i64) >> 3) & 7;
    let p1 = (hist as i64) & 7;
    let p2 = cur & 7;
    let re: f64 = 0.25 * PS_IPD_OPD_COS[p0] + 0.5 * PS_IPD_OPD_COS[p1] + PS_IPD_OPD_COS[p2];
    let im: f64 = 0.25 * PS_IPD_OPD_SIN[p0] + 0.5 * PS_IPD_OPD_SIN[p1] + PS_IPD_OPD_SIN[p2];
    let mag = ps_sqrt_f64(re * re + im * im);
    guard mag > 0.0 else { return PsComplex { re: 1.0, im: 0.0 }; }
    return PsComplex { re: re / mag, im: im / mag };
}

// Computes target 2x2 complex stereo mixing matrix (`H11..H22`) for PS envelope `env_idx`.
// `h11/h12` weight `(M, D)` into Left and `h21/h22` weight `(M, D)` into Right; updates IPD/OPD smoothing history.
fn ps_calc_env_matrices(
    ps:      AacPsState&,
    env_idx: i64,
    h11_re:  f32[:],
    h11_im:  f32[:],
    h12_re:  f32[:],
    h12_im:  f32[:],
    h21_re:  f32[:],
    h21_im:  f32[:],
    h22_re:  f32[:],
    h22_im:  f32[:],
) {
    let n_par: i64 = if ps.use34 { 34 } else { 20 };
    let n_ipd: i64 = if ps.use34 { 17 } else { 11 };
    let type_b = ps.icc_mode >= 3;
    let e_par = env_idx * AAC_PS_MAX_BANDS;
    let e_ipd = env_idx * AAC_PS_MAX_IPDOPD;

    for b in n_par {
        let iid_i: i64 = ps.iid[e_par + b];
        let c: f64 = if ps.iid_quant {
            PS_IID_SCALE_FINE[clamp(iid_i + 15, 0, 30)]
        } else {
            PS_IID_SCALE_COARSE[clamp(iid_i + 7, 0, 14)]
        };
        let icc_i = clamp(ps.icc[e_par + b] as i64, 0, 7);

        var h11r: f64 = 0.0;
        var h12r: f64 = 0.0;
        var h21r: f64 = 0.0;
        var h22r: f64 = 0.0;
        if !type_b {
            let c1 = ps_sqrt_f64(2.0 / (1.0 + c * c));
            let c2 = c * c1;
            let alpha: f64 = PS_ICC_HALF_ACOS[icc_i];
            let beta = alpha * (c1 - c2) * 0.7071067811865475;
            h11r = c2 * ps_cos_f64(beta + alpha);
            h12r = c2 * ps_sin_f64(beta + alpha);
            h21r = c1 * ps_cos_f64(beta - alpha);
            h22r = c1 * ps_sin_f64(beta - alpha);
        } else {
            let rho_raw: f64 = PS_ICC_ALPHA[icc_i];
            let rho = max(rho_raw, 0.05);
            var alpha = 0.5 * ps_atan2_f64(2.0 * c * rho, c * c - 1.0);
            let mu0 = c + 1.0 / c;
            let mu = ps_sqrt_f64(1.0 + (4.0 * rho * rho - 4.0) / (mu0 * mu0));
            let gamma = ps_atan2_f64(ps_sqrt_f64((1.0 - mu) / (1.0 + mu)), 1.0);
            if alpha < 0.0 { alpha += PS_HALF_PI; }
            let ca = ps_cos_f64(alpha);
            let sa = ps_sin_f64(alpha);
            let cg = ps_cos_f64(gamma);
            let sg = ps_sin_f64(gamma);
            let sq2: f64 = 1.4142135623730951;
            h11r = sq2 * ca * cg;
            h12r = -sq2 * sa * sg;
            h21r = sq2 * sa * cg;
            h22r = sq2 * ca * sg;
        }

        if ps.enable_ipdopd && ps.nr_ipdopd > 0 && b < n_ipd {
            let opd_cur = (ps.opd[e_ipd + b] as i64) & 7;
            let ipd_cur = (ps.ipd[e_ipd + b] as i64) & 7;
            let o = ps_pd_smooth(ps.opd_hist[b], opd_cur);
            let i = ps_pd_smooth(ps.ipd_hist[b], ipd_cur);
            ps.opd_hist[b] = ((((ps.opd_hist[b] as i64) << 3) | opd_cur) & 0x3F) as! u8;
            ps.ipd_hist[b] = ((((ps.ipd_hist[b] as i64) << 3) | ipd_cur) & 0x3F) as! u8;
            let r_re = o.re * i.re - o.im * i.im;
            let r_im = o.re * i.im + o.im * i.re;
            h11_re[b] = (h11r * o.re) as f32; h11_im[b] = (h11r * o.im) as f32;
            h12_re[b] = (h12r * o.re) as f32; h12_im[b] = (h12r * o.im) as f32;
            h21_re[b] = (h21r * r_re) as f32; h21_im[b] = (h21r * r_im) as f32;
            h22_re[b] = (h22r * r_re) as f32; h22_im[b] = (h22r * r_im) as f32;
        } else {
            h11_re[b] = h11r as f32; h11_im[b] = 0.0;
            h12_re[b] = h12r as f32; h12_im[b] = 0.0;
            h21_re[b] = h21r as f32; h21_im[b] = 0.0;
            h22_re[b] = h22r as f32; h22_im[b] = 0.0;
        }
    }
}

// Resets SBR channel QMF history and temporal smoothing state in place (keeps element headers).
fn sbr_reset_channels(sbr: AacSbrState&) {
    for c in AAC_MAX_CHANNELS {
        sbr_reset_one_chan(sbr.ch[c]);
    }
    ps_reset_channels(sbr.ps);
    sbr.scratch.stage_cnt = 0;
}

// Resets SBR channel smoothing, QMF history, and element headers in place.
fn sbr_reset_state(sbr: AacSbrState&) {
    for e in AAC_SBR_MAX_ELEM {
        sbr.elem[e].has_hdr = false;
    }
    ps_reset_state(sbr.ps);
    sbr_reset_channels(sbr);
}

// Flushes overlap-add, PNS, and SBR time/filterbank history for seeking while keeping stream format & headers.
fn flush_for_seek(dec: AacDecoder&) {
    dec.frames_seen = 0;
    dec.pns_rng = 0x13579BDF;
    for i in AAC_MAX_CHANNELS {
        dec.prev_win_shape[i] = 0;
        dec.chan_is_lfe[i] = false;
    }
    if dec.overlap_dirty {
        for i in 8192 {
            dec.overlap[i] = 0.0;
        }
        dec.overlap_dirty = false;
    }
    let ch_lim: i64 = min(dec.sbr_ch_dirty as i64, AAC_MAX_CHANNELS);
    for c in ch_lim {
        sbr_reset_one_chan(dec.sbr.ch[c]);
    }
    for c in ch_lim..AAC_MAX_CHANNELS {
        sbr_reset_one_chan_scalars(dec.sbr.ch[c]);
    }
    dec.sbr_ch_dirty = 0;
    if dec.ps_dirty {
        ps_reset_channels(dec.sbr.ps);
    }
    dec.sbr.scratch.stage_cnt = 0;
}

// Resets overlap-add history, window shapes, and initialization state (preserves `downmix_stereo`).
fn reset(dec: AacDecoder&) {
    dec.last_header = AacAdtsHeader { .. };
    dec.sample_rate = 0;
    dec.core_sample_rate = 0;
    dec.sbr_sample_rate = 0;
    dec.sr_idx = 0;
    dec.sbr_sr_idx = -1;
    dec.channels = 0;
    dec.raw_channels = 0;
    dec.channel_config = 0;
    dec.is_adts = false;
    dec.initialized = false;
    dec.sbr_present = false;
    dec.sbr_explicit_off = false;
    dec.ps_present = false;
    dec.ps_explicit_off = false;
    dec.has_asc_pce = false;
    dec.core_frame_len = AAC_FRAME_SAMPLES;
    dec.samples_per_frame = AAC_FRAME_SAMPLES;
    dec.frames_seen = 0;
    dec.pns_rng = 0x13579BDF;
    for i in AAC_MAX_CHANNELS {
        dec.ch_map[i] = i as! u8;
        dec.prev_win_shape[i] = 0;
        dec.chan_is_lfe[i] = false;
    }
    if dec.overlap_dirty {
        for i in 8192 {
            dec.overlap[i] = 0.0;
        }
        dec.overlap_dirty = false;
    }
    for e in AAC_SBR_MAX_ELEM {
        dec.sbr.elem[e].has_hdr = false;
    }
    if dec.ps_dirty {
        ps_reset_state(dec.sbr.ps);
        dec.ps_dirty = false;
    }
    let ch_lim: i64 = min(dec.sbr_ch_dirty as i64, AAC_MAX_CHANNELS);
    for c in ch_lim {
        sbr_reset_one_chan(dec.sbr.ch[c]);
    }
    for c in ch_lim..AAC_MAX_CHANNELS {
        sbr_reset_one_chan_scalars(dec.sbr.ch[c]);
    }
    dec.sbr_ch_dirty = 0;
    dec.sbr.scratch.stage_cnt = 0;
}

// Converts decoder state to the unified `AudioStreamInfo` descriptor.
fn to_audio_info(dec: const AacDecoder&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.AacAdts,
        sample_rate:     dec.sample_rate,
        channels:        dec.channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Converts a parsed `AacAdtsHeader` to the unified `AudioStreamInfo` descriptor.
fn to_audio_info(hdr: const AacAdtsHeader&) -> AudioStreamInfo {
    return AudioStreamInfo {
        format:          AudioFormat.AacAdts,
        sample_rate:     hdr.sample_rate,
        channels:        hdr.channels,
        bits_per_sample: 32,
        total_frames:    0,
    };
}

// Maps an explicit MPEG-4 sampling frequency (Hz) to the standard SFB table index (0..12, ISO 14496-3 Table 4.85).
fn aac_sr_to_index(sample_rate: u32) -> i64 {
    if sample_rate >= 92017 { return 0; }
    if sample_rate >= 75132 { return 1; }
    if sample_rate >= 55426 { return 2; }
    if sample_rate >= 46009 { return 3; }
    if sample_rate >= 37566 { return 4; }
    if sample_rate >= 27713 { return 5; }
    if sample_rate >= 23004 { return 6; }
    if sample_rate >= 18783 { return 7; }
    if sample_rate >= 13856 { return 8; }
    if sample_rate >= 11502 { return 9; }
    if sample_rate >= 9391 { return 10; }
    return 11;
}

// Parses and validates a 7/9-byte AAC ADTS frame header.
//
// Example:
//   let hdr, err = kometa_codec::aac_parse_adts_header(frame);
fn aac_parse_adts_header(src: const u8[:]) -> AacAdtsHeader, CodecError {
    var hdr = AacAdtsHeader {};
    guard src.len >= AAC_ADTS_MIN_HDR else { return hdr, CodecError.NeedMoreInput; }

    let b0 = src[0];
    let b1 = src[1];
    let b2 = src[2];
    let b3 = src[3];
    let b4 = src[4];
    let b5 = src[5];
    let b6 = src[6];

    guard b0 == 0xFF && (b1 & AAC_ADTS_SYNC_B1_MASK) == AAC_ADTS_SYNC_B1_VAL else {
        return hdr, CodecError.InvalidMagic;
    }

    let profile: u8 = (b2 >> 6) & 0x03;
    guard profile == 1 else { return hdr, CodecError.UnsupportedFormat; }

    let sr_idx: i64 = (b2 >> 2) & 0x0F;
    guard sr_idx >= 0 && sr_idx < 13 else { return hdr, CodecError.UnsupportedSampleRate; }

    let ch_cfg: u8 = ((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03);
    guard ch_cfg <= 7 else { return hdr, CodecError.UnsupportedChannelLayout; }

    let prot_absent = (b1 & 0x01) != 0;
    let num_rdb: i64 = b6 & 0x03;
    let num_blocks = num_rdb + 1;
    let header_bytes: i64 = if prot_absent {
        AAC_ADTS_MIN_HDR
    } else if num_rdb == 0 {
        AAC_ADTS_CRC_HDR
    } else {
        AAC_ADTS_MIN_HDR + 2 * num_rdb + 2
    };

    let len_hi:    i64 = b3 & 0x03;
    let len_mid:   i64 = b4;
    let len_lo:    i64 = (b5 >> 5) & 0x07;
    let frame_len: i64 = (len_hi << 11) | (len_mid << 3) | len_lo;
    guard frame_len >= header_bytes else { return hdr, CodecError.InvalidHeader; }

    hdr.is_mpeg2 = (b1 & 0x08) != 0;
    hdr.protection_absent = prot_absent;
    hdr.profile = profile;
    hdr.sr_idx = sr_idx;
    hdr.sample_rate = AAC_SAMPLE_RATES[sr_idx];
    hdr.channel_config = ch_cfg;
    hdr.channels = if ch_cfg == 7 { 8 } else { ch_cfg };
    hdr.frame_bytes = frame_len;
    hdr.header_bytes = header_bytes;
    hdr.num_raw_blocks = num_blocks;
    hdr.samples_per_frame = num_blocks * AAC_FRAME_SAMPLES;
    return hdr, CodecError.None;
}

// Scans forward from `start_off` (skipping a leading ID3v2 tag if present) for a validated ADTS frame.
//
// Example:
//   let off, hdr, ok = kometa_codec::aac_find_adts_sync(stream, 0);
fn aac_find_adts_sync(src: const u8[:], start_off: i64) -> i64, AacAdtsHeader, bool {
    var hdr = AacAdtsHeader {};
    guard start_off >= 0 && start_off < src.len else { return 0, hdr, false; }
    var pos = start_off;

    if pos + 10 <= src.len && src[pos] == 'I' && src[pos + 1] == 'D' && src[pos + 2] == '3' {
        let s0: i64 = src[pos + 6] & 0x7F;
        let s1: i64 = src[pos + 7] & 0x7F;
        let s2: i64 = src[pos + 8] & 0x7F;
        let s3: i64 = src[pos + 9] & 0x7F;
        let body = (s0 << 21) | (s1 << 14) | (s2 << 7) | s3;
        let footer: i64 = if (src[pos + 5] & 0x10) != 0 { 10 } else { 0 };
        let next_pos = pos + 10 + body + footer;
        if next_pos <= src.len {
            pos = next_pos;
        }
    }

    while pos + AAC_ADTS_MIN_HDR <= src.len {
        if src[pos] == 0xFF && (src[pos + 1] & AAC_ADTS_SYNC_B1_MASK) == AAC_ADTS_SYNC_B1_VAL {
            let parsed, err = aac_parse_adts_header(src[pos..]);
            if err.ok() {
                let next_frame = pos + parsed.frame_bytes;
                if next_frame + AAC_ADTS_MIN_HDR <= src.len {
                    let next_hdr, next_err = aac_parse_adts_header(src[next_frame..]);
                    if next_err.ok() && next_hdr.sample_rate == parsed.sample_rate &&
                       next_hdr.profile == parsed.profile {
                        return pos, parsed, true;
                    }
                } else if next_frame <= src.len {
                    return pos, parsed, true;
                }
            }
        }
        pos += 1;
    }
    return 0, hdr, false;
}

// Parses a `program_config_element()` from `br`, returning `(sr_idx, total_channels, err)`
// and optionally populating `pce_map[0..6]` when `pce_map.len >= 6`.
fn aac_parse_pce_mapped(br: BitReader&, src: const u8[:], pce_map: u8[:]) -> i64, u8, CodecError {
    let _tag, ok0 = br.read_u32(src, 4);
    let _obj, ok1 = br.read_u32(src, 2);
    let sr_idx, ok2 = br.read_u32(src, 4);
    let n_front, ok3 = br.read_u32(src, 4);
    let n_side, ok4 = br.read_u32(src, 4);
    let n_back, ok5 = br.read_u32(src, 4);
    let n_lfe, ok6 = br.read_u32(src, 2);
    let n_assoc, ok7 = br.read_u32(src, 3);
    let n_cc, ok8 = br.read_u32(src, 4);
    guard ok0 && ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7 && ok8 else {
        return 0, 0, CodecError.CorruptedBitstream;
    }
    guard sr_idx < 13 else { return 0, 0, CodecError.UnsupportedSampleRate; }

    let mono_mix, ok_mm = br.read_u32(src, 1);
    guard ok_mm else { return 0, 0, CodecError.CorruptedBitstream; }
    if mono_mix != 0 {
        let _, ok_m = br.read_u32(src, 4);
        guard ok_m else { return 0, 0, CodecError.CorruptedBitstream; }
    }
    let stereo_mix, ok_sm = br.read_u32(src, 1);
    guard ok_sm else { return 0, 0, CodecError.CorruptedBitstream; }
    if stereo_mix != 0 {
        let _, ok_s = br.read_u32(src, 4);
        guard ok_s else { return 0, 0, CodecError.CorruptedBitstream; }
    }
    let matrix_mix, ok_mx = br.read_u32(src, 1);
    guard ok_mx else { return 0, 0, CodecError.CorruptedBitstream; }
    if matrix_mix != 0 {
        let _, ok_x = br.read_u32(src, 3);
        guard ok_x else { return 0, 0, CodecError.CorruptedBitstream; }
    }

    var total_ch: u32 = 0;
    var front_ch: u32 = 0;
    var front_has_cpe = false;
    var front_first_sce = false;
    var cpe_idx0: i64 = -1;
    var cpe_idx1: i64 = -1;
    var sce_idx:  i64 = -1;
    for i in n_front {
        let v, ok_v = br.read_u32(src, 5);
        guard ok_v else { return 0, 0, CodecError.CorruptedBitstream; }
        let is_cpe = (v & 0x10) != 0;
        if is_cpe {
            if !front_has_cpe && total_ch + 2 <= AAC_MAX_CHANNELS {
                cpe_idx0 = total_ch;
                cpe_idx1 = total_ch + 1;
            }
            front_has_cpe = true;
        } else {
            if i == 0 { front_first_sce = true; }
            if sce_idx < 0 && total_ch + 1 <= AAC_MAX_CHANNELS {
                sce_idx = total_ch;
            }
        }
        let dc: u32 = if is_cpe { 2 } else { 1 };
        front_ch += dc;
        total_ch += dc;
    }
    for _ in (n_side + n_back) {
        let v, ok_v = br.read_u32(src, 5);
        guard ok_v else { return 0, 0, CodecError.CorruptedBitstream; }
        total_ch += if (v & 0x10) != 0 { 2 } else { 1 };
    }
    for _ in n_lfe {
        let _, ok_l = br.read_u32(src, 4);
        guard ok_l else { return 0, 0, CodecError.CorruptedBitstream; }
        total_ch += 1;
    }
    for _ in n_assoc {
        let _, ok_a = br.read_u32(src, 4);
        guard ok_a else { return 0, 0, CodecError.CorruptedBitstream; }
    }
    for _ in n_cc {
        let _, ok_c = br.read_u32(src, 5);
        guard ok_c else { return 0, 0, CodecError.CorruptedBitstream; }
    }

    br.align_byte();
    let comment_bytes, ok_cb = br.read_u32(src, 8);
    guard ok_cb else { return 0, 0, CodecError.CorruptedBitstream; }
    for _ in comment_bytes {
        let _, ok_b = br.read_u32(src, 8);
        guard ok_b else { return 0, 0, CodecError.CorruptedBitstream; }
    }

    let ch_u8: u8 = if total_ch <= 255 { total_ch as! u8 } else { 255 };
    if pce_map.len >= 8 {
        if total_ch >= 3 && total_ch <= 8 && front_ch == 3 && front_has_cpe && front_first_sce {
            aac_fill_ch_map(ch_u8, pce_map);
        } else {
            aac_fill_ch_map(1, pce_map);
            if front_ch == 3 && front_has_cpe && cpe_idx0 >= 0 && cpe_idx1 >= 0 && sce_idx >= 0 && total_ch <= 8 {
                pce_map[cpe_idx0] = 0;
                pce_map[cpe_idx1] = 1;
                pce_map[sce_idx] = 2;
                if total_ch == 6 && n_lfe == 1 {
                    pce_map[3] = 4;
                    pce_map[4] = 5;
                    pce_map[5] = 3;
                } else if total_ch == 8 && n_lfe == 1 {
                    pce_map[3] = 6;
                    pce_map[4] = 7;
                    pce_map[5] = 4;
                    pce_map[6] = 5;
                    pce_map[7] = 3;
                }
            }
        }
    }
    return sr_idx, ch_u8, CodecError.None;
}

// Reads an AudioSpecificConfig sampling frequency index (4 bits) or explicit 24-bit frequency.
fn aac_asc_read_sr(br: BitReader&, asc: const u8[:]) -> i64, u32, CodecError {
    let sf_idx, ok = br.read_u32(asc, 4);
    guard ok else { return 0, 0, CodecError.InvalidHeader; }
    if sf_idx == 15 {
        let sr_raw, ok_sr = br.read_u32(asc, 24);
        guard ok_sr else { return 0, 0, CodecError.InvalidHeader; }
        guard sr_raw >= 7350 && sr_raw <= 96000 else { return 0, 0, CodecError.UnsupportedSampleRate; }
        return aac_sr_to_index(sr_raw), sr_raw, CodecError.None;
    }
    guard sf_idx < 13 else { return 0, 0, CodecError.UnsupportedSampleRate; }
    return sf_idx, AAC_SAMPLE_RATES[sf_idx], CodecError.None;
}

// Reads an AudioObjectType (5 bits, or 31 + 6 bits extended).
fn aac_asc_read_aot(br: BitReader&, asc: const u8[:]) -> u32, bool {
    var aot, ok = br.read_u32(asc, 5);
    guard ok else { return 0, false; }
    if aot == 31 {
        let ext, ok_ext = br.read_u32(asc, 6);
        guard ok_ext else { return 0, false; }
        aot = 32 + ext;
    }
    return aot, true;
}

// Parses a 2-byte+ MPEG-4 `AudioSpecificConfig` (ISO/IEC 14496-3 Section 1.6.2.1),
// supporting AAC-LC (`AOT 2`), HE-AAC (`AOT 5`), HE-AACv2 (`AOT 29`), and explicit SBR/PS sync extensions (`0x2b7` / `0x548`).
//
// Example:
//   let cfg, err = kometa_codec::aac_parse_audio_specific_config([0x12, 0x10]);
fn aac_parse_audio_specific_config(asc: const u8[:]) -> AacAudioConfig, CodecError {
    var cfg = AacAudioConfig {};
    guard asc.len >= 2 else { return cfg, CodecError.NeedMoreInput; }

    var br = BitReader {};
    let aot, ok0 = aac_asc_read_aot(br, asc);
    guard ok0 else { return cfg, CodecError.InvalidHeader; }
    guard aot == AAC_AOT_LC || aot == AAC_AOT_SBR || aot == AAC_AOT_PS else {
        return cfg, CodecError.UnsupportedFormat;
    }

    var core_sr_idx, core_sr, sr_err = aac_asc_read_sr(br, asc);
    if !sr_err.ok() { return cfg, sr_err; }

    let ch_cfg, ok2 = br.read_u32(asc, 4);
    guard ok2 else { return cfg, CodecError.InvalidHeader; }
    guard ch_cfg <= 7 || ch_cfg == 12 else { return cfg, CodecError.UnsupportedChannelLayout; }

    var ext_aot:    u32 = aot;
    var ext_sr_idx: i64 = -1;
    var ext_sr:     u32 = 0;
    var sbr_pres:   i8  = -1;
    var ps_pres:    i8  = -1;

    if aot == AAC_AOT_SBR || aot == AAC_AOT_PS {
        sbr_pres = 1;
        if aot == AAC_AOT_PS {
            ps_pres = 1;
        }
        let es_idx, es_hz, es_err = aac_asc_read_sr(br, asc);
        if !es_err.ok() { return cfg, es_err; }
        ext_sr_idx = es_idx;
        ext_sr = es_hz;

        let e_aot, ok_ea = aac_asc_read_aot(br, asc);
        guard ok_ea else { return cfg, CodecError.InvalidHeader; }
        guard e_aot == AAC_AOT_LC else { return cfg, CodecError.UnsupportedFormat; }
        ext_aot = e_aot;
    }

    // GASpecificConfig (ISO 14496-3 Section 4.4.1.1).
    let frame_len_flag, ok3 = br.read_u32(asc, 1);
    let depends_core, ok4 = br.read_u32(asc, 1);
    guard ok3 && ok4 else { return cfg, CodecError.InvalidHeader; }

    if depends_core != 0 {
        let _, ok_cd = br.read_u32(asc, 14);
        guard ok_cd else { return cfg, CodecError.InvalidHeader; }
    }
    var ext_flag: u32 = 0;
    if br.bits_remaining(asc) >= 1 {
        let ef, ok5 = br.read_u32(asc, 1);
        guard ok5 else { return cfg, CodecError.InvalidHeader; }
        ext_flag = ef;
    } else if aot != AAC_AOT_SBR && aot != AAC_AOT_PS {
        return cfg, CodecError.InvalidHeader;
    }
    let _ = ext_flag;

    var channels: u8 = if ch_cfg == 7 || ch_cfg == 12 { 8 } else { ch_cfg as! u8 };
    if ch_cfg == 0 && br.bits_remaining(asc) >= 32 {
        let pce_sr, pce_ch, pce_err = aac_parse_pce_mapped(br, asc, cfg.pce_map[..]);
        if !pce_err.ok() {
            return cfg, pce_err;
        }
        guard pce_ch >= 1 && pce_ch <= 8 else { return cfg, CodecError.UnsupportedChannelLayout; }
        channels = pce_ch;
        core_sr_idx = pce_sr;
        core_sr = AAC_SAMPLE_RATES[core_sr_idx];
        cfg.has_pce_map = true;
    }

    // Backward-compatible explicit SBR/PS sync extension (`0x2b7` / `0x548`).
    if aot == AAC_AOT_LC && br.bits_remaining(asc) >= 16 {
        let sync1, ok_s1 = br.read_u32(asc, 11);
        if ok_s1 && sync1 == 0x2B7 {
            let e_aot, ok_ea = aac_asc_read_aot(br, asc);
            guard ok_ea else { return cfg, CodecError.InvalidHeader; }
            if e_aot == AAC_AOT_SBR {
                let sbr_f, ok_sf = br.read_u32(asc, 1);
                guard ok_sf else { return cfg, CodecError.InvalidHeader; }
                sbr_pres = sbr_f as! i8;
                ext_aot = e_aot;
                if sbr_f != 0 {
                    let es_idx, es_hz, es_err = aac_asc_read_sr(br, asc);
                    if !es_err.ok() { return cfg, es_err; }
                    ext_sr_idx = es_idx;
                    ext_sr = es_hz;
                    if br.bits_remaining(asc) >= 12 {
                        let sync2, ok_s2 = br.read_u32(asc, 11);
                        if ok_s2 && sync2 == 0x548 {
                            let ps_f, ok_pf = br.read_u32(asc, 1);
                            guard ok_pf else { return cfg, CodecError.InvalidHeader; }
                            ps_pres = ps_f as! i8;
                        }
                    }
                }
            }
        }
    }

    cfg.object_type = aot as! u8;
    cfg.ext_aot = ext_aot as! u8;
    cfg.core_sr_idx = core_sr_idx;
    cfg.core_sample_rate = core_sr;
    cfg.ext_sr_idx = ext_sr_idx;
    cfg.ext_sample_rate = ext_sr;
    cfg.sbr_present = sbr_pres;
    cfg.ps_present = ps_pres;
    cfg.sr_idx = core_sr_idx;
    cfg.sample_rate = if sbr_pres == 1 && ext_sr > 0 { ext_sr } else { core_sr };
    cfg.channel_config = ch_cfg as! u8;
    cfg.channels = channels;
    cfg.frame_length_flag = frame_len_flag as! u8;
    let core_len: i64 = if frame_len_flag != 0 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    cfg.frame_length = if sbr_pres == 1 { core_len * 2 } else { core_len };
    return cfg, CodecError.None;
}

// Initializes `dec` from a raw MPEG-4 `AudioSpecificConfig` payload (e.g. MP4 `esds` descriptor).
//
// Example:
//   var dec = kometa_codec::AacDecoder { .. };
//   let err = dec.init_raw_asc([0x12, 0x10]);
fn init_raw_asc(dec: AacDecoder&, asc: const u8[:]) -> CodecError {
    dec.reset();
    let cfg, err = aac_parse_audio_specific_config(asc);
    if !err.ok() {
        return err;
    }
    dec.sr_idx = cfg.core_sr_idx;
    dec.core_sample_rate = cfg.core_sample_rate;
    dec.sbr_sr_idx = cfg.ext_sr_idx;
    dec.sbr_sample_rate = cfg.ext_sample_rate;
    dec.sample_rate = cfg.sample_rate;
    dec.sbr_present = cfg.sbr_present == 1;
    dec.sbr_explicit_off = cfg.sbr_present == 0;
    dec.ps_present = cfg.ps_present == 1;
    dec.ps_explicit_off = cfg.ps_present == 0 || cfg.sbr_present == 0;
    dec.core_frame_len = if cfg.frame_length_flag != 0 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    dec.samples_per_frame = cfg.frame_length;
    dec.channel_config = cfg.channel_config;
    dec.raw_channels = cfg.channels;
    dec.channels = if dec.ps_present && cfg.channels == 1 {
        2
    } else if dec.downmix_stereo && cfg.channels > 2 {
        2
    } else {
        cfg.channels
    };
    dec.has_asc_pce = cfg.has_pce_map;
    if cfg.has_pce_map {
        for c in AAC_MAX_CHANNELS {
            dec.ch_map[c] = cfg.pce_map[c];
        }
    } else {
        aac_fill_ch_map(cfg.channel_config, dec.ch_map[..]);
    }
    dec.is_adts = false;
    dec.initialized = true;
    return CodecError.None;
}

// Decodes one Huffman symbol from `lut` starting at `root_off` (`stage0_w` bits initial, up to 4 stages).
// Returns `AAC_HUFF_INVALID` on truncated or invalid codewords.
fn aac_huff_decode_slow(
    br:       BitReader&,
    src:      const u8[:],
    lut:      const u32[:],
    root_off: i64,
    stage0_w: i32 = 7,
) -> u32 {
    var off = root_off;
    var w: i32 = stage0_w;
    for _ in 4 {
        if br.bit_count < w {
            br.refill(src);
        }
        guard w >= 1 && w <= 32 else { return AAC_HUFF_INVALID; }
        let peek = br.peek_u32(w) as i64;
        let idx = off + peek;
        guard idx >= 0 && idx < lut.len else { return AAC_HUFF_INVALID; }
        let entry = lut[idx];
        if (entry & 0x80000000) == 0 {
            let clen = ((entry >> 24) & 0x0F) as! i32;
            guard clen >= 1 && br.bit_count >= clen else { return AAC_HUFF_INVALID; }
            br.consume(clen);
            return entry & 0x00FFFFFF;
        }
        guard br.bit_count >= w else { return AAC_HUFF_INVALID; }
        br.consume(w);
        w = ((entry >> 24) & 0x0F) as! i32;
        off = entry & 0x00FFFFFF;
    }
    return AAC_HUFF_INVALID;
}

// Fast stage-0 inline Huffman decode using 9-bit `AAC_HUFF_LUT`, falling back to `aac_huff_decode_slow`.
inline fn aac_huff_decode(br: BitReader&, src: const u8[:], root_off: i64) -> u32 {
    if br.bit_count < 16 {
        br.refill(src);
    }
    if br.bit_count >= 9 {
        let peek = (br.bit_buf >> 55) as! i64;
        let idx = root_off + peek;
        if idx >= 0 && idx < AAC_HUFF_LUT.len {
            let entry = AAC_HUFF_LUT[idx];
            if (entry & 0x80000000) == 0 {
                let clen = ((entry >> 24) & 0x0F) as! i32;
                guard clen >= 1 && br.bit_count >= clen else { return AAC_HUFF_INVALID; }
                br.bit_buf <<= (clen as! u64);
                br.bit_count -= clen;
                return entry & 0x00FFFFFF;
            }
        }
    }
    return aac_huff_decode_slow(br, src, AAC_HUFF_LUT[..], root_off, 9);
}

inline fn aac_read_bit(br: BitReader&, src: const u8[:]) -> i32 {
    if br.bit_count == 0 {
        br.refill(src);
        if br.bit_count == 0 {
            return -1;
        }
    }
    let bit = (br.bit_buf >> 63) as! i32;
    br.bit_buf <<= 1;
    br.bit_count -= 1;
    return bit;
}

// Decodes one signed SBR delta symbol from codebook `cb_idx` (0..9), or `AAC_HUFF_DELTA_INVALID`.
inline fn sbr_huff_decode(br: BitReader&, src: const u8[:], cb_idx: i64) -> i32 {
    guard cb_idx >= 0 && cb_idx < 10 else { return AAC_HUFF_DELTA_INVALID; }
    let raw = aac_huff_decode_slow(br, src, SBR_HUFF_LUT[..], SBR_HUFF_ROOT[cb_idx], 7);
    guard raw != AAC_HUFF_INVALID else { return AAC_HUFF_DELTA_INVALID; }
    return (raw as! i32) - 64;
}

// Reads an AAC codebook-11 escape magnitude (`1..1` prefix + `0` + `(n + 4)` bits -> `16..8191`, or `-1`).
inline fn aac_read_escape(br: BitReader&, src: const u8[:]) -> i32 {
    var n: i32 = 0;
    loop {
        if br.bit_count == 0 {
            br.refill(src);
            guard br.bit_count > 0 else { return -1; }
        }
        let inv = ~br.bit_buf;
        if inv != 0 {
            let ones = clz(inv) as! i32;
            if ones < br.bit_count {
                let total = n + ones;
                guard total <= 8 else { return -1; }
                br.consume(ones + 1);
                let bits = total + 4;
                let word, ok = br.read_u32(src, bits);
                guard ok else { return -1; }
                let val: i32 = (1 << bits) + (word as! i32);
                guard val <= 8191 else { return -1; }
                return val;
            }
        }
        n += br.bit_count;
        guard n <= 8 else { return -1; }
        br.bit_buf = 0;
        br.bit_count = 0;
    }
}

// Inline zero-call MSB-first refill helper for leaf AAC Huffman/spectral loops.
checkfree inline fn aac_leaf_refill(bpos: i64&, bbuf: u64&, bcnt: i32&, src: const u8[:]) {
    let bp = bpos;
    if bp >= 0 && bp < src.len - 3 {
        let word: u64 = ((src[bp] as u64) << 24) | ((src[bp + 1] as u64) << 16) |
            ((src[bp + 2] as u64) << 8) | src[bp + 3];
        bbuf |= word << ((32 - bcnt) as! u64);
        bcnt += 32;
        bpos = bp + 4;
    } else {
        var bp2 = bp;
        while bcnt <= 56 {
            if bp2 < 0 || bp2 >= src.len {
                break;
            }
            let b: u64 = src[bp2];
            bbuf |= b << ((56 - bcnt) as! u64);
            bcnt += 8;
            bp2 += 1;
        }
        bpos = bp2;
    }
}

inline fn aac_huff_decode_regs(
    br:       BitReader&,
    src:      const u8[:],
    bpos:     i64&,
    bbuf:     u64&,
    bcnt:     i32&,
    root_lut: const u32[:],
    root_off: i64,
) -> u32 {
    if bcnt < 32 {
        aac_leaf_refill(bpos, bbuf, bcnt, src);
    }
    if bcnt >= 9 {
        let idx = ((bbuf >> 55) as! i64) & 511;
        let entry = root_lut[idx];
        if (entry & 0x80000000) == 0 {
            let clen = ((entry >> 24) & 0x0F) as! i32;
            bbuf <<= (clen as! u64);
            bcnt -= clen;
            return entry & 0x00FFFFFF;
        }
        let w2 = ((entry >> 24) & 0x0F) as! i32;
        let off2 = (entry & 0x00FFFFFF) as! i64;
        if w2 >= 1 && w2 <= 15 && bcnt >= 9 + w2 {
            let p2 = ((bbuf << 9) >> ((64 - w2) as! u64)) as! i64;
            let idx2 = off2 + p2;
            if idx2 >= 0 && idx2 < AAC_HUFF_LUT.len {
                let e2 = AAC_HUFF_LUT[idx2];
                if (e2 & 0x80000000) == 0 {
                    let clen2 = ((e2 >> 24) & 0x0F) as! i32;
                    if clen2 >= 1 && bcnt >= 9 + clen2 {
                        bbuf <<= ((9 + clen2) as! u64);
                        bcnt -= 9 + clen2;
                        return e2 & 0x00FFFFFF;
                    }
                }
            }
        }
    }
    br.byte_pos = bpos;
    br.bit_buf = bbuf;
    br.bit_count = bcnt;
    let sym = aac_huff_decode_slow(br, src, AAC_HUFF_LUT[..], root_off, 9);
    bpos = br.byte_pos;
    bbuf = br.bit_buf;
    bcnt = br.bit_count;
    return sym;
}

// Parses `ics_info()` (ISO 14496-3 Table 4.6) into `ics`.
fn aac_parse_ics_info(
    br:     BitReader&,
    src:    const u8[:],
    sr_idx: i64,
    is_960: bool,
    ics:    AacIcsState&,
) -> CodecError {
    guard sr_idx >= 0 && sr_idx < 13 else { return CodecError.UnsupportedSampleRate; }
    let res, ok0 = br.read_u32(src, 1);
    let wseq, ok1 = br.read_u32(src, 2);
    let wshp, ok2 = br.read_u32(src, 1);
    guard ok0 && ok1 && ok2 else { return CodecError.CorruptedBitstream; }
    guard res == 0 else { return CodecError.ReservedField; }

    ics.window_seq = wseq as! u8;
    ics.window_shape = wshp as! u8;
    ics.num_window_groups = 1;
    ics.group_len[0] = 1;

    if ics.window_seq == AAC_WIN_EIGHT_SHORT {
        let msfb, ok3 = br.read_u32(src, 4);
        let sfg, ok4 = br.read_u32(src, 7);
        guard ok3 && ok4 else { return CodecError.CorruptedBitstream; }
        ics.num_windows = 8;
        ics.num_swb = if is_960 { AAC_NUM_SWB_SHORT_120[sr_idx] } else { AAC_NUM_SWB_SHORT[sr_idx] };
        ics.tns_max_bands = if is_960 { AAC_TNS_MAX_BANDS_SHORT_120[sr_idx] } else { AAC_TNS_MAX_BANDS_SHORT[sr_idx] };
        ics.max_sfb = msfb;

        var g_idx: i64 = 0;
        for b in 7 {
            let bit = (sfg >> ((6 - b) as! u32)) & 1;
            if bit != 0 {
                ics.group_len[g_idx] += 1;
            } else {
                g_idx += 1;
                guard g_idx < AAC_MAX_GROUPS else { return CodecError.CorruptedBitstream; }
                ics.group_len[g_idx] = 1;
            }
        }
        ics.num_window_groups = g_idx + 1;
    } else {
        let msfb, ok3 = br.read_u32(src, 6);
        let pred, ok4 = br.read_u32(src, 1);
        guard ok3 && ok4 else { return CodecError.CorruptedBitstream; }
        guard pred == 0 else { return CodecError.UnsupportedFormat; }
        ics.num_windows = 1;
        ics.num_swb = if is_960 { AAC_NUM_SWB_LONG_960[sr_idx] } else { AAC_NUM_SWB_LONG[sr_idx] };
        ics.tns_max_bands = if is_960 { AAC_TNS_MAX_BANDS_LONG_960[sr_idx] } else { AAC_TNS_MAX_BANDS_LONG[sr_idx] };
        ics.max_sfb = msfb;
    }

    guard ics.max_sfb <= ics.num_swb else { return CodecError.CorruptedBitstream; }
    return CodecError.None;
}

// Parses `section_data()` (ISO 14496-3 Table 4.46) into `ics.sfb_cb` (`checkfree`).
checkfree fn aac_parse_section_data(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    let ng = ics.num_window_groups;
    let msfb = ics.max_sfb;
    guard ng >= 0 && ng <= 8 && msfb >= 0 && msfb <= 51 else { return CodecError.CorruptedBitstream; }
    let sfb_cb = ics.sfb_cb[..];
    guard sfb_cb.len >= 416 else { return CodecError.CorruptedBitstream; }

    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let sect_bits: i32 = if is_short { 3 } else { 5 };
    let sb_u64 = sect_bits as! u64;
    let sb_shift = (64 - sect_bits) as! u64;
    let esc_val: u32 = ((1 as u32) << (sect_bits as! u32)) - 1;
    ics.has_is = false;

    var bpos = br.byte_pos;
    var bbuf = br.bit_buf;
    var bcnt = br.bit_count;
    defer {
        br.byte_pos = bpos;
        br.bit_buf = bbuf;
        br.bit_count = bcnt;
    }

    for g in ng {
        let g_off = g * 52;
        var k: i64 = 0;
        while k < msfb {
            if bcnt < 20 {
                let bp = bpos;
                if bp >= 0 && bp < src.len - 3 {
                    let word: u64 = ((src[bp] as u64) << 24) | ((src[bp + 1] as u64) << 16) |
                        ((src[bp + 2] as u64) << 8) | src[bp + 3];
                    bbuf |= word << ((32 - bcnt) as! u64);
                    bcnt += 32;
                    bpos = bp + 4;
                } else {
                    br.byte_pos = bpos;
                    br.bit_buf = bbuf;
                    br.bit_count = bcnt;
                    br.refill(src);
                    bpos = br.byte_pos;
                    bbuf = br.bit_buf;
                    bcnt = br.bit_count;
                }
            }
            guard bcnt >= 4 else { return CodecError.CorruptedBitstream; }
            let cb = (bbuf >> 60) as! u32;
            bbuf <<= 4;
            bcnt -= 4;
            guard cb != AAC_HCB_RESERVED else { return CodecError.InvalidHuffmanCode; }
            if cb == AAC_HCB_INTENSITY || cb == AAC_HCB_INTENSITY2 {
                ics.has_is = true;
            }

            var sect_len: i64 = 0;
            loop {
                if bcnt < sect_bits {
                    br.byte_pos = bpos;
                    br.bit_buf = bbuf;
                    br.bit_count = bcnt;
                    br.refill(src);
                    bpos = br.byte_pos;
                    bbuf = br.bit_buf;
                    bcnt = br.bit_count;
                    guard bcnt >= sect_bits else { return CodecError.CorruptedBitstream; }
                }
                let incr = (bbuf >> sb_shift) as! u32;
                bbuf <<= sb_u64;
                bcnt -= sect_bits;
                sect_len += incr;
                guard k + sect_len <= msfb else { return CodecError.CorruptedBitstream; }
                if incr < esc_val {
                    break;
                }
            }
            let sect_end = k + sect_len;
            let sfb_lo = g_off + k;
            let sfb_hi = g_off + sect_end;
            guard sfb_lo >= 0 && sfb_hi >= sfb_lo && sfb_hi <= sfb_cb.len else {
                return CodecError.CorruptedBitstream;
            }
            let cb_u8 = cb as! u8;
            let cb_s = sfb_cb[sfb_lo..sfb_hi];
            for si in cb_s.len {
                cb_s[si] = cb_u8;
            }
            k = sect_end;
        }
    }
    return CodecError.None;
}

// Parses `scale_factor_data()` (ISO 14496-3 Table 4.47) into `ics.sf` (`checkfree`).
checkfree fn aac_parse_scalefactors(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    let ng = ics.num_window_groups;
    let msfb = ics.max_sfb;
    guard ng >= 0 && ng <= 8 && msfb >= 0 && msfb <= 51 else { return CodecError.CorruptedBitstream; }
    let sfb_cb = ics.sfb_cb[..];
    let sfs = ics.sf[..];
    let sf_lut = AAC_HUFF_LUT[0..512];
    guard sfb_cb.len >= 416 && sfs.len >= 416 && sf_lut.len >= 512 else { return CodecError.CorruptedBitstream; }

    var bpos = br.byte_pos;
    var bbuf = br.bit_buf;
    var bcnt = br.bit_count;
    defer {
        br.byte_pos = bpos;
        br.bit_buf = bbuf;
        br.bit_count = bcnt;
    }

    var sf_val:      i32  = ics.global_gain;
    var noise_nrg:   i32  = ics.global_gain - 90;
    var is_pos:      i32  = 0;
    var noise_first: bool = true;

    for g in ng {
        let g_off = g * 52;
        for sfb in msfb {
            let idx = g_off + sfb;
            guard idx >= 0 && idx < 416 else { return CodecError.CorruptedBitstream; }
            let cb = sfb_cb[idx];
            if cb == AAC_HCB_ZERO {
                sfs[idx] = 0;
            } else if cb == AAC_HCB_INTENSITY || cb == AAC_HCB_INTENSITY2 {
                let sym = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, sf_lut, 0);
                guard sym != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                is_pos += (sym as! i32) - 60;
                sfs[idx] = clamp(is_pos, -155, 100) as! i16;
            } else if cb == AAC_HCB_NOISE {
                if noise_first {
                    noise_first = false;
                    if bcnt < 9 {
                        aac_leaf_refill(bpos, bbuf, bcnt, src);
                    }
                    guard bcnt >= 9 else { return CodecError.CorruptedBitstream; }
                    let raw = (bbuf >> 55) as! i32;
                    bbuf <<= 9;
                    bcnt -= 9;
                    noise_nrg += raw - 256;
                } else {
                    let sym = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, sf_lut, 0);
                    guard sym != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                    noise_nrg += (sym as! i32) - 60;
                }
                sfs[idx] = clamp(noise_nrg, -100, 155) as! i16;
            } else {
                let sym = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, sf_lut, 0);
                guard sym != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                sf_val += (sym as! i32) - 60;
                guard sf_val >= 0 && sf_val <= 255 else { return CodecError.CorruptedBitstream; }
                sfs[idx] = sf_val as! i16;
            }
        }
    }
    return CodecError.None;
}

// Parses `pulse_data()` (ISO 14496-3 Table 4.7).
fn aac_parse_pulse_data(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    let pres, ok0 = br.read_u32(src, 1);
    guard ok0 else { return CodecError.CorruptedBitstream; }
    ics.pulse.present = pres != 0;
    if !ics.pulse.present {
        return CodecError.None;
    }
    guard ics.window_seq != AAC_WIN_EIGHT_SHORT else { return CodecError.CorruptedBitstream; }

    let np_m1, ok1 = br.read_u32(src, 2);
    let ssfb, ok2 = br.read_u32(src, 6);
    guard ok1 && ok2 else { return CodecError.CorruptedBitstream; }
    let np:    i64 = (np_m1 as i64) + 1;
    let sfb_i: i64 = ssfb;
    guard sfb_i < ics.num_swb else { return CodecError.CorruptedBitstream; }

    ics.pulse.num_pulse = np;
    ics.pulse.start_sfb = sfb_i;
    for i in np {
        let off, ok_o = br.read_u32(src, 5);
        let amp, ok_a = br.read_u32(src, 4);
        guard ok_o && ok_a else { return CodecError.CorruptedBitstream; }
        ics.pulse.offset[i] = off as! u8;
        ics.pulse.amp[i] = amp as! u8;
    }
    return CodecError.None;
}

// Parses `tns_data()` (ISO 14496-3 Table 4.48).
fn aac_parse_tns_data(br: BitReader&, src: const u8[:], ics: AacIcsState&) -> CodecError {
    let pres, ok0 = br.read_u32(src, 1);
    guard ok0 else { return CodecError.CorruptedBitstream; }
    ics.tns.present = pres != 0;
    ics.tns.filt_count = 0;
    if !ics.tns.present {
        return CodecError.None;
    }

    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let nf_bits:  i32 = if is_short { 1 } else { 2 };
    let len_bits: i32 = if is_short { 4 } else { 6 };
    let ord_bits: i32 = if is_short { 3 } else { 5 };
    let max_ord:  i64 = if is_short { 7 } else { 12 };

    var total_f: i64 = 0;
    for w in ics.num_windows {
        let nf, ok_nf = br.read_u32(src, nf_bits);
        guard ok_nf else { return CodecError.CorruptedBitstream; }
        ics.tns.n_filt[w] = nf as! u8;
        if nf == 0 {
            ics.tns.coef_res[w] = 0;
            continue;
        }
        let cres, ok_cr = br.read_u32(src, 1);
        guard ok_cr else { return CodecError.CorruptedBitstream; }
        ics.tns.coef_res[w] = cres as! u8;

        for _ in nf {
            let flen, ok_fl = br.read_u32(src, len_bits);
            let ford, ok_fo = br.read_u32(src, ord_bits);
            guard ok_fl && ok_fo else { return CodecError.CorruptedBitstream; }
            let ord_i: i64 = ford;
            guard ord_i <= max_ord else { return CodecError.CorruptedBitstream; }
            guard total_f < AAC_MAX_TNS_FILTS else { return CodecError.CorruptedBitstream; }

            ics.tns.filt_len[total_f] = flen as! u8;
            ics.tns.filt_order[total_f] = ford as! u8;
            if ord_i > 0 {
                let dir, ok_d = br.read_u32(src, 1);
                let cmp, ok_c = br.read_u32(src, 1);
                guard ok_d && ok_c else { return CodecError.CorruptedBitstream; }
                ics.tns.filt_dir[total_f] = dir as! u8;
                ics.tns.filt_compress[total_f] = cmp as! u8;
                let cbits: i32 = (if cres != 0 { 4 } else { 3 }) - (cmp as! i32);
                let base = total_f * AAC_MAX_TNS_ORDER;
                for i in ord_i {
                    let cf, ok_cf = br.read_u32(src, cbits);
                    guard ok_cf else { return CodecError.CorruptedBitstream; }
                    ics.tns.filt_coef[base + i] = cf as! u8;
                }
            } else {
                ics.tns.filt_dir[total_f] = 0;
                ics.tns.filt_compress[total_f] = 0;
            }
            total_f += 1;
        }
    }
    ics.tns.filt_count = total_f;
    return CodecError.None;
}

// Zeroes `n` elements of `dst` (`checkfree`).
checkfree fn aac_zero_i32(dst: i32[:], n: i64) {
    guard n >= 0 && dst.len >= n else { return; }
    for i in n {
        dst[i] = 0;
    }
}

// Zeroes `n` elements of `dst` (`checkfree`).
checkfree fn aac_zero_f32(dst: f32[:], n: i64) {
    guard n >= 0 && dst.len >= n else { return; }
    for i in n {
        dst[i] = 0.0;
    }
}

// Decodes `spectral_data()` into quantized integer coefficients `quant[0..1024]`.
fn aac_decode_spectral_data(
    br:     BitReader&,
    src:    const u8[:],
    sr_idx: i64,
    is_960: bool,
    ics:    const AacIcsState&,
    quant:  i32[:],
) -> CodecError {
    let frame_len: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let short_len: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
    guard sr_idx >= 0 && sr_idx < 13 && quant.len >= frame_len else {
        return CodecError.CorruptedBitstream;
    }
    let ng:   i64 = ics.num_window_groups;
    let msfb: i64 = ics.max_sfb;
    let grp_len = ics.group_len[..];
    let sfb_cb = ics.sfb_cb[..];
    guard ng >= 0 && ng <= 8 && ng <= grp_len.len && msfb >= 0 && msfb <= 51 && sfb_cb.len >= 416 else {
        return CodecError.CorruptedBitstream;
    }
    aac_zero_i32(quant, frame_len);
    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let win_samples: i64 = if is_short { short_len } else { frame_len };
    guard win_samples >= 0 && win_samples <= frame_len else {
        return CodecError.CorruptedBitstream;
    }
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_tab = if is_short {
        if is_960 { AAC_SWB_OFFSET_SHORT_120[..] } else { AAC_SWB_OFFSET_SHORT[..] }
    } else if is_960 {
        AAC_SWB_OFFSET_LONG_960[..]
    } else {
        AAC_SWB_OFFSET_LONG[..]
    };

    var win_base: i64 = 0;
    for g in ng {
        let g_off = g * 52;
        let glen: i64 = grp_len[g];
        guard glen >= 1 && win_base + glen <= 8 else { return CodecError.CorruptedBitstream; }

        for sfb in msfb {
            let g_sfb = g_off + sfb;
            let swb_i0 = swb_base + sfb;
            let swb_i1 = swb_i0 + 1;
            guard g_sfb >= 0 && g_sfb < 416 &&
                  swb_i0 >= 0 && swb_i0 < swb_tab.len &&
                  swb_i1 >= 0 && swb_i1 < swb_tab.len else {
                return CodecError.CorruptedBitstream;
            }
            let cb = sfb_cb[g_sfb];
            if cb == AAC_HCB_ZERO || cb >= AAC_HCB_NOISE {
                continue;
            }
            guard cb >= 1 && cb <= 11 else { return CodecError.InvalidHuffmanCode; }

            let s0:       i64 = swb_tab[swb_i0];
            let s1:       i64 = swb_tab[swb_i1];
            let root_off: i64 = AAC_HUFF_ROOT_OFF[cb];
            guard s0 >= 0 && s0 <= s1 && s1 <= win_samples else {
                return CodecError.CorruptedBitstream;
            }

            for w in glen {
                let win_off = (win_base + w) * short_len;
                let win_end = win_off + win_samples;
                guard win_off >= 0 && win_end >= win_off && win_end <= quant.len else {
                    return CodecError.CorruptedBitstream;
                }
                let q_win = quant[win_off..win_end];
                guard s1 <= q_win.len else { return CodecError.CorruptedBitstream; }
                let q_band = q_win[s0..s1];
                if cb <= 2 {
                    // 4-tuple signed {-1, 0, 1}
                    let k_cnt = (s1 - s0) >> 2;
                    for ki in k_cnt {
                        let k = ki * 4;
                        let ke = k + 4;
                        guard k >= 0 && ke >= k && ke <= q_band.len else { return CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode(br, src, root_off);
                        guard p != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                        let qw = q_band[k..ke];
                        qw[0] = ((p & 3) as! i32) - 1;
                        qw[1] = (((p >> 2) & 3) as! i32) - 1;
                        qw[2] = (((p >> 4) & 3) as! i32) - 1;
                        qw[3] = (((p >> 6) & 3) as! i32) - 1;
                    }
                } else if cb <= 4 {
                    // 4-tuple unsigned {0, 1, 2} + sign bits
                    let k_cnt = (s1 - s0) >> 2;
                    for ki in k_cnt {
                        let k = ki * 4;
                        let ke = k + 4;
                        guard k >= 0 && ke >= k && ke <= q_band.len else { return CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode(br, src, root_off);
                        guard p != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                        var v0 = (p & 3) as! i32;
                        var v1 = ((p >> 2) & 3) as! i32;
                        var v2 = ((p >> 4) & 3) as! i32;
                        var v3 = ((p >> 6) & 3) as! i32;
                        if v0 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v0 = -v0; }
                        }
                        if v1 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v1 = -v1; }
                        }
                        if v2 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v2 = -v2; }
                        }
                        if v3 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v3 = -v3; }
                        }
                        let qw = q_band[k..ke];
                        qw[0] = v0;
                        qw[1] = v1;
                        qw[2] = v2;
                        qw[3] = v3;
                    }
                } else if cb <= 6 {
                    // 2-tuple signed {-4..4}
                    let k_cnt = (s1 - s0) >> 1;
                    for ki in k_cnt {
                        let k = ki * 2;
                        let ke = k + 2;
                        guard k >= 0 && ke >= k && ke <= q_band.len else { return CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode(br, src, root_off);
                        guard p != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                        let qw = q_band[k..ke];
                        qw[0] = ((p & 15) as! i32) - 4;
                        qw[1] = (((p >> 4) & 15) as! i32) - 4;
                    }
                } else if cb <= 10 {
                    // 2-tuple unsigned {0..12} + sign bits
                    let k_cnt = (s1 - s0) >> 1;
                    for ki in k_cnt {
                        let k = ki * 2;
                        let ke = k + 2;
                        guard k >= 0 && ke >= k && ke <= q_band.len else { return CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode(br, src, root_off);
                        guard p != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                        var v0 = (p & 31) as! i32;
                        var v1 = ((p >> 5) & 31) as! i32;
                        if v0 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v0 = -v0; }
                        }
                        if v1 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            if s != 0 { v1 = -v1; }
                        }
                        let qw = q_band[k..ke];
                        qw[0] = v0;
                        qw[1] = v1;
                    }
                } else {
                    // Codebook 11: 2-tuple unsigned {0..16} + sign bits + escape sequences
                    let k_cnt = (s1 - s0) >> 1;
                    for ki in k_cnt {
                        let k = ki * 2;
                        let ke = k + 2;
                        guard k >= 0 && ke >= k && ke <= q_band.len else { return CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode(br, src, root_off);
                        guard p != AAC_HUFF_INVALID else { return CodecError.InvalidHuffmanCode; }
                        var v0 = (p & 31) as! i32;
                        var v1 = ((p >> 5) & 31) as! i32;
                        var s0_neg = false;
                        var s1_neg = false;
                        if v0 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            s0_neg = s != 0;
                        }
                        if v1 != 0 {
                            let s = aac_read_bit(br, src);
                            guard s >= 0 else { return CodecError.CorruptedBitstream; }
                            s1_neg = s != 0;
                        }
                        if v0 == 16 {
                            let esc = aac_read_escape(br, src);
                            guard esc >= 0 else { return CodecError.InvalidHuffmanCode; }
                            v0 = esc;
                        }
                        if v1 == 16 {
                            let esc = aac_read_escape(br, src);
                            guard esc >= 0 else { return CodecError.InvalidHuffmanCode; }
                            v1 = esc;
                        }
                        let qw = q_band[k..ke];
                        qw[0] = if s0_neg { -v0 } else { v0 };
                        qw[1] = if s1_neg { -v1 } else { v1 };
                    }
                }
            }
        }
        win_base += glen;
    }
    return CodecError.None;
}

// Fused `spectral_data()` + inverse quantizer + PNS synthesizer for `!ics.pulse.present` frames.
// Returns `max_nz` (`0` if all zero, `s1` upper bound on long frames, or `1024` on short/error paths).
checkfree fn aac_decode_spectrum_and_dequant(
    br:      BitReader&,
    src:     const u8[:],
    sr_idx:  i64,
    is_960:  bool,
    ics:     const AacIcsState&,
    spec:    f32[:],
    pns_rng: u32&,
) -> i64, CodecError {
    let frame_len: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let short_len: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
    guard sr_idx >= 0 && sr_idx < 13 && spec.len >= frame_len else {
        return 1024, CodecError.CorruptedBitstream;
    }
    let ng = ics.num_window_groups;
    let msfb = ics.max_sfb;
    let grp_len = ics.group_len[..];
    let sfb_cb = ics.sfb_cb[..];
    let sfs = ics.sf[..];
    guard ng >= 0 && ng <= 8 && ng <= grp_len.len && msfb >= 0 && msfb <= 51 else {
        return 1024, CodecError.CorruptedBitstream;
    }
    guard sfb_cb.len >= 416 && sfs.len >= 416 else {
        return 1024, CodecError.CorruptedBitstream;
    }
    aac_zero_f32(spec, frame_len);
    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let win_samples: i64 = if is_short { short_len } else { frame_len };
    guard win_samples >= 0 && win_samples <= frame_len else {
        return 1024, CodecError.CorruptedBitstream;
    }
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_tab = if is_short {
        if is_960 { AAC_SWB_OFFSET_SHORT_120[..] } else { AAC_SWB_OFFSET_SHORT[..] }
    } else if is_960 {
        AAC_SWB_OFFSET_LONG_960[..]
    } else {
        AAC_SWB_OFFSET_LONG[..]
    };

    var bpos = br.byte_pos;
    var bbuf = br.bit_buf;
    var bcnt = br.bit_count;
    defer {
        br.byte_pos = bpos;
        br.bit_buf = bbuf;
        br.bit_count = bcnt;
    }

    var max_nz: i64 = 0;
    var rng = pns_rng;
    var win_base: i64 = 0;
    for g in ng {
        let g_off = g * 52;
        let glen: i64 = grp_len[g];
        guard glen >= 1 && win_base + glen <= 8 else { return 1024, CodecError.CorruptedBitstream; }

        for sfb in msfb {
            let g_sfb = g_off + sfb;
            let swb_i0 = swb_base + sfb;
            let swb_i1 = swb_i0 + 1;
            guard g_sfb >= 0 && g_sfb < 416 &&
                  swb_i0 >= 0 && swb_i0 < swb_tab.len &&
                  swb_i1 >= 0 && swb_i1 < swb_tab.len else {
                return 1024, CodecError.CorruptedBitstream;
            }
            let cb = sfb_cb[g_sfb];
            if cb == AAC_HCB_ZERO || cb == AAC_HCB_INTENSITY || cb == AAC_HCB_INTENSITY2 {
                continue;
            }
            let s0: i64 = swb_tab[swb_i0];
            let s1: i64 = swb_tab[swb_i1];
            guard s0 >= 0 && s0 <= s1 && s1 <= win_samples else {
                return 1024, CodecError.CorruptedBitstream;
            }
            let band_hi: i64 = if is_short { 1024 } else { s1 };
            let sf_val:  i32 = sfs[g_sfb];
            if cb == AAC_HCB_NOISE {
                if band_hi > max_nz { max_nz = band_hi; }
                let gain = aac_gain_pow2(sf_val - 60);
                for w in glen {
                    let lo = (win_base + w) * short_len + s0;
                    let hi = lo + (s1 - s0);
                    guard lo >= 0 && hi >= lo && hi <= spec.len else { return 1024, CodecError.CorruptedBitstream; }
                    let sp_band = spec[lo..hi];
                    var energy: f32 = 0.0;
                    for k in sp_band.len {
                        rng = rng * 1664525 + 1013904223;
                        let r_f: f32 = rng as! i32;
                        sp_band[k] = r_f;
                        energy += r_f * r_f;
                    }
                    let scale = if energy > 0.0 { gain * aac_rsqrt_f32(energy) } else { 0.0 };
                    for k in sp_band.len {
                        sp_band[k] *= scale;
                    }
                }
                continue;
            }
            guard cb >= 1 && cb <= 11 else { return 1024, CodecError.InvalidHuffmanCode; }
            let root_off: i64 = AAC_HUFF_ROOT_OFF[cb];
            let root_end = root_off + 512;
            guard root_off >= 0 && root_end >= root_off && root_end <= AAC_HUFF_LUT.len else {
                return 1024, CodecError.InvalidHuffmanCode;
            }
            let root_lut = AAC_HUFF_LUT[root_off..root_end];
            guard root_lut.len >= 512 else { return 1024, CodecError.InvalidHuffmanCode; }
            let gain = aac_gain_pow2(sf_val - 160);
            let ngain = -gain;
            let lut3: f32[4] = [ngain, 0.0, gain, 0.0];
            let mag4: f32[4] = [0.0, gain, gain * 2.5198421, 0.0];

            for w in glen {
                let win_off = (win_base + w) * short_len;
                let win_end = win_off + win_samples;
                guard win_off >= 0 && win_end >= win_off && win_end <= spec.len else {
                    return 1024, CodecError.CorruptedBitstream;
                }
                let sp_win = spec[win_off..win_end];
                guard s1 <= sp_win.len else { return 1024, CodecError.CorruptedBitstream; }
                let sp_band = sp_win[s0..s1];
                if cb <= 2 {
                    let k_cnt = (s1 - s0) >> 2;
                    for ki in k_cnt {
                        let k = ki * 4;
                        let ke = k + 4;
                        guard k >= 0 && ke >= k && ke <= sp_band.len else { return 1024, CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, root_lut, root_off);
                        guard p != AAC_HUFF_INVALID else { return 1024, CodecError.InvalidHuffmanCode; }
                        if p != 0x55 {
                            if band_hi > max_nz { max_nz = band_hi; }
                            let sw = sp_band[k..ke];
                            sw[0] = lut3[(p & 3) as! i64];
                            sw[1] = lut3[((p >> 2) & 3) as! i64];
                            sw[2] = lut3[((p >> 4) & 3) as! i64];
                            sw[3] = lut3[((p >> 6) & 3) as! i64];
                        }
                    }
                } else if cb <= 4 {
                    let k_cnt = (s1 - s0) >> 2;
                    for ki in k_cnt {
                        let k = ki * 4;
                        let ke = k + 4;
                        guard k >= 0 && ke >= k && ke <= sp_band.len else { return 1024, CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, root_lut, root_off);
                        guard p != AAC_HUFF_INVALID else { return 1024, CodecError.InvalidHuffmanCode; }
                        if p == 0 {
                            continue;
                        }
                        if band_hi > max_nz { max_nz = band_hi; }
                        if bcnt < 4 {
                            aac_leaf_refill(bpos, bbuf, bcnt, src);
                        }
                        let sw = sp_band[k..ke];
                        if bcnt >= 4 {
                            let v0 = (p & 3) as! i64;
                            let v1 = ((p >> 2) & 3) as! i64;
                            let v2 = ((p >> 4) & 3) as! i64;
                            let v3 = ((p >> 6) & 3) as! i64;
                            if v0 != 0 {
                                let neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                                let mv = mag4[v0];
                                sw[0] = if neg { -mv } else { mv };
                            }
                            if v1 != 0 {
                                let neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                                let mv = mag4[v1];
                                sw[1] = if neg { -mv } else { mv };
                            }
                            if v2 != 0 {
                                let neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                                let mv = mag4[v2];
                                sw[2] = if neg { -mv } else { mv };
                            }
                            if v3 != 0 {
                                let neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                                let mv = mag4[v3];
                                sw[3] = if neg { -mv } else { mv };
                            }
                        } else {
                            for lane in 4 {
                                let v = ((p >> ((lane * 2) as! u32)) & 3) as! i64;
                                if v != 0 {
                                    guard bcnt >= 1 else { return 1024, CodecError.CorruptedBitstream; }
                                    let neg = (bbuf as! i64) < 0;
                                    bbuf <<= 1; bcnt -= 1;
                                    let mv = mag4[v];
                                    sw[lane] = if neg { -mv } else { mv };
                                }
                            }
                        }
                    }
                } else if cb <= 6 {
                    let k_cnt = (s1 - s0) >> 1;
                    for ki in k_cnt {
                        let k = ki * 2;
                        let ke = k + 2;
                        guard k >= 0 && ke >= k && ke <= sp_band.len else { return 1024, CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, root_lut, root_off);
                        guard p != AAC_HUFF_INVALID else { return 1024, CodecError.InvalidHuffmanCode; }
                        if p != 0x44 {
                            if band_hi > max_nz { max_nz = band_hi; }
                            let sw = sp_band[k..ke];
                            sw[0] = AAC_CB56_VAL[(p & 15) as! i64] * gain;
                            sw[1] = AAC_CB56_VAL[((p >> 4) & 15) as! i64] * gain;
                        }
                    }
                } else if cb <= 10 {
                    let k_cnt = (s1 - s0) >> 1;
                    for ki in k_cnt {
                        let k = ki * 2;
                        let ke = k + 2;
                        guard k >= 0 && ke >= k && ke <= sp_band.len else { return 1024, CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, root_lut, root_off);
                        guard p != AAC_HUFF_INVALID else { return 1024, CodecError.InvalidHuffmanCode; }
                        if p == 0 {
                            continue;
                        }
                        if band_hi > max_nz { max_nz = band_hi; }
                        if bcnt < 2 {
                            aac_leaf_refill(bpos, bbuf, bcnt, src);
                        }
                        let sw = sp_band[k..ke];
                        let v0 = (p & 31) as! i32;
                        let v1 = ((p >> 5) & 31) as! i32;
                        if bcnt >= 2 {
                            if v0 != 0 {
                                let neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                                sw[0] = AAC_POW43[v0 & 31] * (if neg { ngain } else { gain });
                            }
                            if v1 != 0 {
                                let neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                                sw[1] = AAC_POW43[v1 & 31] * (if neg { ngain } else { gain });
                            }
                        } else {
                            let vs: i32[2] = [v0, v1];
                            for lane in 2 {
                                let v = vs[lane];
                                if v != 0 {
                                    guard bcnt >= 1 else { return 1024, CodecError.CorruptedBitstream; }
                                    let neg = (bbuf as! i64) < 0;
                                    bbuf <<= 1; bcnt -= 1;
                                    sw[lane] = AAC_POW43[v & 31] * (if neg { ngain } else { gain });
                                }
                            }
                        }
                    }
                } else {
                    let k_cnt = (s1 - s0) >> 1;
                    for ki in k_cnt {
                        let k = ki * 2;
                        let ke = k + 2;
                        guard k >= 0 && ke >= k && ke <= sp_band.len else { return 1024, CodecError.CorruptedBitstream; }
                        let p = aac_huff_decode_regs(br, src, bpos, bbuf, bcnt, root_lut, root_off);
                        guard p != AAC_HUFF_INVALID else { return 1024, CodecError.InvalidHuffmanCode; }
                        if p == 0 {
                            continue;
                        }
                        if band_hi > max_nz { max_nz = band_hi; }
                        var v0 = (p & 31) as! i32;
                        var v1 = ((p >> 5) & 31) as! i32;
                        var s0_neg = false;
                        var s1_neg = false;
                        if bcnt < 2 {
                            aac_leaf_refill(bpos, bbuf, bcnt, src);
                        }
                        if bcnt >= 2 {
                            if v0 != 0 {
                                s0_neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                            }
                            if v1 != 0 {
                                s1_neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                            }
                        } else {
                            if v0 != 0 {
                                guard bcnt >= 1 else { return 1024, CodecError.CorruptedBitstream; }
                                s0_neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                            }
                            if v1 != 0 {
                                guard bcnt >= 1 else { return 1024, CodecError.CorruptedBitstream; }
                                s1_neg = (bbuf as! i64) < 0;
                                bbuf <<= 1; bcnt -= 1;
                            }
                        }
                        if v0 == 16 || v1 == 16 {
                            br.byte_pos = bpos;
                            br.bit_buf = bbuf;
                            br.bit_count = bcnt;
                            if v0 == 16 {
                                let esc = aac_read_escape(br, src);
                                guard esc >= 0 else { return 1024, CodecError.InvalidHuffmanCode; }
                                v0 = esc;
                            }
                            if v1 == 16 {
                                let esc = aac_read_escape(br, src);
                                guard esc >= 0 else { return 1024, CodecError.InvalidHuffmanCode; }
                                v1 = esc;
                            }
                            bpos = br.byte_pos;
                            bbuf = br.bit_buf;
                            bcnt = br.bit_count;
                        }
                        let sw = sp_band[k..ke];
                        if v0 != 0 {
                            let mag0: f32 = if v0 >= 0 && v0 <= 1024 { AAC_POW43[v0] } else { aac_pow43_large(v0) };
                            sw[0] = mag0 * (if s0_neg { ngain } else { gain });
                        }
                        if v1 != 0 {
                            let mag1: f32 = if v1 >= 0 && v1 <= 1024 { AAC_POW43[v1] } else { aac_pow43_large(v1) };
                            sw[1] = mag1 * (if s1_neg { ngain } else { gain });
                        }
                    }
                }
            }
        }
        win_base += glen;
    }
    pns_rng = rng;
    return max_nz, CodecError.None;
}

// Parses `individual_channel_stream()` headers and decodes + dequantizes into `spec` (using `quant` only if pulse data is present).
fn aac_decode_ics_spec(
    br:            BitReader&,
    src:           const u8[:],
    sr_idx:        i64,
    is_960:        bool,
    common_window: bool,
    ics:           AacIcsState&,
    quant:         i32[:],
    spec:          f32[:],
    pns_rng:       u32&,
) -> i64, CodecError {
    let gg, ok0 = br.read_u32(src, 8);
    guard ok0 else { return 1024, CodecError.CorruptedBitstream; }
    ics.global_gain = gg as! i32;

    if !common_window {
        let info_err = aac_parse_ics_info(br, src, sr_idx, is_960, ics);
        if !info_err.ok() {
            return 1024, info_err;
        }
    }

    let sec_err = aac_parse_section_data(br, src, ics);
    if !sec_err.ok() {
        return 1024, sec_err;
    }

    let sf_err = aac_parse_scalefactors(br, src, ics);
    if !sf_err.ok() {
        return 1024, sf_err;
    }

    let pls_err = aac_parse_pulse_data(br, src, ics);
    if !pls_err.ok() {
        return 1024, pls_err;
    }

    let tns_err = aac_parse_tns_data(br, src, ics);
    if !tns_err.ok() {
        return 1024, tns_err;
    }

    let gain_ctrl, ok_gc = br.read_u32(src, 1);
    guard ok_gc else { return 1024, CodecError.CorruptedBitstream; }
    guard gain_ctrl == 0 else { return 1024, CodecError.UnsupportedFormat; }

    if !ics.pulse.present {
        return aac_decode_spectrum_and_dequant(br, src, sr_idx, is_960, ics, spec, pns_rng);
    }
    let serr = aac_decode_spectral_data(br, src, sr_idx, is_960, ics, quant);
    if !serr.ok() { return 1024, serr; }
    let perr = aac_apply_pulse(sr_idx, is_960, ics, quant);
    if !perr.ok() { return 1024, perr; }
    aac_requantize_channel(sr_idx, is_960, ics, quant, spec, pns_rng);
    return 1024, CodecError.None;
}

// Applies pulse offsets to quantized integer spectral bins (long blocks only).
fn aac_apply_pulse(sr_idx: i64, is_960: bool, ics: const AacIcsState&, quant: i32[:]) -> CodecError {
    if !ics.pulse.present {
        return CodecError.None;
    }
    let frame_len: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    guard sr_idx >= 0 && sr_idx < 13 && quant.len >= frame_len else {
        return CodecError.CorruptedBitstream;
    }
    var k: i64 = if is_960 {
        AAC_SWB_OFFSET_LONG_960[sr_idx * 52 + ics.pulse.start_sfb]
    } else {
        AAC_SWB_OFFSET_LONG[sr_idx * 52 + ics.pulse.start_sfb]
    };
    for i in ics.pulse.num_pulse {
        k += ics.pulse.offset[i];
        guard k >= 0 && k < frame_len else { return CodecError.CorruptedBitstream; }
        let amp: i32 = ics.pulse.amp[i];
        if quant[k] > 0 {
            quant[k] += amp;
        } else {
            quant[k] -= amp;
        }
    }
    return CodecError.None;
}

// Resolves the spectral bin range `[s0, s1)` for scale-factor band `sfb` in one window (`checkfree`).
// Packs `s0 | (s1 << 16)` on success, or `-1` on out-of-range indices.
checkfree inline fn aac_swb_band_range(is_short: bool, is_960: bool, swb_base: i64, sfb: i64) -> i64 {
    let off_idx = swb_base + sfb;
    let idx1 = off_idx + 1;
    if is_short {
        let swb_s = if is_960 { AAC_SWB_OFFSET_SHORT_120[..] } else { AAC_SWB_OFFSET_SHORT[..] };
        let cap: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
        guard off_idx >= 0 && off_idx < swb_s.len && idx1 >= 0 && idx1 < swb_s.len else { return -1; }
        let s0: i64 = swb_s[off_idx];
        let s1: i64 = swb_s[idx1];
        guard s0 >= 0 && s0 <= s1 && s1 <= cap else { return -1; }
        return s0 | (s1 << 16);
    }
    let swb_l = if is_960 { AAC_SWB_OFFSET_LONG_960[..] } else { AAC_SWB_OFFSET_LONG[..] };
    let cap: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    guard off_idx >= 0 && off_idx < swb_l.len && idx1 >= 0 && idx1 < swb_l.len else { return -1; }
    let s0: i64 = swb_l[off_idx];
    let s1: i64 = swb_l[idx1];
    guard s0 >= 0 && s0 <= s1 && s1 <= cap else { return -1; }
    return s0 | (s1 << 16);
}

// Requantizes normal spectral bands (`1..11`) and synthesizes uncorrelated PNS bands (`13`).
// Folds `1/32768 = 2^-15 = 2^(0.25 * -60)` into the gain exponent for normalized `[-1.0, 1.0]` output.
checkfree fn aac_requantize_channel(
    sr_idx:  i64,
    is_960:  bool,
    ics:     const AacIcsState&,
    quant:   const i32[:],
    spec:    f32[:],
    pns_rng: u32&,
) {
    let frame_len: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let short_len: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
    guard sr_idx >= 0 && sr_idx < 13 else { return; }
    guard quant.len >= frame_len && spec.len >= frame_len else { return; }
    aac_zero_f32(spec, frame_len);

    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_cap:  i64 = if is_short { 16 } else { 52 };
    guard ics.max_sfb >= 0 && ics.max_sfb < swb_cap else { return; }

    var rng = pns_rng;
    var win_base: i64 = 0;
    for g in ics.num_window_groups {
        guard g >= 0 && g < AAC_MAX_GROUPS else { break; }
        let g_off = g * 52;
        let glen: i64 = ics.group_len[g];
        guard glen >= 0 && win_base + glen <= 8 else { break; }

        for sfb in ics.max_sfb {
            let g_sfb = g_off + sfb;
            guard g_sfb >= 0 && g_sfb < AAC_MAX_SFB_SLOTS else { break; }
            let cb = ics.sfb_cb[g_sfb];
            if cb == AAC_HCB_ZERO || cb == AAC_HCB_INTENSITY || cb == AAC_HCB_INTENSITY2 {
                continue;
            }
            let band = aac_swb_band_range(is_short, is_960, swb_base, sfb);
            if band < 0 {
                break;
            }
            let s0 = band & 0xFFFF;
            let s1 = band >> 16;
            let bw = s1 - s0;
            let sf_val: i32 = ics.sf[g_sfb];
            if cb == AAC_HCB_NOISE {
                let gain = aac_gain_pow2(sf_val - 60);
                for w in glen {
                    let lo = (win_base + w) * short_len + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= spec.len else { break; }
                    let sp_band = spec[lo..hi];
                    var energy: f32 = 0.0;
                    for k in sp_band.len {
                        rng = rng * 1664525 + 1013904223;
                        let r_f: f32 = rng as! i32;
                        sp_band[k] = r_f;
                        energy += r_f * r_f;
                    }
                    let scale = if energy > 0.0 { gain * aac_rsqrt_f32(energy) } else { 0.0 };
                    for k in sp_band.len {
                        sp_band[k] *= scale;
                    }
                }
            } else {
                let gain = aac_gain_pow2(sf_val - 160);
                for w in glen {
                    let lo = (win_base + w) * short_len + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= quant.len && hi <= spec.len else { break; }
                    let q_band = quant[lo..hi];
                    let sp_band = spec[lo..hi];
                    guard q_band.len >= sp_band.len else { break; }
                    for k in sp_band.len {
                        let q = q_band[k];
                        sp_band[k] = if q != 0 { aac_pow43_signed(q) * gain } else { 0.0 };
                    }
                }
            }
        }
        win_base += glen;
    }
    pns_rng = rng;
}

// Applies M/S stereo butterflies and PNS noise correlation in-place across a CPE pair (`checkfree`).
checkfree fn aac_apply_ms_and_pns_corr(
    sr_idx:          i64,
    is_960:          bool,
    ics0:            const AacIcsState&,
    ics1:            const AacIcsState&,
    ms_mask_present: u32,
    ms_used:         const u8[:],
    spec0:           f32[:],
    spec1:           f32[:],
) {
    let frame_len: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let short_len: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
    guard ms_mask_present == 1 || ms_mask_present == 2 else { return; }
    guard sr_idx >= 0 && sr_idx < 13 && ms_used.len >= AAC_MAX_SFB_SLOTS else { return; }
    guard spec0.len >= frame_len && spec1.len >= frame_len else { return; }

    let is_short = ics0.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_cap:  i64 = if is_short { 16 } else { 52 };
    guard ics0.max_sfb >= 0 && ics0.max_sfb < swb_cap else { return; }

    var win_base: i64 = 0;
    for g in ics0.num_window_groups {
        guard g >= 0 && g < AAC_MAX_GROUPS else { break; }
        let g_off = g * 52;
        let glen: i64 = ics0.group_len[g];
        guard glen >= 0 && win_base + glen <= 8 else { break; }

        for sfb in ics0.max_sfb {
            let g_sfb = g_off + sfb;
            guard g_sfb >= 0 && g_sfb < AAC_MAX_SFB_SLOTS else { break; }
            let active = ms_mask_present == 2 || ms_used[g_sfb] != 0;
            if !active {
                continue;
            }
            let cb0 = ics0.sfb_cb[g_sfb];
            let cb1 = ics1.sfb_cb[g_sfb];
            let band = aac_swb_band_range(is_short, is_960, swb_base, sfb);
            if band < 0 {
                break;
            }
            let s0 = band & 0xFFFF;
            let s1 = band >> 16;
            let bw = s1 - s0;

            if cb0 < AAC_HCB_NOISE && cb1 < AAC_HCB_NOISE {
                for w in glen {
                    let lo = (win_base + w) * short_len + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= spec0.len && hi <= spec1.len else { break; }
                    let b0 = spec0[lo..hi];
                    let b1 = spec1[lo..hi];
                    guard b1.len >= b0.len else { break; }
                    for k in b0.len {
                        let m = b0[k];
                        let s = b1[k];
                        b0[k] = m + s;
                        b1[k] = m - s;
                    }
                }
            } else if cb0 == AAC_HCB_NOISE && cb1 == AAC_HCB_NOISE {
                // Correlated PNS: copy normalized ch0 noise vector scaled to ch1's target energy.
                let gain1 = aac_gain_pow2((ics1.sf[g_sfb] as i32) - 60);
                for w in glen {
                    let lo = (win_base + w) * short_len + s0;
                    let hi = lo + bw;
                    guard lo >= 0 && hi >= lo && hi <= spec0.len && hi <= spec1.len else { break; }
                    let b0 = spec0[lo..hi];
                    let b1 = spec1[lo..hi];
                    guard b0.len >= b1.len else { break; }
                    var energy0: f32 = 0.0;
                    for k in b0.len {
                        let v = b0[k];
                        energy0 += v * v;
                    }
                    let ratio = if energy0 > 0.0 { gain1 * aac_rsqrt_f32(energy0) } else { 0.0 };
                    for k in b1.len {
                        b1[k] = b0[k] * ratio;
                    }
                }
            }
        }
        win_base += glen;
    }
}

// Applies Intensity Stereo scaling from `spec0` into `spec1` (`checkfree`).
checkfree fn aac_apply_intensity_stereo(
    sr_idx:          i64,
    is_960:          bool,
    ics1:            const AacIcsState&,
    ms_mask_present: u32,
    ms_used:         const u8[:],
    spec0:           const f32[:],
    spec1:           f32[:],
) {
    let frame_len: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let short_len: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
    guard sr_idx >= 0 && sr_idx < 13 && ms_used.len >= AAC_MAX_SFB_SLOTS else { return; }
    guard spec0.len >= frame_len && spec1.len >= frame_len else { return; }

    let is_short = ics1.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_cap:  i64 = if is_short { 16 } else { 52 };
    guard ics1.max_sfb >= 0 && ics1.max_sfb < swb_cap else { return; }

    var win_base: i64 = 0;
    for g in ics1.num_window_groups {
        guard g >= 0 && g < AAC_MAX_GROUPS else { break; }
        let g_off = g * 52;
        let glen: i64 = ics1.group_len[g];
        guard glen >= 0 && win_base + glen <= 8 else { break; }

        for sfb in ics1.max_sfb {
            let g_sfb = g_off + sfb;
            guard g_sfb >= 0 && g_sfb < AAC_MAX_SFB_SLOTS else { break; }
            let cb = ics1.sfb_cb[g_sfb];
            if cb != AAC_HCB_INTENSITY && cb != AAC_HCB_INTENSITY2 {
                continue;
            }
            let band = aac_swb_band_range(is_short, is_960, swb_base, sfb);
            if band < 0 {
                break;
            }
            let s0 = band & 0xFFFF;
            let s1 = band >> 16;
            let bw = s1 - s0;

            var sign: f32 = if cb == AAC_HCB_INTENSITY { 1.0 } else { -1.0 };
            if ms_mask_present == 2 || (ms_mask_present == 1 && ms_used[g_sfb] != 0) {
                sign = -sign;
            }
            let scale = sign * aac_gain_pow2(-(ics1.sf[g_sfb] as i32));
            for w in glen {
                let lo = (win_base + w) * short_len + s0;
                let hi = lo + bw;
                guard lo >= 0 && hi >= lo && hi <= spec0.len && hi <= spec1.len else { break; }
                let b0 = spec0[lo..hi];
                let b1 = spec1[lo..hi];
                guard b0.len >= b1.len else { break; }
                for k in b1.len {
                    b1[k] = b0[k] * scale;
                }
            }
        }
        win_base += glen;
    }
}

// Looks up one quantized TNS reflection coefficient `k = +sin(signed_idx / iqfac)` without libm.
inline fn aac_tns_reflection_coef(coef_res: u8, coef_compress: u8, raw_idx: u8) -> f32 {
    let idx: i64 = raw_idx;
    if coef_res != 0 {
        if coef_compress != 0 {
            return AAC_TNS_MAP_1_4[idx & 7];
        }
        return AAC_TNS_MAP_0_4[idx & 15];
    }
    if coef_compress != 0 {
        return AAC_TNS_MAP_1_3[idx & 3];
    }
    return AAC_TNS_MAP_0_3[idx & 7];
}

// Applies Temporal Noise Shaping (TNS) all-pole synthesis filters in-place across `spec` (`checkfree`).
checkfree fn aac_apply_tns(sr_idx: i64, is_960: bool, ics: const AacIcsState&, spec: f32[:]) {
    if !ics.tns.present {
        return;
    }
    let frame_len: i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let short_len: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
    guard sr_idx >= 0 && sr_idx < 13 && spec.len >= frame_len else { return; }

    let mmm = min(ics.tns_max_bands, ics.max_sfb);
    if mmm <= 0 {
        return;
    }
    let is_short = ics.window_seq == AAC_WIN_EIGHT_SHORT;
    let swb_base: i64 = if is_short { sr_idx * 16 } else { sr_idx * 52 };
    let swb_lim:  i64 = if is_short { 15 } else { 51 };
    let mmm_c = min(mmm, swb_lim);
    guard mmm_c >= 0 && mmm_c <= swb_lim else { return; }

    var lpc:   f32[20] = [0.0; 20];
    var b:     f32[20] = [0.0; 20];
    var f_idx: i64     = 0;

    let win_len: i64 = if is_short { short_len } else { frame_len };
    for w in ics.num_windows {
        guard w >= 0 && w < AAC_MAX_GROUPS else { break; }
        let nf:   i64 = ics.tns.n_filt[w];
        let cres: u8  = ics.tns.coef_res[w];
        var bottom: i64 = ics.num_swb;
        let win_off = w * short_len;
        guard win_off >= 0 && win_off + win_len <= spec.len else { break; }

        for _ in nf {
            guard f_idx >= 0 && f_idx < AAC_MAX_TNS_FILTS else { return; }
            let top = bottom;
            let flen: i64 = ics.tns.filt_len[f_idx];
            bottom = max(0, top - flen);
            let order: i64 = ics.tns.filt_order[f_idx];
            let dir:   u8  = ics.tns.filt_dir[f_idx];
            let cmp:   u8  = ics.tns.filt_compress[f_idx];
            let cbase = f_idx * AAC_MAX_TNS_ORDER;
            f_idx += 1;

            if order <= 0 || order > AAC_MAX_TNS_ORDER {
                continue;
            }
            let s_idx = swb_base + min(bottom, mmm_c);
            let e_idx = swb_base + min(top, mmm_c);
            var start: i64 = 0;
            var end:   i64 = 0;
            if is_short {
                let swb_s = if is_960 { AAC_SWB_OFFSET_SHORT_120[..] } else { AAC_SWB_OFFSET_SHORT[..] };
                guard s_idx >= 0 && s_idx < swb_s.len &&
                      e_idx >= 0 && e_idx < swb_s.len else {
                    continue;
                }
                start = swb_s[s_idx];
                end = swb_s[e_idx];
            } else {
                let swb_l = if is_960 { AAC_SWB_OFFSET_LONG_960[..] } else { AAC_SWB_OFFSET_LONG[..] };
                guard s_idx >= 0 && s_idx < swb_l.len &&
                      e_idx >= 0 && e_idx < swb_l.len else {
                    continue;
                }
                start = swb_l[s_idx];
                end = swb_l[e_idx];
            }
            let size = end - start;
            if size <= 0 || start < 0 || end > win_len {
                continue;
            }

            // Step-up recursion from reflection coefficients to direct-form AR coefficients.
            guard cbase >= 0 && cbase + order <= 160 else { continue; }
            for m in order {
                let km = aac_tns_reflection_coef(cres, cmp, ics.tns.filt_coef[cbase + m]);
                for i in m {
                    let rev = m - 1 - i;
                    guard rev >= 0 && rev < 20 else { break; }
                    b[i] = lpc[i] + km * lpc[rev];
                }
                for i in m {
                    lpc[i] = b[i];
                }
                lpc[m] = km;
            }

            // AR synthesis filtering in upward (`inc = +1`) or downward (`inc = -1`) spectral direction.
            let win_end = win_off + win_len;
            guard win_off >= 0 && win_off <= win_end && win_end <= spec.len else { continue; }
            let win_spec = spec[win_off..win_end];
            guard win_spec.len >= win_len && order <= lpc.len else { continue; }
            let warm = min(size, order);
            guard warm >= 0 && warm <= order && order <= lpc.len else { continue; }
            var lpc_rev: f32[20] = [0.0; 20];
            if dir == 0 {
                for i in order {
                    let rev = order - 1 - i;
                    guard rev >= 0 && rev < 20 else { break; }
                    lpc_rev[i] = lpc[rev];
                }
                for m in warm {
                    let pos = start + m;
                    guard pos >= 0 && pos < win_spec.len else { break; }
                    var y = win_spec[pos];
                    for i in m {
                        let p_idx = pos - 1 - i;
                        guard p_idx >= 0 && p_idx < win_spec.len else { break; }
                        y -= lpc[i] * win_spec[p_idx];
                    }
                    win_spec[pos] = y;
                }
                for m in warm..size {
                    let pos = start + m;
                    let h_lo = pos - order;
                    guard h_lo >= 0 && pos >= h_lo && pos < win_spec.len else { break; }
                    let hist = win_spec[h_lo..pos];
                    guard hist.len >= order else { break; }
                    var y = win_spec[pos];
                    for i in order {
                        y -= lpc_rev[i] * hist[i];
                    }
                    win_spec[pos] = y;
                }
            } else {
                for m in warm {
                    let pos = end - 1 - m;
                    guard pos >= 0 && pos < win_spec.len else { break; }
                    var y = win_spec[pos];
                    for i in m {
                        let p_idx = pos + 1 + i;
                        guard p_idx >= 0 && p_idx < win_spec.len else { break; }
                        y -= lpc[i] * win_spec[p_idx];
                    }
                    win_spec[pos] = y;
                }
                for m in warm..size {
                    let pos = end - 1 - m;
                    let h_lo = pos + 1;
                    let h_hi = h_lo + order;
                    guard pos >= 0 && pos < win_spec.len && h_lo >= 0 && h_hi >= h_lo && h_hi <= win_spec.len else { break; }
                    let hist = win_spec[h_lo..h_hi];
                    guard hist.len >= order else { break; }
                    var y = win_spec[pos];
                    for i in order {
                        y -= lpc[i] * hist[i];
                    }
                    win_spec[pos] = y;
                }
            }
        }
    }
}

// Computes an unnormalized 32-point DFT (`sum x[n] * exp(+i * 2*pi * k * n / 32)`) for Good-Thomas IMDCT-960 (`checkfree`).
checkfree fn aac_dft32_pos(
    in_re:  const f32[:],
    in_im:  const f32[:],
    out_re: f32[:],
    out_im: f32[:],
) {
    guard in_re.len >= 32 && in_im.len >= 32 && out_re.len >= 32 && out_im.len >= 32 else { return; }
    for j in 32 {
        let r: i64 = AAC_BITREV_32[j];
        guard r >= 0 && r < 32 else { return; }
        out_re[j] = in_re[r];
        out_im[j] = in_im[r];
    }
    var half: i64 = 1;
    var step: i64 = 16;
    while half <= 16 && step >= 1 {
        let grp = half << 1;
        var base: i64 = 0;
        while base + grp <= 32 {
            for k in half {
                let tw_i = k * step;
                guard tw_i >= 0 && tw_i < 16 else { break; }
                let wr = AAC_R32_COS[tw_i];
                let wi = AAC_R32_SIN[tw_i];
                let i0 = base + k;
                let i1 = i0 + half;
                guard i0 >= 0 && i0 < 32 && i1 >= 0 && i1 < 32 else { break; }
                let ur = out_re[i0];
                let ui = out_im[i0];
                let vr = out_re[i1];
                let vi = out_im[i1];
                let tr = wr * vr - wi * vi;
                let ti = wr * vi + wi * vr;
                out_re[i0] = ur + tr;
                out_im[i0] = ui + ti;
                out_re[i1] = ur - tr;
                out_im[i1] = ui - ti;
            }
            base += grp;
        }
        half <<= 1;
        step >>= 1;
    }
}

// Computes an unnormalized `m`-point DFT (`m == 480` or `60`) via `15 x K` Good-Thomas PFA (`checkfree`).
checkfree fn aac_fft_gt_pos(work_re: f32[:], work_im: f32[:], m: i64) {
    guard (m == 60 || m == 480) && work_re.len >= m && work_im.len >= m else { return; }
    let k_len:    i64 = if m == 60 { 4 } else { 32 };
    let a_stride: i64 = if m == 60 { 16 } else { 256 };
    let b_stride: i64 = if m == 60 { 45 } else { 225 };

    var t_re:     f32[480] = [0.0; 480];
    var t_im:     f32[480] = [0.0; 480];
    var d_in_re:  f32[32]  = [0.0; 32];
    var d_in_im:  f32[32]  = [0.0; 32];
    var d_out_re: f32[32]  = [0.0; 32];
    var d_out_im: f32[32]  = [0.0; 32];

    for j15 in 15 {
        for jk in k_len {
            let si = (k_len * j15 + 15 * jk) % m;
            guard si >= 0 && si < m else { return; }
            d_in_re[jk] = work_re[si];
            d_in_im[jk] = work_im[si];
        }
        let t_off = j15 * k_len;
        if k_len == 4 {
            let z0r = d_in_re[0] + d_in_re[2]; let z0i = d_in_im[0] + d_in_im[2];
            let z1r = d_in_re[0] - d_in_re[2]; let z1i = d_in_im[0] - d_in_im[2];
            let z2r = d_in_re[1] + d_in_re[3]; let z2i = d_in_im[1] + d_in_im[3];
            let z3r = d_in_re[1] - d_in_re[3]; let z3i = d_in_im[1] - d_in_im[3];
            t_re[t_off] = z0r + z2r;     t_im[t_off] = z0i + z2i;
            t_re[t_off + 1] = z1r - z3i; t_im[t_off + 1] = z1i + z3r;
            t_re[t_off + 2] = z0r - z2r; t_im[t_off + 2] = z0i - z2i;
            t_re[t_off + 3] = z1r + z3i; t_im[t_off + 3] = z1i - z3r;
        } else {
            aac_dft32_pos(d_in_re[..], d_in_im[..], d_out_re[..], d_out_im[..]);
            for rk in 32 {
                t_re[t_off + rk] = d_out_re[rk];
                t_im[t_off + rk] = d_out_im[rk];
            }
        }
    }

    var s_re: f64[15] = [0.0; 15];
    var s_im: f64[15] = [0.0; 15];
    var u_re: f64[5]  = [0.0; 5];
    var u_im: f64[5]  = [0.0; 5];
    let c3:  f64 = -0.5;
    let s3:  f64 = 0.8660254037844386;
    let c51: f64 = 0.3090169943749474;
    let s51: f64 = 0.9510565162951535;
    let c52: f64 = -0.8090169943749473;
    let s52: f64 = 0.5877852522924731;

    for rk in k_len {
        for j5 in 5 {
            let a0 = (3 * j5) % 15;
            let a1 = (5 + a0) % 15;
            let a2 = (10 + a0) % 15;
            let x0r: f64 = t_re[a0 * k_len + rk]; let x0i: f64 = t_im[a0 * k_len + rk];
            let x1r: f64 = t_re[a1 * k_len + rk]; let x1i: f64 = t_im[a1 * k_len + rk];
            let x2r: f64 = t_re[a2 * k_len + rk]; let x2i: f64 = t_im[a2 * k_len + rk];
            let tr = x1r + x2r; let ti = x1i + x2i;
            let dr = x1r - x2r; let di = x1i - x2i;
            s_re[j5] = x0r + tr; s_im[j5] = x0i + ti;
            let br = x0r + c3 * tr; let bi = x0i + c3 * ti;
            let cr = -s3 * di;      let ci = s3 * dr;
            s_re[5 + j5] = br + cr;  s_im[5 + j5] = bi + ci;
            s_re[10 + j5] = br - cr; s_im[10 + j5] = bi - ci;
        }
        for r3 in 3 {
            let so = r3 * 5;
            let b0r = s_re[so];     let b0i = s_im[so];
            let b1r = s_re[so + 1]; let b1i = s_im[so + 1];
            let b2r = s_re[so + 2]; let b2i = s_im[so + 2];
            let b3r = s_re[so + 3]; let b3i = s_im[so + 3];
            let b4r = s_re[so + 4]; let b4i = s_im[so + 4];
            let t1r = b1r + b4r; let t1i = b1i + b4i;
            let t2r = b2r + b3r; let t2i = b2i + b3i;
            let d1r = b1r - b4r; let d1i = b1i - b4i;
            let d2r = b2r - b3r; let d2i = b2i - b3i;
            u_re[0] = b0r + t1r + t2r; u_im[0] = b0i + t1i + t2i;
            let p1r = b0r + c51 * t1r + c52 * t2r; let p1i = b0i + c51 * t1i + c52 * t2i;
            let q1r = -(s51 * d1i + s52 * d2i);    let q1i = s51 * d1r + s52 * d2r;
            u_re[1] = p1r + q1r; u_im[1] = p1i + q1i;
            u_re[4] = p1r - q1r; u_im[4] = p1i - q1i;
            let p2r = b0r + c52 * t1r + c51 * t2r; let p2i = b0i + c52 * t1i + c51 * t2i;
            let q2r = -(s52 * d1i - s51 * d2i);    let q2i = s52 * d1r - s51 * d2r;
            u_re[2] = p2r + q2r; u_im[2] = p2i + q2i;
            u_re[3] = p2r - q2r; u_im[3] = p2i - q2i;
            for r5 in 5 {
                let r15 = (10 * r3 + 6 * r5) % 15;
                let oi = (a_stride * r15 + b_stride * rk) % m;
                guard oi >= 0 && oi < m else { return; }
                work_re[oi] = u_re[r5] as f32;
                work_im[oi] = u_im[r5] as f32;
            }
        }
    }
}

// Executes AAC-960 IMDCT of length `blocksize` (`1920` or `240`) with `(2.0 / blocksize)` normalization (`checkfree`).
checkfree fn aac_imdct_960(
    spec:      const f32[:],
    blocksize: i64,
    tw_re:     const f32[:],
    tw_im:     const f32[:],
    work_re:   f32[:],
    work_im:   f32[:],
    out:       f32[:],
) {
    guard blocksize == 1920 || blocksize == 240 else { return; }
    let n2 = blocksize >> 1;
    let m = blocksize >> 2;
    let m2 = m >> 1;
    guard spec.len >= n2 && out.len >= blocksize else { return; }
    guard tw_re.len >= m && tw_im.len >= m && work_re.len >= m && work_im.len >= m else { return; }

    for j in m {
        let j2 = j * 2;
        let ri = n2 - 1 - j2;
        guard ri >= 0 && ri < n2 else { return; }
        let xr = spec[j2];
        let xi = -spec[ri];
        let tr = tw_re[j];
        let ti = tw_im[j];
        work_re[j] = xr * tr - xi * ti;
        work_im[j] = xr * ti + xi * tr;
    }

    aac_fft_gt_pos(work_re, work_im, m);

    let scale: f32 = if m == 480 { 1.0 / 960.0 } else { 1.0 / 120.0 };
    for r in m2 {
        let tr = tw_re[r];
        let ti = tw_im[r];
        let cr = (work_re[r] * tr - work_im[r] * ti) * scale;
        let ci = (work_re[r] * ti + work_im[r] * tr) * scale;
        let r2 = r * 2;
        let rev = m - 1 - r2;
        guard r2 >= 0 && rev >= 0 && 3 * m + r2 < blocksize && 2 * m + rev < blocksize && m + r2 < blocksize else { return; }
        out[3 * m + r2] = -cr;
        out[2 * m + rev] = -cr;
        out[rev] = ci;
        out[m + r2] = -ci;
    }
    for j in m2 {
        let r = m2 + j;
        let tr = tw_re[r];
        let ti = tw_im[r];
        let cr = (work_re[r] * tr - work_im[r] * ti) * scale;
        let ci = (work_re[r] * ti + work_im[r] * tr) * scale;
        let idx = j * 2;
        let rev = m - 1 - idx;
        guard idx >= 0 && rev >= 0 && 3 * m + rev < blocksize && 2 * m + idx < blocksize && m + rev < blocksize else { return; }
        out[idx] = cr;
        out[m + rev] = -cr;
        out[3 * m + rev] = -ci;
        out[2 * m + idx] = -ci;
    }
}

// Runs IMDCT, applies the previous/current Sine or KBD window, and overlap-adds into interleaved `out_pcm` (`checkfree`).
// Interleaves 2 planar 1024-sample channels into `out_pcm[0..2048]` (`checkfree`).
checkfree fn aac_interleave_2ch(c0: const f32[:], c1: const f32[:], out_pcm: f32[:]) {
    guard c0.len >= 1024 && c1.len >= 1024 && out_pcm.len >= 2048 else { return; }
    let s0 = c0[0..1024];
    let s1 = c1[0..1024];
    let dst = out_pcm[0..2048];
    guard s0.len == 1024 && s1.len == 1024 && dst.len == 2048 else { return; }
    for g in 256 {
        let i = g * 4;
        let d = g * 8;
        guard i >= 0 && i + 3 < 1024 && d >= 0 && d + 7 < 2048 else { break; }
        dst[d] = s0[i];         dst[d + 1] = s1[i];
        dst[d + 2] = s0[i + 1]; dst[d + 3] = s1[i + 1];
        dst[d + 4] = s0[i + 2]; dst[d + 5] = s1[i + 2];
        dst[d + 6] = s0[i + 3]; dst[d + 7] = s1[i + 3];
    }
}

checkfree fn aac_interleave_6ch(
    c0:      const f32[:],
    c1:      const f32[:],
    c2:      const f32[:],
    c3:      const f32[:],
    c4:      const f32[:],
    c5:      const f32[:],
    out_pcm: f32[:],
) {
    guard c0.len >= 1024 && c1.len >= 1024 && c2.len >= 1024 &&
          c3.len >= 1024 && c4.len >= 1024 && c5.len >= 1024 && out_pcm.len >= 6144 else {
        return;
    }
    let s0 = c0[0..1024];
    let s1 = c1[0..1024];
    let s2 = c2[0..1024];
    let s3 = c3[0..1024];
    let s4 = c4[0..1024];
    let s5 = c5[0..1024];
    let dst = out_pcm[0..6144];
    guard s0.len == 1024 && s1.len == 1024 && s2.len == 1024 &&
          s3.len == 1024 && s4.len == 1024 && s5.len == 1024 && dst.len == 6144 else {
        return;
    }
    for g in 256 {
        let i = g * 4;
        let d = g * 24;
        guard i >= 0 && i < 1024 && i + 3 < 1024 && d >= 0 && d < 6144 && d + 23 < 6144 else {
            break;
        }
        dst[d] = s0[i];          dst[d + 1] = s1[i];      dst[d + 2] = s2[i];
        dst[d + 3] = s3[i];      dst[d + 4] = s4[i];      dst[d + 5] = s5[i];
        dst[d + 6] = s0[i + 1];  dst[d + 7] = s1[i + 1];  dst[d + 8] = s2[i + 1];
        dst[d + 9] = s3[i + 1];  dst[d + 10] = s4[i + 1]; dst[d + 11] = s5[i + 1];
        dst[d + 12] = s0[i + 2]; dst[d + 13] = s1[i + 2]; dst[d + 14] = s2[i + 2];
        dst[d + 15] = s3[i + 2]; dst[d + 16] = s4[i + 2]; dst[d + 17] = s5[i + 2];
        dst[d + 18] = s0[i + 3]; dst[d + 19] = s1[i + 3]; dst[d + 20] = s2[i + 3];
        dst[d + 21] = s3[i + 3]; dst[d + 22] = s4[i + 3]; dst[d + 23] = s5[i + 3];
    }
}

checkfree fn aac_window_overlap_channel(
    spec:           const f32[:],
    is_960:         bool,
    window_seq:     u8,
    cur_win_shape:  u8,
    prev_win_shape: u8,
    work_re:        f32[:],
    work_im:        f32[:],
    time_buf:       f32[:],
    overlap:        f32[:],
    out_pcm:        f32[:],
    ch:             i64,
    nch:            i64,
    max_nz:         i64 = 1024,
) {
    let half_len:  i64 = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let full_len:  i64 = half_len * 2;
    let short_len: i64 = if is_960 { AAC_SHORT_960_SAMPLES } else { AAC_SHORT_SAMPLES };
    let pad_len:   i64 = (half_len - short_len) >> 1;
    guard half_len > 0 && short_len > 0 && short_len * 2 <= 256 && full_len >= half_len * 2 else { return; }
    guard pad_len >= 0 && pad_len + short_len <= half_len else { return; }
    guard spec.len >= half_len && time_buf.len >= full_len && overlap.len >= half_len else { return; }
    guard work_re.len >= 512 && work_im.len >= 512 else { return; }
    guard nch >= 1 && nch <= AAC_MAX_CHANNELS && ch >= 0 && ch < nch else { return; }
    let req_out = half_len * nch;
    guard out_pcm.len >= req_out && out_pcm.len >= half_len else { return; }

    if !is_960 && window_seq == AAC_WIN_ONLY_LONG {
        if max_nz == 0 {
            if nch == 1 {
                guard out_pcm.len >= 1024 else { return; }
                for i in 1024 {
                    out_pcm[i] = overlap[i];
                    overlap[i] = 0.0;
                }
                return;
            }
            var d = ch;
            for i in 1024 {
                guard d >= 0 && d < out_pcm.len else { break; }
                out_pcm[d] = overlap[i];
                overlap[i] = 0.0;
                d += nch;
            }
            return;
        }
        let lwin_prev = if prev_win_shape != 0 { AAC_KBD_1024_SC[..] } else { AAC_SINE_1024_SC[..] };
        let lwin_cur_rev = if cur_win_shape != 0 { AAC_KBD_1024_SC_REV[..] } else { AAC_SINE_1024_SC_REV[..] };
        aac_imdct_2048_ola(
            spec, lwin_prev, lwin_cur_rev, overlap, out_pcm, ch, nch, max_nz,
        );
        return;
    }

    let swin_prev = if is_960 {
        if prev_win_shape != 0 { AAC_KBD_120[..] } else { AAC_SINE_120[..] }
    } else {
        if prev_win_shape != 0 { AAC_KBD_128[..] } else { AAC_SINE_128[..] }
    };
    let swin_cur = if is_960 {
        if cur_win_shape != 0 { AAC_KBD_120[..] } else { AAC_SINE_120[..] }
    } else {
        if cur_win_shape != 0 { AAC_KBD_128[..] } else { AAC_SINE_128[..] }
    };
    guard swin_prev.len >= short_len && swin_cur.len >= short_len else { return; }

    if window_seq == AAC_WIN_EIGHT_SHORT {
        aac_zero_f32(time_buf, full_len);
        var short_buf: f32[256] = [0.0; 256];
        for w in 8 {
            let s_off = w * short_len;
            let s_end = s_off + short_len;
            let d_off = pad_len + s_off;
            guard s_off >= 0 && s_end >= s_off && s_end <= spec.len && d_off >= 0 && d_off + short_len * 2 <= full_len else { break; }
            if is_960 {
                aac_imdct_960(
                    spec[s_off..s_end], 240,
                    AAC_TW_RE_240[..], AAC_TW_IM_240[..],
                    work_re, work_im, short_buf[..],
                );
            } else {
                aac_imdct(
                    spec[s_off..s_end], 256,
                    AAC_TW_RE_256[..], AAC_TW_IM_256[..],
                    AAC_TW_RE_256[..0], AAC_TW_IM_256[..0],
                    AAC_R4_TW_256[..], 24, AAC_BITREV_256[..],
                    work_re, work_im, short_buf[..],
                );
            }
            let w_left = if w == 0 { swin_prev } else { swin_cur };
            guard w_left.len >= short_len else { break; }
            for i in short_len {
                let d0 = d_off + i;
                let d1 = d0 + short_len;
                let s1 = short_len + i;
                let r_idx = short_len - 1 - i;
                guard d0 >= 0 && d0 < time_buf.len && d1 >= 0 && d1 < time_buf.len && s1 >= 0 && s1 < 256 && r_idx >= 0 && r_idx < swin_cur.len else { break; }
                time_buf[d0] += short_buf[i] * w_left[i];
                time_buf[d1] += short_buf[s1] * swin_cur[r_idx];
            }
        }
    } else {
        if is_960 {
            aac_imdct_960(
                spec, 1920,
                AAC_TW_RE_1920[..], AAC_TW_IM_1920[..],
                work_re, work_im, time_buf,
            );
        } else {
            aac_imdct(
                spec, 2048,
                AAC_TW_RE_2048[..], AAC_TW_IM_2048[..],
                AAC_FFT_RE_2048[..], AAC_FFT_IM_2048[..],
                AAC_R4_TW_2048[..], 128, AAC_BITREV_2048[..],
                work_re, work_im, time_buf,
            );
        }
        let lwin_prev = if is_960 {
            if prev_win_shape != 0 { AAC_KBD_960[..] } else { AAC_SINE_960[..] }
        } else {
            if prev_win_shape != 0 { AAC_KBD_1024[..] } else { AAC_SINE_1024[..] }
        };
        let lwin_cur = if is_960 {
            if cur_win_shape != 0 { AAC_KBD_960[..] } else { AAC_SINE_960[..] }
        } else {
            if cur_win_shape != 0 { AAC_KBD_1024[..] } else { AAC_SINE_1024[..] }
        };
        guard lwin_prev.len >= half_len && lwin_cur.len >= half_len else { return; }

        if window_seq != AAC_WIN_LONG_STOP {
            for i in half_len {
                time_buf[i] *= lwin_prev[i];
            }
        } else {
            for i in pad_len {
                time_buf[i] = 0.0;
            }
            for i in short_len {
                let dst = pad_len + i;
                guard dst >= 0 && dst < time_buf.len else { break; }
                time_buf[dst] *= swin_prev[i];
            }
        }

        if window_seq != AAC_WIN_LONG_START {
            for i in half_len {
                let dst = half_len + i;
                let r_idx = half_len - 1 - i;
                guard dst >= 0 && dst < time_buf.len && r_idx >= 0 && r_idx < lwin_cur.len else { break; }
                time_buf[dst] *= lwin_cur[r_idx];
            }
        } else {
            let start_s = half_len + pad_len;
            let zero_s = start_s + short_len;
            for i in short_len {
                let dst = start_s + i;
                let r_idx = short_len - 1 - i;
                guard dst >= 0 && dst < full_len && r_idx >= 0 && r_idx < short_len else { break; }
                time_buf[dst] *= swin_cur[r_idx];
            }
            for i in pad_len {
                let dst = zero_s + i;
                guard dst >= 0 && dst < full_len else { break; }
                time_buf[dst] = 0.0;
            }
        }
    }

    if nch == 1 {
        for i in half_len {
            out_pcm[i] = overlap[i] + time_buf[i];
        }
    } else {
        for i in half_len {
            let dst_idx = i * nch + ch;
            guard dst_idx >= 0 && dst_idx < out_pcm.len else { break; }
            out_pcm[dst_idx] = overlap[i] + time_buf[i];
        }
    }
    for i in half_len {
        let src_i = half_len + i;
        guard src_i >= 0 && src_i < time_buf.len else { break; }
        overlap[i] = time_buf[src_i];
    }
}

struct MixGains {
    l: f32 = 0.0,
    r: f32 = 0.0,
}

// Returns ITU-R BS.775 stereo downmix `(gain_l, gain_r)` for PCM channel `pcm_ch` in an `nch` layout.
inline fn aac_downmix_gains(nch: i64, pcm_ch: i64) -> MixGains {
    if pcm_ch == 0 { return MixGains { l: 1.0, r: 0.0 }; }
    if pcm_ch == 1 { return MixGains { l: 0.0, r: 1.0 }; }
    if pcm_ch == 2 { return MixGains { l: AAC_DOWNMIX_INV_SQRT2, r: AAC_DOWNMIX_INV_SQRT2 }; }
    if nch == 4 && pcm_ch == 3 {
        return MixGains { l: AAC_DOWNMIX_HALF, r: AAC_DOWNMIX_HALF };
    }
    if nch == 5 {
        if pcm_ch == 3 { return MixGains { l: AAC_DOWNMIX_INV_SQRT2, r: 0.0 }; }
        if pcm_ch == 4 { return MixGains { l: 0.0, r: AAC_DOWNMIX_INV_SQRT2 }; }
    }
    if nch == 6 {
        if pcm_ch == 4 { return MixGains { l: AAC_DOWNMIX_INV_SQRT2, r: 0.0 }; }
        if pcm_ch == 5 { return MixGains { l: 0.0, r: AAC_DOWNMIX_INV_SQRT2 }; }
    }
    if nch == 7 || nch == 8 {
        if pcm_ch == 4 || pcm_ch == 6 { return MixGains { l: AAC_DOWNMIX_INV_SQRT2, r: 0.0 }; }
        if pcm_ch == 5 || pcm_ch == 7 { return MixGains { l: 0.0, r: AAC_DOWNMIX_INV_SQRT2 }; }
    }
    return MixGains { .. };
}

// Accumulates a single-channel PCM block `ch_pcm[0..nsamp]` into stereo `out_pcm` (`checkfree`).
checkfree fn aac_accum_downmix(
    ch_pcm:  const f32[:],
    out_pcm: f32[:],
    nsamp:   i64,
    gl:      f32,
    gr:      f32,
) {
    if gl == 0.0 && gr == 0.0 {
        return;
    }
    guard nsamp >= 0 && ch_pcm.len >= nsamp && nsamp <= out_pcm.len / 2 else { return; }
    for i in nsamp {
        let s = ch_pcm[i];
        let o0 = i * 2;
        let o1 = o0 + 1;
        guard o0 >= 0 && o0 < out_pcm.len && o1 >= 0 && o1 < out_pcm.len else { break; }
        out_pcm[o0] += s * gl;
        out_pcm[o1] += s * gr;
    }
}

// SBR freestanding math, CRC-10, header/table builder, and bitstream element parser (ISO/IEC 14496-3 Subpart 4).

inline fn sbr_round_pos(x: f64) -> i32 {
    if x <= 0.0 { return 0; }
    return (x + 0.5) as! i32;
}

inline fn sbr_log2_f64(x: f64) -> f64 {
    guard (x - x) == 0.0 && x > 0.0 else { return 0.0; }
    var m = x;
    var e: i32 = 0;
    while m >= 2.0 {
        m *= 0.5;
        e += 1;
    }
    while m < 1.0 {
        m *= 2.0;
        e -= 1;
    }
    let t = (m - 1.0) / (m + 1.0);
    let t2 = t * t;
    let ln_m = 2.0 * t * (1.0 + t2 * (1.0 / 3.0 + t2 * (1.0 / 5.0 + t2 * (1.0 / 7.0 + t2 * (1.0 / 9.0 + t2 * (1.0 / 11.0 + t2 * (1.0 / 13.0)))))));
    return e + ln_m * 1.4426950408889634;
}

inline fn sbr_pow2_f64(x: f64) -> f64 {
    guard (x - x) == 0.0 else { return 0.0; }
    if x <= -125.0 { return 0.0; }
    if x >= 126.0 { return 1.0e37; }
    var k = x as! i32;
    if k > x { k -= 1; }
    let f = x - k;
    let p = 1.0 + f * (0.6931471805599453 + f * (0.24022650695910072 + f * (0.05550410866482158 + f * (0.009618129107628477 + f * (0.0013333558146428443 + f * (0.0001540353039338161 + f * 1.525273380405984e-05))))));
    let scale: f64 = binary::f32_of_bits(((127 + k) << 23) as! u32);
    return p * scale;
}

inline fn sbr_sort_i32(arr: i32[:], count: i64) {
    guard count > 1 && count <= arr.len else { return; }
    for i in 1..count {
        let key = arr[i];
        var j = i;
        while j > 0 && arr[j - 1] > key {
            arr[j] = arr[j - 1];
            j -= 1;
        }
        arr[j] = key;
    }
}

// Computes the 10-bit SBR CRC (`poly = 0x233`) over `bit_len` bits starting at `bit_off`.
fn sbr_crc10(data: const u8[:], bit_off: i64, bit_len: i64) -> u16 {
    guard bit_off >= 0 && bit_len >= 0 && bit_off + bit_len <= data.len * 8 else { return 0; }
    var crc: u32 = 0;
    for i in bit_len {
        let pos = bit_off + i;
        let b = ((data[pos >> 3] >> (7 - (pos & 7))) & 1) as u32;
        let c = ((crc >> 9) & 1) ^ b;
        crc = (crc << 1) & 0x3FF;
        if c != 0 {
            crc ^= 0x233;
        }
    }
    return crc as! u16;
}

// Parses an SBR `sbr_header()` structure into `hdr`, returning `false` on EOF.
fn sbr_parse_header(br: BitReader&, src: const u8[:]) -> AacSbrHeader, bool {
    var hdr = AacSbrHeader {
        amp_res:        1,
        start_freq:     0,
        stop_freq:      0,
        xover_band:     0,
        freq_scale:     2,
        alter_scale:    1,
        noise_bands:    2,
        limiter_bands:  2,
        limiter_gains:  2,
        interp_freq:    1,
        smoothing_mode: 1,
    };
    let amp_r, ok0 = br.read_u32(src, 1);
    let sf, ok1 = br.read_u32(src, 4);
    let st, ok2 = br.read_u32(src, 4);
    let xo, ok3 = br.read_u32(src, 3);
    let _res, ok4 = br.read_u32(src, 2);
    let ex1, ok5 = br.read_u32(src, 1);
    let ex2, ok6 = br.read_u32(src, 1);
    guard ok0 && ok1 && ok2 && ok3 && ok4 && ok5 && ok6 else { return hdr, false; }

    hdr.amp_res = amp_r as! u8;
    hdr.start_freq = sf as! u8;
    hdr.stop_freq = st as! u8;
    hdr.xover_band = xo as! u8;

    if ex1 != 0 {
        let fs, a0 = br.read_u32(src, 2);
        let al, a1 = br.read_u32(src, 1);
        let nb, a2 = br.read_u32(src, 2);
        guard a0 && a1 && a2 else { return hdr, false; }
        hdr.freq_scale = fs as! u8;
        hdr.alter_scale = al as! u8;
        hdr.noise_bands = nb as! u8;
    }
    if ex2 != 0 {
        let lb, b0 = br.read_u32(src, 2);
        let lg, b1 = br.read_u32(src, 2);
        let it, b2 = br.read_u32(src, 1);
        let sm, b3 = br.read_u32(src, 1);
        guard b0 && b1 && b2 && b3 else { return hdr, false; }
        hdr.limiter_bands = lb as! u8;
        hdr.limiter_gains = lg as! u8;
        hdr.interp_freq = it as! u8;
        hdr.smoothing_mode = sm as! u8;
    }
    return hdr, true;
}

inline fn sbr_hdr_freq_changed(a: const AacSbrHeader&, b: const AacSbrHeader&) -> bool {
    return a.start_freq != b.start_freq || a.stop_freq != b.stop_freq ||
           a.xover_band != b.xover_band || a.freq_scale != b.freq_scale ||
           a.alter_scale != b.alter_scale || a.noise_bands != b.noise_bands ||
           a.limiter_bands != b.limiter_bands;
}

fn sbr_calc_k0_k2(
    hdr:     const AacSbrHeader&,
    sbr_fs:  u32,
    scratch: AacSbrScratch&,
) -> i32, i32, bool {
    let fs: i64 = if sbr_fs >= 8000 { sbr_fs } else { 44100 };
    var start_min: i32 = 0;
    var row:       i64 = 0;
    if fs < 27713 {
        start_min = ((3000 * 128 + fs / 2) / fs) as! i32;
        row = if fs < 18783 { 0 } else if fs < 23004 { 1 } else { 2 };
    } else if fs < 55426 {
        start_min = ((4000 * 128 + fs / 2) / fs) as! i32;
        row = if fs < 37566 { 3 } else { 4 };
    } else {
        start_min = ((5000 * 128 + fs / 2) / fs) as! i32;
        row = 5;
    }
    let sf_idx = hdr.start_freq as i64;
    guard sf_idx >= 0 && sf_idx < 16 else { return 0, 0, false; }
    let k0 = start_min + SBR_OFFSET[row * 16 + sf_idx];
    guard k0 >= 1 && k0 <= 32 else { return 0, 0, false; }

    let stop_hz: i64 = if fs < 27713 { 6000 } else if fs < 55426 { 8000 } else { 10000 };
    let stop_min = ((stop_hz * 128 + fs / 2) / fs) as! i32;

    var k2: i32 = 0;
    if hdr.stop_freq == 14 {
        k2 = k0 * 2;
        if k2 > 64 { k2 = 64; }
    } else if hdr.stop_freq == 15 {
        k2 = k0 * 3;
        if k2 > 64 { k2 = 64; }
    } else {
        guard hdr.stop_freq <= 13 && stop_min > 0 && stop_min <= 64 else { return 0, 0, false; }
        let ratio_log = sbr_log2_f64(64.0 / stop_min);
        var prev_s = stop_min;
        for i in 1..14 {
            let cur_s = if i == 13 {
                64
            } else {
                sbr_round_pos(stop_min * sbr_pow2_f64(i * ratio_log / 13.0))
            };
            scratch.t_dk[i - 1] = cur_s - prev_s;
            prev_s = cur_s;
        }
        sbr_sort_i32(scratch.t_dk[..], 13);
        var acc = stop_min;
        for i in hdr.stop_freq {
            acc += scratch.t_dk[i];
        }
        k2 = if acc > 64 { 64 } else { acc };
    }
    guard k2 > k0 && k2 <= 64 && (k2 - k0) <= AAC_SBR_MAX_BANDS else { return 0, 0, false; }
    return k0, k2, true;
}

fn sbr_calc_f_master(
    hdr:     const AacSbrHeader&,
    k0:      i32,
    k2:      i32,
    scratch: AacSbrScratch&,
) -> i64, bool {
    if hdr.freq_scale == 0 {
        let dk: i32 = if hdr.alter_scale == 0 { 1 } else { 2 };
        var num_bands: i64 = if hdr.alter_scale == 0 {
            ((k2 - k0) / 2) * 2
        } else {
            sbr_round_pos((k2 - k0) / 4.0) * 2
        };
        guard num_bands >= 1 && num_bands <= 63 else { return 0, false; }
        let k2_ach = k0 + (num_bands as! i32) * dk;
        var k2_diff = k2 - k2_ach;
        for k in num_bands {
            scratch.t_v0[k] = dk;
        }
        if k2_diff != 0 {
            let incr: i64 = if k2_diff > 0 { -1 } else { 1 };
            var idx: i64 = if k2_diff > 0 { num_bands - 1 } else { 0 };
            while k2_diff != 0 {
                guard idx >= 0 && idx < num_bands else { return 0, false; }
                scratch.t_v0[idx] -= incr as! i32;
                guard scratch.t_v0[idx] > 0 else { return 0, false; }
                idx += incr;
                k2_diff += incr as! i32;
            }
        }
        scratch.t_fm[0] = k0;
        for k in num_bands {
            scratch.t_fm[k + 1] = scratch.t_fm[k] + scratch.t_v0[k];
        }
        return num_bands, true;
    }

    var bands: f64 = 10.0;
    if hdr.freq_scale == 1 { bands = 12.0; }
    else if hdr.freq_scale == 3 { bands = 8.0; }
    let warp: f64 = if hdr.alter_scale != 0 { 1.3 } else { 1.0 };
    let two_regions = k2 > k0 * 2.2449;
    let k1: i32 = if two_regions { k0 * 2 } else { k2 };

    let nb0 = (sbr_round_pos(bands * sbr_log2_f64((k1 as f64) / k0) * 0.5) * 2) as i64;
    guard nb0 >= 1 && nb0 <= 64 else { return 0, false; }
    let log_r0 = sbr_log2_f64((k1 as f64) / k0);
    var prev0 = k0;
    for k in 1..nb0 + 1 {
        let cur0 = if k == nb0 {
            k1
        } else {
            sbr_round_pos(k0 * sbr_pow2_f64(k * log_r0 / nb0))
        };
        let d0 = cur0 - prev0;
        guard d0 > 0 else { return 0, false; }
        scratch.t_v0[k - 1] = d0;
        prev0 = cur0;
    }
    sbr_sort_i32(scratch.t_v0[..], nb0);

    var nb1: i64 = 0;
    if two_regions {
        nb1 = sbr_round_pos(bands * sbr_log2_f64((k2 as f64) / k1) / (2.0 * warp)) * 2;
        guard nb1 >= 1 && nb0 + nb1 <= 64 else { return 0, false; }
        let log_r1 = sbr_log2_f64((k2 as f64) / k1);
        var prev1 = k1;
        for k in 1..nb1 + 1 {
            let cur1 = if k == nb1 {
                k2
            } else {
                sbr_round_pos(k1 * sbr_pow2_f64(k * log_r1 / nb1))
            };
            let d1 = cur1 - prev1;
            guard d1 > 0 else { return 0, false; }
            scratch.t_v1[k - 1] = d1;
            prev1 = cur1;
        }
        sbr_sort_i32(scratch.t_v1[..], nb1);
        if scratch.t_v1[0] < scratch.t_v0[nb0 - 1] {
            var chg = scratch.t_v0[nb0 - 1] - scratch.t_v1[0];
            let max_chg = (scratch.t_v1[nb1 - 1] - scratch.t_v1[0]) / 2;
            if chg > max_chg { chg = max_chg; }
            scratch.t_v1[0] += chg;
            scratch.t_v1[nb1 - 1] -= chg;
            sbr_sort_i32(scratch.t_v1[..], nb1);
        }
    }

    let n_master = nb0 + nb1;
    guard n_master >= 1 && n_master <= 64 else { return 0, false; }
    scratch.t_fm[0] = k0;
    for k in nb0 {
        scratch.t_fm[k + 1] = scratch.t_fm[k] + scratch.t_v0[k];
    }
    for k in nb1 {
        scratch.t_fm[nb0 + k + 1] = scratch.t_fm[nb0 + k] + scratch.t_v1[k];
    }
    return n_master, true;
}

fn sbr_calc_patches(
    k0:       i32,
    kx:       i32,
    k2:       i32,
    n_master: i64,
    scratch:  AacSbrScratch&,
    tbls:     AacSbrTables&,
) -> bool {
    var msb = k0;
    var sb = kx;
    var p: i64 = 0;
    var retried = false;
    while sb < k2 {
        guard p < 6 else { return false; }
        var k = n_master;
        var found = false;
        var j_found:   i32 = sb;
        var odd_found: i32 = 0;
        while k > 0 {
            let j = scratch.t_fm[k];
            let odd = (j - 2 + k0) & 1;
            if j <= k0 - 1 + msb - odd {
                j_found = j;
                odd_found = odd;
                found = true;
                break;
            }
            k -= 1;
        }
        if !found || j_found <= sb {
            if !retried && msb != sb {
                msb = sb;
                retried = true;
                continue;
            }
            return false;
        }
        let pn = j_found - sb;
        let ps = k0 - odd_found - pn;
        guard pn > 0 && ps >= 1 && ps + pn <= k0 else { return false; }
        tbls.patch_num[p] = pn as! u8;
        tbls.patch_start[p] = ps as! u8;
        sb = j_found;
        msb = sb;
        p += 1;
        retried = false;
    }
    guard p >= 1 && p <= 5 else { return false; }
    tbls.num_patches = p as! u8;
    return true;
}

fn sbr_calc_limiter_table(
    hdr:     const AacSbrHeader&,
    scratch: AacSbrScratch&,
    tbls:    AacSbrTables&,
) -> bool {
    let nl = tbls.nl as i64;
    guard nl >= 1 && nl < 25 else { return false; }
    if hdr.limiter_bands == 0 {
        tbls.n_lim = 1;
        tbls.f_lim[0] = tbls.fl[0];
        tbls.f_lim[1] = tbls.fl[nl];
        return true;
    }

    let lb_idx = (hdr.limiter_bands as i64) & 3;
    let lim_oct = SBR_LIM_BANDS_OCT[lb_idx];
    let np = tbls.num_patches as i64;
    guard np >= 0 && np <= 5 else { return false; }
    var pb_val: i32 = tbls.kx;
    var npb:    i64 = 0;
    for p in np {
        pb_val += tbls.patch_num[p];
        if p + 1 < np {
            scratch.t_pb[npb] = pb_val;
            npb += 1;
        }
    }

    var cnt: i64 = 0;
    for i in nl + 1 {
        guard cnt >= 0 && cnt < 32 else { return false; }
        scratch.t_lim[cnt] = tbls.fl[i];
        cnt += 1;
    }
    guard npb >= 0 && npb <= 5 else { return false; }
    for i in npb {
        guard cnt >= 0 && cnt < 32 else { return false; }
        scratch.t_lim[cnt] = scratch.t_pb[i];
        cnt += 1;
    }
    sbr_sort_i32(scratch.t_lim[..], cnt);

    var nr_lim = cnt - 1;
    var k: i64 = 1;
    while k <= nr_lim && nr_lim < 32 {
        let a = scratch.t_lim[k - 1];
        let b = scratch.t_lim[k];
        if a == b {
            for m in k..nr_lim {
                scratch.t_lim[m] = scratch.t_lim[m + 1];
            }
            nr_lim -= 1;
            continue;
        }
        let n_oct = aac_log2_f32((b as f32) / a);
        if n_oct * lim_oct < 0.49 {
            var b_is_pb = false;
            var a_is_pb = false;
            for i in npb {
                if scratch.t_pb[i] == b { b_is_pb = true; }
                if scratch.t_pb[i] == a { a_is_pb = true; }
            }
            if k < nr_lim && !b_is_pb {
                for m in k..nr_lim {
                    scratch.t_lim[m] = scratch.t_lim[m + 1];
                }
                nr_lim -= 1;
                continue;
            }
            if k - 1 > 0 && !a_is_pb {
                for m in (k - 1)..nr_lim {
                    scratch.t_lim[m] = scratch.t_lim[m + 1];
                }
                nr_lim -= 1;
                continue;
            }
        }
        k += 1;
    }
    guard nr_lim >= 1 && nr_lim < 32 else { return false; }
    tbls.n_lim = nr_lim as! u8;
    for i in nr_lim + 1 {
        tbls.f_lim[i] = scratch.t_lim[i] as! u8;
    }
    return true;
}

// Builds `f_master`, `f_tablehigh`, `f_tablelow`, `f_tablenoise`, patch map, and `f_tablelim`.
fn sbr_derive_tables(
    hdr:     const AacSbrHeader&,
    sbr_fs:  u32,
    scratch: AacSbrScratch&,
    tbls:    AacSbrTables&,
) -> CodecError {
    let k0, k2, ok_k = sbr_calc_k0_k2(hdr, sbr_fs, scratch);
    guard ok_k else { return CodecError.CorruptedBitstream; }
    let n_master, ok_m = sbr_calc_f_master(hdr, k0, k2, scratch);
    guard ok_m else { return CodecError.CorruptedBitstream; }

    let xover = hdr.xover_band as i64;
    guard xover >= 0 && xover < n_master else { return CodecError.CorruptedBitstream; }
    let nh = n_master - xover;
    guard nh >= 1 && nh <= AAC_SBR_MAX_BANDS else { return CodecError.CorruptedBitstream; }

    let kx = scratch.t_fm[xover];
    let m_bands = k2 - kx;
    guard kx >= 1 && kx <= 32 && m_bands >= 1 && m_bands <= AAC_SBR_MAX_BANDS else {
        return CodecError.CorruptedBitstream;
    }

    tbls.k0 = k0 as! u8;
    tbls.k2 = k2 as! u8;
    tbls.kx = kx as! u8;
    tbls.m_bands = m_bands as! u8;
    tbls.nh = nh as! u8;
    for i in nh + 1 {
        tbls.fh[i] = scratch.t_fm[xover + i] as! u8;
    }

    let shift = nh & 1;
    let nl = (nh >> 1) + shift;
    guard nl >= 1 && nl <= 25 else { return CodecError.CorruptedBitstream; }
    tbls.nl = nl as! u8;
    tbls.fl[0] = tbls.fh[0];
    for i in 1..nl + 1 {
        tbls.fl[i] = tbls.fh[2 * i - shift];
    }

    var nq: i64 = 1;
    if hdr.noise_bands > 0 {
        let log_q = sbr_log2_f64((k2 as f64) / kx);
        nq = sbr_round_pos(hdr.noise_bands * log_q);
        if nq < 1 { nq = 1; }
    }
    guard nq >= 1 && nq <= AAC_SBR_MAX_Q && nq <= nl else { return CodecError.CorruptedBitstream; }
    tbls.nq = nq as! u8;
    tbls.f_noise[0] = tbls.fl[0];
    var fl_idx: i64 = 0;
    for k in 1..nq + 1 {
        fl_idx += (nl - fl_idx) / (nq + 1 - k);
        guard fl_idx <= nl else { return CodecError.CorruptedBitstream; }
        tbls.f_noise[k] = tbls.fl[fl_idx];
        guard tbls.f_noise[k] > tbls.f_noise[k - 1] else { return CodecError.CorruptedBitstream; }
    }

    guard sbr_calc_patches(k0, kx, k2, n_master, scratch, tbls) else {
        return CodecError.CorruptedBitstream;
    }
    guard sbr_calc_limiter_table(hdr, scratch, tbls) else {
        return CodecError.CorruptedBitstream;
    }
    return CodecError.None;
}

inline fn sbr_ptr_bits(num_env: i64) -> i32 {
    if num_env >= 4 { return 3; }
    if num_env >= 2 { return 2; }
    return 1;
}

// Parses `sbr_grid()` for one SBR channel across `num_slots` (`30` or `32`) and derives time borders (`t_e`, `t_q`).
fn sbr_parse_grid(
    br:        BitReader&,
    src:       const u8[:],
    hdr:       const AacSbrHeader&,
    num_slots: i64,
    grid:      AacSbrGrid&,
) -> bool {
    guard num_slots == 30 || num_slots == 32 else { return false; }
    let max_trail = num_slots + 6;
    let fclass, ok_fc = br.read_u32(src, 2);
    guard ok_fc else { return false; }
    grid.frame_class = fclass as! u8;

    var bs_ptr:  i64 = 0;
    var num_env: i64 = 0;
    if fclass == 0 {
        let tmp, ok_t = br.read_u32(src, 2);
        guard ok_t else { return false; }
        num_env = 1 << tmp;
        guard num_env >= 1 && num_env <= 4 else { return false; }
        grid.amp_res = if num_env == 1 { 0 } else { hdr.amp_res };
        let fres0, ok_fr = br.read_u32(src, 1);
        guard ok_fr else { return false; }
        grid.t_e[0] = 0;
        for e in num_env {
            grid.fres[e] = fres0 as! u8;
            if e > 0 {
                grid.t_e[e] = ((num_slots * e) / num_env) as! u8;
            }
        }
        grid.t_e[num_env] = num_slots as! u8;
        grid.l_a = -1;
    } else if fclass == 1 {
        let vb1, ok_v = br.read_u32(src, 2);
        let nr1, ok_n = br.read_u32(src, 2);
        guard ok_v && ok_n else { return false; }
        num_env = (nr1 as i64) + 1;
        guard num_env >= 1 && num_env <= 4 else { return false; }
        grid.amp_res = hdr.amp_res;
        grid.t_e[0] = 0;
        var trail: i64 = num_slots + 2 * (vb1 as i64);
        grid.t_e[num_env] = trail as! u8;
        for r in nr1 {
            let rel, ok_r = br.read_u32(src, 2);
            guard ok_r else { return false; }
            trail -= 2 * ((rel as i64) + 1);
            let idx = num_env - 1 - r;
            guard trail > 0 && trail <= max_trail && idx >= 1 && idx < num_env else { return false; }
            grid.t_e[idx] = trail as! u8;
        }
        let pb = sbr_ptr_bits(num_env);
        let ptr, ok_p = br.read_u32(src, pb);
        guard ok_p else { return false; }
        bs_ptr = ptr;
        guard bs_ptr <= num_env + 1 else { return false; }
        grid.l_a = if bs_ptr == 0 {
            -1
        } else if bs_ptr == 1 {
            (num_env - 1) as! i8
        } else {
            (num_env + 1 - bs_ptr) as! i8
        };
        for r in num_env {
            let fr, ok_f = br.read_u32(src, 1);
            guard ok_f else { return false; }
            grid.fres[num_env - 1 - r] = fr as! u8;
        }
    } else if fclass == 2 {
        let vb0, ok_v = br.read_u32(src, 2);
        let nr0, ok_n = br.read_u32(src, 2);
        guard ok_v && ok_n else { return false; }
        num_env = (nr0 as i64) + 1;
        guard num_env >= 1 && num_env <= 4 else { return false; }
        grid.amp_res = hdr.amp_res;
        var lead: i64 = 2 * (vb0 as i64);
        grid.t_e[0] = lead as! u8;
        for r in nr0 {
            let rel, ok_r = br.read_u32(src, 2);
            guard ok_r else { return false; }
            lead += 2 * ((rel as i64) + 1);
            guard lead < num_slots && (r as i64) + 1 < num_env else { return false; }
            grid.t_e[(r as i64) + 1] = lead as! u8;
        }
        grid.t_e[num_env] = num_slots as! u8;
        let pb = sbr_ptr_bits(num_env);
        let ptr, ok_p = br.read_u32(src, pb);
        guard ok_p else { return false; }
        bs_ptr = ptr;
        guard bs_ptr <= num_env + 1 else { return false; }
        grid.l_a = if bs_ptr == 0 {
            -1
        } else if bs_ptr == 1 {
            0
        } else {
            (bs_ptr - 1) as! i8
        };
        for e in num_env {
            let fr, ok_f = br.read_u32(src, 1);
            guard ok_f else { return false; }
            grid.fres[e] = fr as! u8;
        }
    } else {
        let vb0, ok_v0 = br.read_u32(src, 2);
        let vb1, ok_v1 = br.read_u32(src, 2);
        let nr0, ok_n0 = br.read_u32(src, 2);
        let nr1, ok_n1 = br.read_u32(src, 2);
        guard ok_v0 && ok_v1 && ok_n0 && ok_n1 else { return false; }
        num_env = (nr0 as i64) + nr1 + 1;
        guard num_env >= 1 && num_env <= AAC_SBR_MAX_ENV else { return false; }
        grid.amp_res = hdr.amp_res;
        var lead:  i64 = 2 * (vb0 as i64);
        var trail: i64 = num_slots + 2 * (vb1 as i64);
        grid.t_e[0] = lead as! u8;
        grid.t_e[num_env] = trail as! u8;
        for r in nr0 {
            let rel, ok_r = br.read_u32(src, 2);
            guard ok_r else { return false; }
            lead += 2 * ((rel as i64) + 1);
            guard lead < trail && (r as i64) + 1 < num_env else { return false; }
            grid.t_e[(r as i64) + 1] = lead as! u8;
        }
        for r in nr1 {
            let rel, ok_r = br.read_u32(src, 2);
            guard ok_r else { return false; }
            trail -= 2 * ((rel as i64) + 1);
            let idx = num_env - 1 - r;
            guard trail > lead && idx >= 1 && idx < num_env else { return false; }
            grid.t_e[idx] = trail as! u8;
        }
        let pb = sbr_ptr_bits(num_env);
        let ptr, ok_p = br.read_u32(src, pb);
        guard ok_p else { return false; }
        bs_ptr = ptr;
        guard bs_ptr <= num_env + 1 else { return false; }
        grid.l_a = if bs_ptr == 0 {
            -1
        } else if bs_ptr == 1 {
            (num_env - 1) as! i8
        } else {
            (num_env + 1 - bs_ptr) as! i8
        };
        for e in num_env {
            let fr, ok_f = br.read_u32(src, 1);
            guard ok_f else { return false; }
            grid.fres[e] = fr as! u8;
        }
    }

    for e in 1..num_env + 1 {
        guard grid.t_e[e] > grid.t_e[e - 1] && grid.t_e[e] <= max_trail else { return false; }
    }
    guard grid.l_a < num_env else { return false; }

    grid.num_env = num_env as! u8;
    let n_q: i64 = if num_env > 1 { 2 } else { 1 };
    grid.num_noise = n_q as! u8;
    grid.t_q[0] = grid.t_e[0];
    grid.t_q[n_q] = grid.t_e[num_env];
    if n_q == 2 {
        var mid: i64 = 1;
        if fclass == 0 {
            mid = num_env / 2;
        } else if fclass == 2 {
            mid = if bs_ptr == 0 {
                1
            } else if bs_ptr == 1 {
                num_env - 1
            } else {
                bs_ptr - 1
            };
        } else {
            mid = if bs_ptr == 0 || bs_ptr == 1 {
                num_env - 1
            } else {
                num_env + 1 - bs_ptr
            };
        }
        if mid < 1 { mid = 1; }
        if mid >= num_env { mid = num_env - 1; }
        grid.t_q[1] = grid.t_e[mid];
        guard grid.t_q[1] > grid.t_q[0] && grid.t_q[2] > grid.t_q[1] else { return false; }
    }
    return true;
}

fn sbr_parse_dtdf(
    br:   BitReader&,
    src:  const u8[:],
    grid: const AacSbrGrid&,
    de:   u8[:],
    dq:   u8[:],
) -> bool {
    let n_env = grid.num_env as i64;
    let n_q = grid.num_noise as i64;
    guard n_env <= de.len && n_q <= dq.len else { return false; }
    for e in n_env {
        let b, ok = br.read_u32(src, 1);
        guard ok else { return false; }
        de[e] = b as! u8;
    }
    for q in n_q {
        let b, ok = br.read_u32(src, 1);
        guard ok else { return false; }
        dq[q] = b as! u8;
    }
    return true;
}

fn sbr_map_prev_e_idx(tbls: const AacSbrTables&, prev_fres: u8, cur_fres: u8, band: i64) -> i64 {
    let nh = tbls.nh as i64;
    let nl = tbls.nl as i64;
    if prev_fres == cur_fres {
        return band;
    }
    if prev_fres == 1 && cur_fres == 0 {
        let target = tbls.fl[band];
        for k in nh {
            if tbls.fh[k] <= target && target < tbls.fh[k + 1] {
                return k;
            }
        }
        return nh - 1;
    }
    let target = tbls.fh[band];
    for i in nl {
        if tbls.fl[i] <= target && target < tbls.fl[i + 1] {
            return i;
        }
    }
    return nl - 1;
}

fn sbr_decode_env_chan(
    br:      BitReader&,
    src:     const u8[:],
    grid:    const AacSbrGrid&,
    tbls:    const AacSbrTables&,
    de:      const u8[:],
    is_bal:  bool,
    reset:   bool,
    prev_ch: const AacSbrChanState&,
    e_raw:   i16[:],
    last_e:  i16[:],
    last_fr: u8&,
) -> bool {
    let n_env = grid.num_env as i64;
    let amp_3db = grid.amp_res != 0;
    let start_bits: i32 = if is_bal {
        if amp_3db { 5 } else { 6 }
    } else {
        if amp_3db { 6 } else { 7 }
    };
    let shift: i32 = (if amp_3db { 1 } else { 0 }) + (if is_bal { 1 } else { 0 });
    let max_val: i32 = if is_bal {
        48 >> shift
    } else {
        if amp_3db { 63 } else { 127 }
    };
    let cb_base: i64 = if amp_3db {
        if is_bal { 6 } else { 4 }
    } else {
        if is_bal { 2 } else { 0 }
    };

    var prev_fres: u8      = if reset || prev_ch.reset_flag { 1 } else { prev_ch.fres_prev };
    var prev_vec:  i16[48] = [0; 48];
    if !reset && !prev_ch.reset_flag {
        let pn = if prev_fres != 0 { tbls.nh as i64 } else { tbls.nl as i64 };
        for i in pn {
            prev_vec[i] = prev_ch.e_prev[i];
        }
    }

    for e in n_env {
        let fres = grid.fres[e];
        let nbands: i64 = if fres != 0 { tbls.nh } else { tbls.nl };
        guard nbands >= 1 && nbands <= AAC_SBR_MAX_BANDS else { return false; }
        let row_off = e * AAC_SBR_MAX_BANDS;

        if de[e] == 0 {
            let s0, ok_s = br.read_u32(src, start_bits);
            guard ok_s else { return false; }
            var acc = s0 as i32;
            guard acc >= 0 && acc <= max_val else { return false; }
            e_raw[row_off] = (acc << shift) as! i16;
            prev_vec[0] = e_raw[row_off];
            for k in 1..nbands {
                let d = sbr_huff_decode(br, src, cb_base + 1);
                guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                acc += d;
                guard acc >= 0 && acc <= max_val else { return false; }
                let val_15 = (acc << shift) as! i16;
                e_raw[row_off + k] = val_15;
                prev_vec[k] = val_15;
            }
        } else {
            if e == 0 && (reset || prev_ch.reset_flag) {
                return false;
            }
            var cur_vec: i16[48] = [0; 48];
            for k in nbands {
                let d = sbr_huff_decode(br, src, cb_base);
                guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                let src_idx = sbr_map_prev_e_idx(tbls, prev_fres, fres, k);
                let prev_scaled = (prev_vec[src_idx] as i32) >> shift;
                let cur_raw = prev_scaled + d;
                guard cur_raw >= 0 && cur_raw <= max_val else { return false; }
                let val_15 = (cur_raw << shift) as! i16;
                e_raw[row_off + k] = val_15;
                cur_vec[k] = val_15;
            }
            for k in nbands {
                prev_vec[k] = cur_vec[k];
            }
        }
        prev_fres = fres;
    }

    last_fr = prev_fres;
    for k in AAC_SBR_MAX_BANDS {
        last_e[k] = prev_vec[k];
    }
    return true;
}

fn sbr_decode_noise_chan(
    br:      BitReader&,
    src:     const u8[:],
    grid:    const AacSbrGrid&,
    tbls:    const AacSbrTables&,
    dq:      const u8[:],
    is_bal:  bool,
    reset:   bool,
    prev_ch: const AacSbrChanState&,
    q_raw:   i16[:],
    last_q:  i16[:],
) -> bool {
    let n_q = grid.num_noise as i64;
    let nq = tbls.nq as i64;
    guard n_q >= 0 && n_q <= AAC_SBR_MAX_NOISE_ENV && nq >= 1 && nq <= AAC_SBR_MAX_Q else { return false; }
    guard dq.len >= n_q && q_raw.len >= n_q * AAC_SBR_MAX_Q else { return false; }
    let shift:   i32 = if is_bal { 1 } else { 0 };
    let max_val: i32 = if is_bal { 12 } else { 31 };
    let cb:      i64 = if is_bal { 9 } else { 8 };

    var prev_vec: i16[5] = [0; 5];
    if !reset && !prev_ch.reset_flag {
        for i in nq {
            prev_vec[i] = prev_ch.q_prev[i];
        }
    }

    for q_env in n_q {
        let row_off = q_env * AAC_SBR_MAX_Q;
        let q_row = q_raw[row_off..row_off + AAC_SBR_MAX_Q];
        if dq[q_env] == 0 {
            let s0, ok_s = br.read_u32(src, 5);
            guard ok_s else { return false; }
            var acc = s0 as i32;
            guard acc >= 0 && acc <= max_val else { return false; }
            let v0 = (acc << shift) as! i16;
            q_row[0] = v0;
            prev_vec[0] = v0;
            for k in 1..nq {
                let d = sbr_huff_decode(br, src, cb);
                guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                acc += d;
                guard acc >= 0 && acc <= max_val else { return false; }
                let vk = (acc << shift) as! i16;
                q_row[k] = vk;
                prev_vec[k] = vk;
            }
        } else {
            if q_env == 0 && (reset || prev_ch.reset_flag) {
                return false;
            }
            for k in nq {
                let d = sbr_huff_decode(br, src, cb);
                guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                let prev_scaled = (prev_vec[k] as i32) >> shift;
                let cur_val = prev_scaled + d;
                guard cur_val >= 0 && cur_val <= max_val else { return false; }
                let vk = (cur_val << shift) as! i16;
                q_row[k] = vk;
                prev_vec[k] = vk;
            }
        }
    }

    for k in AAC_SBR_MAX_Q {
        last_q[k] = prev_vec[k];
    }
    return true;
}

inline fn sbr_pow2_half(exp2_x2: i32) -> f32 {
    let half = exp2_x2 >> 1;
    let p2 = binary::f32_of_bits(((127 + half) << 23) as! u32);
    return if (exp2_x2 & 1) != 0 { p2 * 1.4142135623730951 } else { p2 };
}

fn sbr_dequant_work(
    work:     AacSbrElemWork&,
    scratch:  const AacSbrScratch&,
    coupling: bool,
) {
    let tbls = work.tbls;
    let n_ch: i64 = if work.is_cpe { 2 } else { 1 };
    let nq = tbls.nq as i64;
    guard nq >= 0 && nq <= AAC_SBR_MAX_Q else { return; }

    if coupling {
        let g0 = work.grid[0];
        let n_env = g0.num_env as i64;
        guard n_env >= 0 && n_env <= AAC_SBR_MAX_ENV else { return; }
        for e in n_env {
            let nb: i64 = if g0.fres[e] != 0 { tbls.nh } else { tbls.nl };
            guard nb >= 0 && nb <= AAC_SBR_MAX_BANDS else { continue; }
            let r0 = e * AAC_SBR_MAX_BANDS;
            let r1 = 5 * AAC_SBR_MAX_BANDS + r0;
            let e_src0 = scratch.e_raw[r0..r0 + AAC_SBR_MAX_BANDS];
            let e_src1 = scratch.e_raw[r1..r1 + AAC_SBR_MAX_BANDS];
            let e_dst0 = work.e_orig[r0..r0 + AAC_SBR_MAX_BANDS];
            let e_dst1 = work.e_orig[r1..r1 + AAC_SBR_MAX_BANDS];
            for k in nb {
                let e_base = sbr_pow2_half((e_src0[k] as i32) + 12);
                let bal_ratio = sbr_pow2_half(24 - (e_src1[k] as i32));
                let e_left = (2.0 * e_base) / (1.0 + bal_ratio);
                e_dst0[k] = e_left;
                e_dst1[k] = e_left * bal_ratio;
            }
        }
        let n_q = g0.num_noise as i64;
        guard n_q >= 0 && n_q <= AAC_SBR_MAX_NOISE_ENV else { return; }
        for q_env in n_q {
            let r0 = q_env * AAC_SBR_MAX_Q;
            let r1 = 2 * AAC_SBR_MAX_Q + r0;
            let q_src0 = scratch.q_raw[r0..r0 + AAC_SBR_MAX_Q];
            let q_src1 = scratch.q_raw[r1..r1 + AAC_SBR_MAX_Q];
            let q_dst0 = work.q_orig[r0..r0 + AAC_SBR_MAX_Q];
            let q_dst1 = work.q_orig[r1..r1 + AAC_SBR_MAX_Q];
            for k in nq {
                let q0 = 6 - (q_src0[k] as i32);
                let q1 = (q_src1[k] as i32) - 12;
                let q_base = binary::f32_of_bits(((127 + q0) << 23) as! u32);
                let bal_ratio = binary::f32_of_bits(((127 - q1) << 23) as! u32);
                let q_left = (2.0 * q_base) / (1.0 + bal_ratio);
                q_dst0[k] = q_left;
                q_dst1[k] = q_left * bal_ratio;
            }
        }
        return;
    }

    for ch in n_ch {
        let gc = work.grid[ch];
        let n_env = gc.num_env as i64;
        guard n_env >= 0 && n_env <= AAC_SBR_MAX_ENV else { continue; }
        for e in n_env {
            let nb: i64 = if gc.fres[e] != 0 { tbls.nh } else { tbls.nl };
            guard nb >= 0 && nb <= AAC_SBR_MAX_BANDS else { continue; }
            let r = (ch * 5 + e) * AAC_SBR_MAX_BANDS;
            let e_src = scratch.e_raw[r..r + AAC_SBR_MAX_BANDS];
            let e_dst = work.e_orig[r..r + AAC_SBR_MAX_BANDS];
            for k in nb {
                e_dst[k] = sbr_pow2_half((e_src[k] as i32) + 12);
            }
        }
        let n_q = gc.num_noise as i64;
        guard n_q >= 0 && n_q <= AAC_SBR_MAX_NOISE_ENV else { continue; }
        for q_env in n_q {
            let r = (ch * 2 + q_env) * AAC_SBR_MAX_Q;
            let q_src = scratch.q_raw[r..r + AAC_SBR_MAX_Q];
            let q_dst = work.q_orig[r..r + AAC_SBR_MAX_Q];
            for k in nq {
                let q0 = 6 - (q_src[k] as i32);
                q_dst[k] = binary::f32_of_bits(((127 + q0) << 23) as! u32);
            }
        }
    }
}

const PS_PI:      f64 = 3.14159265358979323846;
const PS_TWO_PI:  f64 = 6.28318530717958647692;
const PS_HALF_PI: f64 = 1.57079632679489661923;
const PS_MAP_20_TO_34: u8[34] = [
    0, 0, 1, 2, 2, 3, 4, 4, 5, 5, 6, 7, 8, 8, 9, 9, 10,
    11, 12, 13, 14, 14, 15, 15, 16, 16, 17, 17, 18, 18, 18, 18, 19, 19,
];
const PS_NR_PAR_TAB:    u8[6] = [10, 20, 34, 10, 20, 34];
const PS_NR_IPDOPD_TAB: u8[6] = [5, 11, 17, 5, 11, 17];

// Freestanding `sin(x)` without libm (`wasm32`-clean).
inline fn ps_sin_f64(x0: f64) -> f64 {
    var x = x0;
    while x > PS_PI { x -= PS_TWO_PI; }
    while x < -PS_PI { x += PS_TWO_PI; }
    if x > PS_HALF_PI {
        x = PS_PI - x;
    } else if x < -PS_HALF_PI {
        x = -PS_PI - x;
    }
    let x2 = x * x;
    return x * (1.0 - x2 * (1.0 / 6.0 - x2 * (1.0 / 120.0 - x2 * (1.0 / 5040.0 - x2 * (1.0 / 362880.0 - x2 / 39916800.0)))));
}

// Freestanding `cos(x)` without libm (`wasm32`-clean).
inline fn ps_cos_f64(x: f64) -> f64 {
    return ps_sin_f64(x + PS_HALF_PI);
}

// Freestanding `atan2(y, x)` without libm (`wasm32`-clean).
inline fn ps_atan2_f64(y: f64, x: f64) -> f64 {
    if x == 0.0 && y == 0.0 { return 0.0; }
    let ax = if x < 0.0 { -x } else { x };
    let ay = if y < 0.0 { -y } else { y };
    let swap = ay > ax;
    var z = if swap { ax / ay } else { ay / ax };
    var shifted = false;
    if z > 0.2679491924311227 {
        let rt3: f64 = 1.7320508075688772;
        z = (z * rt3 - 1.0) / (rt3 + z);
        shifted = true;
    }
    let z2 = z * z;
    var a = z * (1.0 - z2 * (1.0 / 3.0 - z2 * (1.0 / 5.0 - z2 * (1.0 / 7.0 - z2 * (1.0 / 9.0 - z2 / 11.0)))));
    if shifted { a += 0.5235987755982989; }
    if swap { a = PS_HALF_PI - a; }
    if x < 0.0 { a = PS_PI - a; }
    if y < 0.0 { a = -a; }
    return a;
}

// Decodes one Parametric Stereo Huffman delta symbol from `PS_HUFF_LUT` (bias `32`), or `AAC_HUFF_DELTA_INVALID`.
inline fn ps_huff_decode(br: BitReader&, src: const u8[:], cb_idx: i64) -> i32 {
    guard cb_idx >= 0 && cb_idx < 10 else { return AAC_HUFF_DELTA_INVALID; }
    let raw = aac_huff_decode_slow(br, src, PS_HUFF_LUT[..], PS_HUFF_ROOT[cb_idx]);
    guard raw != AAC_HUFF_INVALID else { return AAC_HUFF_DELTA_INVALID; }
    return (raw as! i32) - 32;
}

// Truncating (C-style) integer average of two PS parameter indices.
inline fn ps_avg_trunc(a: i8, b: i8) -> i8 {
    let s: i32 = (a as i32) + b;
    let q: i32 = if s < 0 { -((-s) / 2) } else { s / 2 };
    return q as! i8;
}

// Upsamples raw PS parameters (`10/20/34` IID/ICC or `5/11/17` IPD/OPD) into `n_out` active bands
// (`20/34` or `11/17`) following the ISO/IEC 14496-3 Table 8.48 band maps.
fn ps_map_band_values(
    raw:     const i8[:],
    nr_in:   i64,
    use34:   bool,
    dst:     i8[:],
    n_out:   i64,
    avg_mid: bool,
) {
    guard nr_in >= 1 && raw.len >= nr_in && n_out >= 0 && dst.len >= n_out else { return; }
    let hi = nr_in - 1;
    let full = nr_in == 34 || nr_in == 17;
    let mid = nr_in == 20 || nr_in == 11;
    for b in n_out {
        var idx: i64 = b;
        if full {
            idx = b;
        } else if mid {
            idx = if use34 { PS_MAP_20_TO_34[b] } else { b };
        } else {
            idx = if use34 { (PS_MAP_20_TO_34[b] as i64) >> 1 } else { b >> 1 };
        }
        if nr_in == 5 && idx >= 5 {
            dst[b] = 0;
        } else {
            dst[b] = raw[min(idx, hi)];
        }
    }
    if avg_mid && mid && use34 && n_out >= 5 && hi >= 3 {
        dst[1] = ps_avg_trunc(raw[0], raw[1]);
        dst[4] = ps_avg_trunc(raw[2], raw[3]);
    }
}

// Parses `ps_data()` (ISO/IEC 14496-3 Table 8.30) into staged `work` without mutating persistent `ps`.
fn ps_parse_data(
    ps:         const AacPsState&,
    work:       AacPsWork&,
    br:         BitReader&,
    src:        const u8[:],
    bit_budget: i64,
    num_slots:  i64,
) -> bool {
    let start_rem = br.bits_remaining(src);
    guard bit_budget >= 4 && start_rem >= bit_budget else { return false; }

    let hdr_flag, ok_hf = br.read_u32(src, 1);
    guard ok_hf else { return false; }
    if hdr_flag != 0 {
        work.has_header = true;
        let ei, ok_ei = br.read_u32(src, 1);
        guard ok_ei else { return false; }
        work.enable_iid = ei != 0;
        if work.enable_iid {
            let im, ok_im = br.read_u32(src, 3);
            guard ok_im && im <= 5 else { return false; }
            work.iid_mode = im as! u8;
        } else {
            work.iid_mode = 0;
        }
        let ec, ok_ec = br.read_u32(src, 1);
        guard ok_ec else { return false; }
        work.enable_icc = ec != 0;
        if work.enable_icc {
            let cm, ok_cm = br.read_u32(src, 3);
            guard ok_cm && cm <= 5 else { return false; }
            work.icc_mode = cm as! u8;
        } else {
            work.icc_mode = 0;
        }
        let ex, ok_ex = br.read_u32(src, 1);
        guard ok_ex else { return false; }
        work.enable_ext = ex != 0;
        work.enable_ipdopd = ps.enable_ipdopd;
    } else {
        work.has_header = ps.has_header;
        work.enable_iid = ps.enable_iid;
        work.iid_mode = ps.iid_mode;
        work.enable_icc = ps.enable_icc;
        work.icc_mode = ps.icc_mode;
        work.enable_ext = ps.enable_ext;
        work.enable_ipdopd = ps.enable_ipdopd;
    }

    let im_idx = work.iid_mode as i64;
    let cm_idx = work.icc_mode as i64;
    guard im_idx >= 0 && im_idx < 6 && cm_idx >= 0 && cm_idx < 6 else { return false; }
    work.iid_quant = im_idx >= 3;
    work.nr_iid = if work.enable_iid { PS_NR_PAR_TAB[im_idx] } else { 0 };
    work.nr_icc = if work.enable_icc { PS_NR_PAR_TAB[cm_idx] } else { 0 };
    work.use34 = (work.enable_iid && (im_idx == 2 || im_idx == 5)) ||
                 (work.enable_icc && (cm_idx == 2 || cm_idx == 5));
    work.nr_ipdopd = if work.enable_iid { PS_NR_IPDOPD_TAB[im_idx] } else { 0 };
    let n_par: i64 = if work.use34 { 34 } else { 20 };
    let n_ipd: i64 = if work.use34 { 17 } else { 11 };

    let fclass, ok_fc = br.read_u32(src, 1);
    let nidx, ok_ni = br.read_u32(src, 2);
    guard ok_fc && ok_ni else { return false; }
    var raw_num_env: i64 = 0;
    work.border_pos[0] = 0;
    if fclass == 0 {
        raw_num_env = if nidx == 0 { 0 } else if nidx == 1 { 1 } else if nidx == 2 { 2 } else { 4 };
        guard raw_num_env >= 0 && raw_num_env <= 4 else { return false; }
        for e in raw_num_env {
            work.border_pos[e + 1] = ((num_slots * (e + 1)) / raw_num_env) as! u8;
        }
    } else {
        raw_num_env = (nidx as i64) + 1;
        guard raw_num_env >= 1 && raw_num_env <= 4 else { return false; }
        for e in raw_num_env {
            let bp, ok_bp = br.read_u32(src, 5);
            guard ok_bp else { return false; }
            let bp_i: i64 = bp;
            guard bp_i > work.border_pos[e] && bp_i <= 31 else { return false; }
            work.border_pos[e + 1] = bp_i as! u8;
        }
    }
    let n_env_lim = raw_num_env;

    for b in 34 {
        work.last_iid[b] = if ps.has_header { ps.iid_prev[b] } else { 0 };
        work.last_icc[b] = if ps.has_header { ps.icc_prev[b] } else { 0 };
    }
    for b in 17 {
        work.last_ipd[b] = if ps.has_header { ps.ipd_prev[b] } else { 0 };
        work.last_opd[b] = if ps.has_header { ps.opd_prev[b] } else { 0 };
    }

    var raw_row: i8[34] = [0; 34];
    if work.enable_iid {
        let iid_max: i32 = if work.iid_quant { 15 } else { 7 };
        let cb_base: i64 = if work.iid_quant { 2 } else { 0 };
        let nr_iid = work.nr_iid as i64;
        guard nr_iid >= 0 && nr_iid <= AAC_PS_MAX_BANDS else { return false; }
        for e in n_env_lim {
            let dt, ok_dt = br.read_u32(src, 1);
            guard ok_dt else { return false; }
            let cb = cb_base + dt;
            var prev: i32 = 0;
            for b in nr_iid {
                let d = ps_huff_decode(br, src, cb);
                guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                let base_v: i32 = if dt != 0 { work.last_iid[b] } else { prev };
                let v = clamp(base_v + d, -iid_max, iid_max);
                prev = v;
                raw_row[b] = v as! i8;
                work.last_iid[b] = v as! i8;
            }
            let dst_off = e * AAC_PS_MAX_BANDS;
            ps_map_band_values(
                raw_row[..], nr_iid, work.use34,
                work.iid[dst_off..dst_off + AAC_PS_MAX_BANDS], n_par, true,
            );
        }
    } else {
        for e in n_env_lim {
            let dst_off = e * AAC_PS_MAX_BANDS;
            let row = work.iid[dst_off..dst_off + AAC_PS_MAX_BANDS];
            for b in AAC_PS_MAX_BANDS { row[b] = 0; }
        }
    }

    if work.enable_icc {
        let nr_icc = work.nr_icc as i64;
        guard nr_icc >= 0 && nr_icc <= AAC_PS_MAX_BANDS else { return false; }
        for e in n_env_lim {
            let dt, ok_dt = br.read_u32(src, 1);
            guard ok_dt else { return false; }
            let cb = 4 + (dt as i64);
            var prev: i32 = 0;
            for b in nr_icc {
                let d = ps_huff_decode(br, src, cb);
                guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                let base_v: i32 = if dt != 0 { work.last_icc[b] } else { prev };
                let v = clamp(base_v + d, 0, 7);
                prev = v;
                raw_row[b] = v as! i8;
                work.last_icc[b] = v as! i8;
            }
            let dst_off = e * AAC_PS_MAX_BANDS;
            ps_map_band_values(
                raw_row[..], nr_icc, work.use34,
                work.icc[dst_off..dst_off + AAC_PS_MAX_BANDS], n_par, true,
            );
        }
    } else {
        for e in n_env_lim {
            let dst_off = e * AAC_PS_MAX_BANDS;
            let row = work.icc[dst_off..dst_off + AAC_PS_MAX_BANDS];
            for b in AAC_PS_MAX_BANDS { row[b] = 0; }
        }
    }

    if work.enable_ext {
        let cnt0, ok_c = br.read_u32(src, 4);
        guard ok_c else { return false; }
        var cnt: i64 = cnt0;
        if cnt0 == 15 {
            let esc, ok_e = br.read_u32(src, 8);
            guard ok_e else { return false; }
            cnt += esc;
        }
        var ext_bits: i64 = cnt * 8;
        guard (start_rem - br.bits_remaining(src)) + ext_bits <= bit_budget else { return false; }
        let nr_ipd = work.nr_ipdopd as i64;
        guard nr_ipd >= 0 && nr_ipd <= AAC_PS_MAX_IPDOPD else { return false; }
        while ext_bits > 7 {
            let ex_id, ok_ei = br.read_u32(src, 2);
            guard ok_ei else { return false; }
            ext_bits -= 2;
            if ex_id == 0 {
                let ipd_f, ok_if = br.read_u32(src, 1);
                guard ok_if else { return false; }
                ext_bits -= 1;
                work.enable_ipdopd = ipd_f != 0;
                if work.enable_ipdopd {
                    for e in n_env_lim {
                        let e_off = e * AAC_PS_MAX_IPDOPD;
                        let r0 = br.bits_remaining(src);
                        let dt_i, ok_di = br.read_u32(src, 1);
                        guard ok_di else { return false; }
                        var prev_i: i32 = 0;
                        for b in nr_ipd {
                            let d = ps_huff_decode(br, src, 6 + (dt_i as i64));
                            guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                            let base_v: i32 = if dt_i != 0 { work.last_ipd[b] } else { prev_i };
                            let v = (base_v + d) & 7;
                            prev_i = v;
                            raw_row[b] = v as! i8;
                            work.last_ipd[b] = v as! i8;
                        }
                        if nr_ipd > 0 {
                            ps_map_band_values(
                                raw_row[..], nr_ipd, work.use34,
                                work.ipd[e_off..e_off + AAC_PS_MAX_IPDOPD], n_ipd, false,
                            );
                        } else {
                            let row = work.ipd[e_off..e_off + AAC_PS_MAX_IPDOPD];
                            for b in AAC_PS_MAX_IPDOPD { row[b] = 0; }
                        }
                        let dt_o, ok_do = br.read_u32(src, 1);
                        guard ok_do else { return false; }
                        var prev_o: i32 = 0;
                        for b in nr_ipd {
                            let d = ps_huff_decode(br, src, 8 + (dt_o as i64));
                            guard d != AAC_HUFF_DELTA_INVALID else { return false; }
                            let base_v: i32 = if dt_o != 0 { work.last_opd[b] } else { prev_o };
                            let v = (base_v + d) & 7;
                            prev_o = v;
                            raw_row[b] = v as! i8;
                            work.last_opd[b] = v as! i8;
                        }
                        if nr_ipd > 0 {
                            ps_map_band_values(
                                raw_row[..], nr_ipd, work.use34,
                                work.opd[e_off..e_off + AAC_PS_MAX_IPDOPD], n_ipd, false,
                            );
                        } else {
                            let row = work.opd[e_off..e_off + AAC_PS_MAX_IPDOPD];
                            for b in AAC_PS_MAX_IPDOPD { row[b] = 0; }
                        }
                        let spent = r0 - br.bits_remaining(src);
                        guard spent >= 0 && spent <= ext_bits else { return false; }
                        ext_bits -= spent;
                    }
                }
                guard ext_bits >= 1 else { return false; }
                let _, ok_rp = br.read_u32(src, 1);
                guard ok_rp else { return false; }
                ext_bits -= 1;
            } else {
                break;
            }
        }
        for _ in ext_bits {
            let _, ok_sk = br.read_u32(src, 1);
            guard ok_sk else { return false; }
        }
    }
    if work.enable_ipdopd && !work.enable_ext && n_env_lim > 0 {
        let nr_ipd = work.nr_ipdopd as i64;
        guard nr_ipd >= 0 && nr_ipd <= AAC_PS_MAX_IPDOPD else { return false; }
        for e in n_env_lim {
            let e_off = e * AAC_PS_MAX_IPDOPD;
            if nr_ipd > 0 {
                ps_map_band_values(
                    work.last_ipd[..], nr_ipd, work.use34,
                    work.ipd[e_off..e_off + AAC_PS_MAX_IPDOPD], n_ipd, false,
                );
                ps_map_band_values(
                    work.last_opd[..], nr_ipd, work.use34,
                    work.opd[e_off..e_off + AAC_PS_MAX_IPDOPD], n_ipd, false,
                );
            } else {
                let ipd_row = work.ipd[e_off..e_off + AAC_PS_MAX_IPDOPD];
                let opd_row = work.opd[e_off..e_off + AAC_PS_MAX_IPDOPD];
                for b in AAC_PS_MAX_IPDOPD {
                    ipd_row[b] = 0;
                    opd_row[b] = 0;
                }
            }
        }
    }

    if raw_num_env == 0 {
        work.num_env = 1;
        work.border_pos[0] = 0;
        work.border_pos[1] = num_slots as! u8;
        if work.enable_iid {
            ps_map_band_values(
                work.last_iid[..], work.nr_iid, work.use34,
                work.iid[..AAC_PS_MAX_BANDS], n_par, true,
            );
        } else {
            for b in AAC_PS_MAX_BANDS { work.iid[b] = 0; }
        }
        if work.enable_icc {
            ps_map_band_values(
                work.last_icc[..], work.nr_icc, work.use34,
                work.icc[..AAC_PS_MAX_BANDS], n_par, true,
            );
        } else {
            for b in AAC_PS_MAX_BANDS { work.icc[b] = 0; }
        }
        let nr_ipd = work.nr_ipdopd as i64;
        if work.enable_ipdopd && nr_ipd > 0 {
            ps_map_band_values(
                work.last_ipd[..], nr_ipd, work.use34,
                work.ipd[..AAC_PS_MAX_IPDOPD], n_ipd, false,
            );
            ps_map_band_values(
                work.last_opd[..], nr_ipd, work.use34,
                work.opd[..AAC_PS_MAX_IPDOPD], n_ipd, false,
            );
        } else {
            for b in AAC_PS_MAX_IPDOPD {
                work.ipd[b] = 0;
                work.opd[b] = 0;
            }
        }
    } else {
        work.num_env = raw_num_env as! u8;
    }

    guard (start_rem - br.bits_remaining(src)) <= bit_budget else { return false; }
    work.seen = true;
    return true;
}

// Parses or skips SBR extension blocks (`sbr_extension_data()`), decoding PS when `!is_cpe && allow_ps`.
fn sbr_parse_extended_data(
    br:        BitReader&,
    src:       const u8[:],
    allow_ps:  bool,
    ps:        const AacPsState&,
    ps_work:   AacPsWork&,
    num_slots: i64,
) -> bool {
    let ext_flag, ok_ef = br.read_u32(src, 1);
    guard ok_ef else { return false; }
    if ext_flag == 0 {
        return true;
    }
    let cnt0, ok_c = br.read_u32(src, 4);
    guard ok_c else { return false; }
    var cnt: i64 = cnt0;
    if cnt0 == 15 {
        let esc, ok_e = br.read_u32(src, 8);
        guard ok_e else { return false; }
        cnt += esc;
    }
    var rem_bits: i64 = cnt * 8;
    guard br.bits_remaining(src) >= rem_bits else { return false; }
    if rem_bits >= 2 {
        let ext_id, ok_id = br.read_u32(src, 2);
        guard ok_id else { return false; }
        rem_bits -= 2;
        if ext_id == AAC_PS_EXT_ID && allow_ps {
            let b_before = br.bits_remaining(src);
            guard ps_parse_data(ps, ps_work, br, src, rem_bits, num_slots) else { return false; }
            let used = b_before - br.bits_remaining(src);
            guard used >= 0 && used <= rem_bits else { return false; }
            rem_bits -= used;
        }
    }
    for _ in rem_bits {
        let _, ok_b = br.read_u32(src, 1);
        guard ok_b else { return false; }
    }
    return true;
}

// Parses one staged SBR element payload from `scratch.stage_buf[buf_off..buf_off + cnt]` into `scratch.work[slot]`.
// Validates CRC-10 (`EXT_SBR_DATA_CRC`), header/tables, grids, envelopes, and noise before frame commit.
fn sbr_parse_staged_work(
    elem:            const AacSbrElemState&,
    ch_arr:          const AacSbrChanState[:],
    ps:              const AacPsState&,
    ps_work:         AacPsWork&,
    work:            AacSbrElemWork&,
    scratch:         AacSbrScratch&,
    slot:            i64,
    elem_idx:        i64,
    buf_off:         i64,
    cnt:             i64,
    sbr_fs:          u32,
    num_slots:       i64,
    ignore_prev_hdr: bool,
    allow_ps:        bool,
) -> CodecError {
    let buf_end = buf_off + cnt;
    guard slot >= 0 && slot < AAC_SBR_MAX_ELEM else { return CodecError.CorruptedBitstream; }
    guard buf_off >= 0 && buf_end > buf_off && buf_end <= 2048 else { return CodecError.CorruptedBitstream; }
    if slot == 0 {
        ps_work.seen = false;
    }
    let payload = scratch.stage_buf[buf_off..buf_end];
    var br = BitReader {};
    let ext_type, ok_et = br.read_u32(payload, 4);
    guard ok_et else { return CodecError.CorruptedBitstream; }

    if ext_type == 0xE {
        guard cnt >= 2 else { return CodecError.CorruptedBitstream; }
        let crc_bs, ok_crc = br.read_u32(payload, 10);
        guard ok_crc else { return CodecError.CorruptedBitstream; }
        let crc_calc = sbr_crc10(payload, 14, cnt * 8 - 14);
        guard (crc_bs as u16) == crc_calc else { return CodecError.ChecksumMismatch; }
    } else if ext_type != 0xD {
        return CodecError.CorruptedBitstream;
    }

    let hdr_flag, ok_hf = br.read_u32(payload, 1);
    guard ok_hf else { return CodecError.CorruptedBitstream; }

    work.used = true;
    work.is_cpe = scratch.stage_cpe[slot];
    work.ch_base = scratch.stage_ch[slot];
    work.elem_idx = elem_idx as! u8;

    var hdr_reset = false;
    if hdr_flag != 0 {
        let new_hdr, ok_h = sbr_parse_header(br, payload);
        guard ok_h else { return CodecError.CorruptedBitstream; }
        work.hdr = new_hdr;
        work.has_new_hdr = true;
        if ignore_prev_hdr || !elem.has_hdr || sbr_hdr_freq_changed(elem.hdr, new_hdr) {
            hdr_reset = true;
            let t_err = sbr_derive_tables(new_hdr, sbr_fs, scratch, work.tbls);
            if !t_err.ok() { return t_err; }
        } else {
            work.tbls = elem.tbls;
        }
    } else {
        guard !ignore_prev_hdr && elem.has_hdr else { return CodecError.CorruptedBitstream; }
        work.has_new_hdr = false;
        work.hdr = elem.hdr;
        work.tbls = elem.tbls;
    }

    let bs_extra, ok_ex = br.read_u32(payload, 1);
    guard ok_ex else { return CodecError.CorruptedBitstream; }
    if bs_extra != 0 {
        let _, ok_r = br.read_u32(payload, 4);
        guard ok_r else { return CodecError.CorruptedBitstream; }
    }

    var coupling = false;
    let n_ch: i64 = if work.is_cpe { 2 } else { 1 };
    let ch_base = work.ch_base as i64;
    guard ch_base >= 0 && ch_base + n_ch <= AAC_MAX_CHANNELS && ch_base + n_ch <= ch_arr.len else {
        return CodecError.UnsupportedChannelLayout;
    }

    if work.is_cpe {
        let c_bit, ok_cp = br.read_u32(payload, 1);
        guard ok_cp else { return CodecError.CorruptedBitstream; }
        coupling = c_bit != 0;
        if bs_extra != 0 {
            let _, ok_ex2 = br.read_u32(payload, 4);
            guard ok_ex2 else { return CodecError.CorruptedBitstream; }
        }
        guard sbr_parse_grid(br, payload, work.hdr, num_slots, work.grid[0]) else {
            return CodecError.CorruptedBitstream;
        }
        if coupling {
            work.grid[1] = work.grid[0];
        } else {
            guard sbr_parse_grid(br, payload, work.hdr, num_slots, work.grid[1]) else {
                return CodecError.CorruptedBitstream;
            }
        }
    } else {
        guard sbr_parse_grid(br, payload, work.hdr, num_slots, work.grid[0]) else {
            return CodecError.CorruptedBitstream;
        }
    }

    for ch in n_ch {
        let d_off_e = ch * AAC_SBR_MAX_ENV;
        let d_off_q = ch * AAC_SBR_MAX_NOISE_ENV;
        guard sbr_parse_dtdf(
            br, payload, work.grid[ch],
            scratch.de[d_off_e..d_off_e + AAC_SBR_MAX_ENV],
            scratch.dq[d_off_q..d_off_q + AAC_SBR_MAX_NOISE_ENV],
        ) else {
            return CodecError.CorruptedBitstream;
        }
    }

    let nq = work.tbls.nq as i64;
    guard nq >= 0 && nq <= AAC_SBR_MAX_Q else { return CodecError.CorruptedBitstream; }
    let invf_ch: i64 = if work.is_cpe && !coupling { 2 } else { 1 };
    for ch in invf_ch {
        let row = work.invf[ch * AAC_SBR_MAX_Q..ch * AAC_SBR_MAX_Q + AAC_SBR_MAX_Q];
        for q in nq {
            let inv, ok_iv = br.read_u32(payload, 2);
            guard ok_iv else { return CodecError.CorruptedBitstream; }
            row[q] = inv as! u8;
        }
    }
    if work.is_cpe && coupling {
        let r0 = work.invf[0..AAC_SBR_MAX_Q];
        let r1 = work.invf[AAC_SBR_MAX_Q..2 * AAC_SBR_MAX_Q];
        for q in nq {
            r1[q] = r0[q];
        }
    }

    let n_steps = n_ch * 2;
    for s in n_steps {
        let ch: i64 = if coupling { s >> 1 } else { if s >= n_ch { s - n_ch } else { s } };
        let ch_idx = ch_base + ch;
        guard ch >= 0 && ch < n_ch && ch_idx >= 0 && ch_idx < ch_arr.len else {
            return CodecError.CorruptedBitstream;
        }
        let is_noise = if coupling { (s & 1) != 0 } else { s >= n_ch };
        let is_bal = work.is_cpe && coupling && ch == 1;
        if !is_noise {
            let e_off = ch * 5 * AAC_SBR_MAX_BANDS;
            let l_off = ch * AAC_SBR_MAX_BANDS;
            let d_off = ch * AAC_SBR_MAX_ENV;
            guard sbr_decode_env_chan(
                br, payload, work.grid[ch], work.tbls,
                scratch.de[d_off..d_off + AAC_SBR_MAX_ENV],
                is_bal, hdr_reset, ch_arr[ch_idx],
                scratch.e_raw[e_off..e_off + 5 * AAC_SBR_MAX_BANDS],
                work.last_e[l_off..l_off + AAC_SBR_MAX_BANDS],
                work.last_fres[ch],
            ) else {
                return CodecError.CorruptedBitstream;
            }
        } else {
            let q_off = ch * 2 * AAC_SBR_MAX_Q;
            let l_off = ch * AAC_SBR_MAX_Q;
            let d_off = ch * AAC_SBR_MAX_NOISE_ENV;
            guard sbr_decode_noise_chan(
                br, payload, work.grid[ch], work.tbls,
                scratch.dq[d_off..d_off + AAC_SBR_MAX_NOISE_ENV],
                is_bal, hdr_reset, ch_arr[ch_idx],
                scratch.q_raw[q_off..q_off + 2 * AAC_SBR_MAX_Q],
                work.last_q[l_off..l_off + AAC_SBR_MAX_Q],
            ) else {
                return CodecError.CorruptedBitstream;
            }
        }
    }

    let nh = work.tbls.nh as i64;
    guard nh >= 0 && nh <= AAC_SBR_MAX_BANDS else { return CodecError.CorruptedBitstream; }
    for ch in n_ch {
        let s_off = ch * AAC_SBR_MAX_BANDS;
        let sins_ch = work.sins[s_off..s_off + AAC_SBR_MAX_BANDS];
        let add_h, ok_ah = br.read_u32(payload, 1);
        guard ok_ah else { return CodecError.CorruptedBitstream; }
        for k in nh {
            if add_h != 0 {
                let bit, ok_b = br.read_u32(payload, 1);
                guard ok_b else { return CodecError.CorruptedBitstream; }
                sins_ch[k] = bit as! u8;
            } else {
                sins_ch[k] = 0;
            }
        }
    }

    guard sbr_parse_extended_data(
        br, payload, allow_ps && !work.is_cpe && work.ch_base == 0, ps, ps_work, num_slots,
    ) else {
        return CodecError.CorruptedBitstream;
    }
    sbr_dequant_work(work, scratch, coupling);
    return CodecError.None;
}

// Parses one staged SBR element payload from `scratch.stage_buf[buf_off..buf_off + cnt]` into `sbr.work[slot]`.
// Validates CRC-10 (`EXT_SBR_DATA_CRC`), header/tables, grids, envelopes, noise, and PS before frame commit.
fn sbr_parse_staged_element(
    sbr:             AacSbrState&,
    slot:            i64,
    buf_off:         i64,
    cnt:             i64,
    sbr_fs:          u32,
    num_slots:       i64,
    ignore_prev_hdr: bool,
    allow_ps:        bool,
) -> CodecError {
    guard slot >= 0 && slot < AAC_SBR_MAX_ELEM else { return CodecError.CorruptedBitstream; }
    guard buf_off >= 0 && cnt >= 1 && buf_off + cnt <= 2048 else { return CodecError.CorruptedBitstream; }
    let elem_idx = sbr.scratch.stage_elem[slot] as i64;
    guard elem_idx >= 0 && elem_idx < AAC_SBR_MAX_ELEM else { return CodecError.CorruptedBitstream; }
    return sbr_parse_staged_work(
        sbr.elem[elem_idx], sbr.ch[..], sbr.ps, sbr.ps.work, sbr.work[slot], sbr.scratch,
        slot, elem_idx, buf_off, cnt, sbr_fs, num_slots, ignore_prev_hdr, allow_ps,
    );
}

// Executes 32-band complex QMF analysis on `core_pcm[0..num_slots*32-1]` (`num_slots == 30` or `32`).
// Restores `ch.x_low_tail` into slots `0..7`, writes new slots at `8..7+num_slots`, and saves tail `num_slots..num_slots+7`.
checkfree fn sbr_qmf_analysis(ch: AacSbrChanState&, scratch: AacSbrScratch&, core_pcm: const f32[:], num_slots: i64) {
    let core_len = num_slots * 32;
    guard (num_slots == 30 || num_slots == 32) && core_pcm.len >= core_len else { return; }
    let x_head_re = scratch.x_low_re[0..256];
    let x_head_im = scratch.x_low_im[0..256];
    x_head_re.copy_from(ch.x_low_tail_re[..]);
    x_head_im.copy_from(ch.x_low_tail_im[..]);

    var xh = ch.x_head & 15;
    var u:     f32[64] = [0.0; 64];
    var d_re:  f32[16] = [0.0; 16];
    var d_im:  f32[16] = [0.0; 16];
    var s_re:  f32[16] = [0.0; 16];
    var s_im:  f32[16] = [0.0; 16];
    var zd_re: f32[16] = [0.0; 16];
    var zd_im: f32[16] = [0.0; 16];
    var zs_re: f32[16] = [0.0; 16];
    var zs_im: f32[16] = [0.0; 16];

    for slot in num_slots {
        xh = (xh - 1) & 15;
        let pcm_off = slot * 32;
        let h0 = xh * 32;
        let x_dst = ch.x_ana[h0..h0 + 32];
        for j in 32 {
            x_dst[31 - j] = core_pcm[pcm_off + j] * AAC_SBR_ANA_SCALE;
        }

        let h1 = ((xh + 1) & 15) * 32;
        let h2 = ((xh + 2) & 15) * 32;
        let h3 = ((xh + 3) & 15) * 32;
        let h4 = ((xh + 4) & 15) * 32;
        let h5 = ((xh + 5) & 15) * 32;
        let h6 = ((xh + 6) & 15) * 32;
        let h7 = ((xh + 7) & 15) * 32;
        let h8 = ((xh + 8) & 15) * 32;
        let h9 = ((xh + 9) & 15) * 32;
        let b0 = ch.x_ana[h0..h0 + 32];
        let b1 = ch.x_ana[h1..h1 + 32];
        let b2 = ch.x_ana[h2..h2 + 32];
        let b3 = ch.x_ana[h3..h3 + 32];
        let b4 = ch.x_ana[h4..h4 + 32];
        let b5 = ch.x_ana[h5..h5 + 32];
        let b6 = ch.x_ana[h6..h6 + 32];
        let b7 = ch.x_ana[h7..h7 + 32];
        let b8 = ch.x_ana[h8..h8 + 32];
        let b9 = ch.x_ana[h9..h9 + 32];
        guard b0.len == 32 && b1.len == 32 && b2.len == 32 && b3.len == 32 && b4.len == 32 &&
              b5.len == 32 && b6.len == 32 && b7.len == 32 && b8.len == 32 && b9.len == 32 else { break; }

        u[63] = -(
            b0[0] * SBR_QMF_C[0] +
            b2[0] * SBR_QMF_C[128] +
            b4[0] * SBR_QMF_C[256] +
            b6[0] * SBR_QMF_C[384] +
            b8[0] * SBR_QMF_C[512]
        );
        u[31] =
            b1[0] * SBR_QMF_C[64] +
            b3[0] * SBR_QMF_C[192] +
            b5[0] * SBR_QMF_C[320] +
            b7[0] * SBR_QMF_C[448] +
            b9[0] * SBR_QMF_C[576];
        for n in 1..32 {
            let n2 = n * 2;
            u[n - 1] =
                b0[n] * SBR_QMF_C[n2] +
                b2[n] * SBR_QMF_C[128 + n2] +
                b4[n] * SBR_QMF_C[256 + n2] +
                b6[n] * SBR_QMF_C[384 + n2] +
                b8[n] * SBR_QMF_C[512 + n2];
            u[31 + n] =
                b1[n] * SBR_QMF_C[64 + n2] +
                b3[n] * SBR_QMF_C[192 + n2] +
                b5[n] * SBR_QMF_C[320 + n2] +
                b7[n] * SBR_QMF_C[448 + n2] +
                b9[n] * SBR_QMF_C[576 + n2];
        }

        for m in 16 {
            let m2 = m * 2;
            let pr = SBR_QMF_DCT4_PRE_RE[m2];
            let pi = SBR_QMF_DCT4_PRE_IM[m2];
            let u0 = u[m2];
            let u1 = u[63 - m2];
            let u2 = u[31 - m2];
            let u3 = u[32 + m2];
            let dm0 = u0 - u1;
            let dm1 = u2 - u3;
            let sm0 = u0 + u1;
            let sm1 = u2 + u3;
            d_re[m] = dm0 * pr + dm1 * pi;
            d_im[m] = dm0 * pi - dm1 * pr;
            s_re[m] = sm0 * pr - sm1 * pi;
            s_im[m] = sm0 * pi + sm1 * pr;
        }
        sbr_ifft16(d_re[..], d_im[..], zd_re[..], zd_im[..]);
        sbr_ifft16(s_re[..], s_im[..], zs_re[..], zs_im[..]);

        let dst = (8 + slot) * 32;
        let dst_end = dst + 32;
        guard dst >= 0 && dst_end >= dst && dst_end <= 1280 else { break; }
        let out_re = scratch.x_low_re[dst..dst_end];
        let out_im = scratch.x_low_im[dst..dst_end];
        guard out_re.len == 32 && out_im.len == 32 else { break; }
        for n in 16 {
            let qr = SBR_QMF_ANA_DCT4_POST_RE[n];
            let qi = SBR_QMF_ANA_DCT4_POST_IM[n];
            let dr = zd_re[n];
            let di = zd_im[n];
            let vd_re = dr * qr - di * qi;
            let vd_im = dr * qi + di * qr;

            let sr = zs_re[n];
            let si = zs_im[n];
            let vs_re = sr * qr - si * qi;
            let vs_im = sr * qi + si * qr;

            out_re[2 * n] = vd_re;
            out_re[31 - 2 * n] = vd_im;
            out_im[2 * n] = vs_im;
            out_im[31 - 2 * n] = vs_re;
        }
    }
    ch.x_head = xh;

    let tail_end = core_len + 256;
    guard core_len >= 0 && tail_end <= 1280 else { return; }
    ch.x_low_tail_re.copy_from(scratch.x_low_re[core_len..tail_end]);
    ch.x_low_tail_im.copy_from(scratch.x_low_im[core_len..tail_end]);
}

// Checkfree 32-point IFFT (`exp(+i * 2*pi * k * m / 32)`) using contiguous slices for BCE and SSE2.
checkfree inline fn sbr_ifft32_cf(
    in_re:  const f32[:],
    in_im:  const f32[:],
    out_re: f32[:],
    out_im: f32[:],
) {
    guard in_re.len >= 32 && in_im.len >= 32 && out_re.len >= 32 && out_im.len >= 32 else { return; }

    for grp in 8 {
        let r0: i64 = AAC_BITREV3[grp];
        let b0 = grp * 4;
        let b1 = b0 + 4;
        guard r0 >= 0 && r0 < 8 && b0 >= 0 && b1 >= b0 && b1 <= 32 else { break; }
        let o_re = out_re[b0..b1];
        let o_im = out_im[b0..b1];
        guard o_re.len == 4 && o_im.len == 4 else { break; }
        let x0r = in_re[r0];      let x0i = in_im[r0];
        let x1r = in_re[r0 + 16]; let x1i = in_im[r0 + 16];
        let x2r = in_re[r0 + 8];  let x2i = in_im[r0 + 8];
        let x3r = in_re[r0 + 24]; let x3i = in_im[r0 + 24];
        let a0r = x0r + x1r; let a0i = x0i + x1i;
        let a1r = x0r - x1r; let a1i = x0i - x1i;
        let a2r = x2r + x3r; let a2i = x2i + x3i;
        let a3r = x2r - x3r; let a3i = x2i - x3i;
        o_re[0] = a0r + a2r; o_im[0] = a0i + a2i;
        o_re[2] = a0r - a2r; o_im[2] = a0i - a2i;
        o_re[1] = a1r - a3i; o_im[1] = a1i + a3r;
        o_re[3] = a1r + a3i; o_im[3] = a1i - a3r;
    }

    for blk in 2 {
        let b16 = blk * 16;
        guard b16 >= 0 && b16 <= 16 else { break; }
        let r0 = out_re[b16..b16 + 4];
        let r1 = out_re[b16 + 4..b16 + 8];
        let r2 = out_re[b16 + 8..b16 + 12];
        let r3 = out_re[b16 + 12..b16 + 16];
        let m0 = out_im[b16..b16 + 4];
        let m1 = out_im[b16 + 4..b16 + 8];
        let m2 = out_im[b16 + 8..b16 + 12];
        let m3 = out_im[b16 + 12..b16 + 16];
        guard r0.len == 4 && r1.len == 4 && r2.len == 4 && r3.len == 4 &&
              m0.len == 4 && m1.len == 4 && m2.len == 4 && m3.len == 4 else { break; }
        for k in 4 {
            let w1r = AAC_R4_TW_2048[k];       let w1i = AAC_R4_TW_2048[128 + k];
            let w2r = AAC_R4_TW_2048[256 + k]; let w2i = AAC_R4_TW_2048[384 + k];
            let w3r = AAC_R4_TW_2048[512 + k]; let w3i = AAC_R4_TW_2048[640 + k];
            let u0r = r0[k]; let u0i = m0[k];
            let v1r = r1[k]; let v1i = m1[k];
            let v2r = r2[k]; let v2i = m2[k];
            let v3r = r3[k]; let v3i = m3[k];
            let t2r = w2r * v1r - w2i * v1i; let t2i = w2r * v1i + w2i * v1r;
            let t1r = w1r * v2r - w1i * v2i; let t1i = w1r * v2i + w1i * v2r;
            let t3r = w3r * v3r - w3i * v3i; let t3i = w3r * v3i + w3i * v3r;
            let c0r = u0r + t2r; let c0i = u0i + t2i;
            let c1r = u0r - t2r; let c1i = u0i - t2i;
            let c2r = t1r + t3r; let c2i = t1i + t3i;
            let c3r = t1r - t3r; let c3i = t1i - t3i;
            r0[k] = c0r + c2r; m0[k] = c0i + c2i;
            r2[k] = c0r - c2r; m2[k] = c0i - c2i;
            r1[k] = c1r - c3i; m1[k] = c1i + c3r;
            r3[k] = c1r + c3i; m3[k] = c1i - c3r;
        }
    }

    let u_re = out_re[0..16];
    let u_im = out_im[0..16];
    let v_re = out_re[16..32];
    let v_im = out_im[16..32];
    for k in 16 {
        let wr = AAC_R32_COS[k];
        let wi = AAC_R32_SIN[k];
        let ur = u_re[k]; let ui = u_im[k];
        let vr = v_re[k]; let vi = v_im[k];
        let tr = wr * vr - wi * vi;
        let ti = wr * vi + wi * vr;
        u_re[k] = ur + tr; u_im[k] = ui + ti;
        v_re[k] = ur - tr; v_im[k] = ui - ti;
    }
}

// Executes one 64-band complex QMF synthesis slot using caller-owned scratch arrays (`checkfree`).
checkfree inline fn sbr_qmf_synth_step(
    v_syn:      f32[:],
    v_head:     i64&,
    low_re:     const f32[:],
    low_im:     const f32[:],
    low_off:    i64,
    hi_re:      const f32[:],
    hi_im:      const f32[:],
    hi_off:     i64,
    kx:         i64,
    k2:         i64,
    out_pcm:    f32[:],
    out_base:   i64,
    out_stride: i64,
    xr:         f32[:],
    xi:         f32[:],
    c_in_re:    f32[:],
    c_in_im:    f32[:],
    s_in_re:    f32[:],
    s_in_im:    f32[:],
    zc_re:      f32[:],
    zc_im:      f32[:],
    zs_re:      f32[:],
    zs_im:      f32[:],
) {
    guard v_syn.len >= 2048 && kx >= 0 && kx <= 64 && k2 >= kx && k2 <= 64 else { return; }
    guard xr.len >= 64 && xi.len >= 64 && c_in_re.len >= 32 && c_in_im.len >= 32 &&
          s_in_re.len >= 32 && s_in_im.len >= 32 && zc_re.len >= 32 && zc_im.len >= 32 &&
          zs_re.len >= 32 && zs_im.len >= 32 else { return; }
    let low_end = low_off + kx;
    let hi_end = hi_off + k2;
    guard low_off >= 0 && low_end >= low_off && low_end <= low_re.len && low_end <= low_im.len else { return; }
    guard hi_off >= 0 && hi_end >= hi_off && hi_end <= hi_re.len && hi_end <= hi_im.len else { return; }
    guard out_base >= 0 && out_stride >= 1 && out_base + 63 * out_stride < out_pcm.len else { return; }

    let lr = low_re[low_off..low_end];
    let li = low_im[low_off..low_end];
    let hr = hi_re[hi_off..hi_end];
    let hi = hi_im[hi_off..hi_end];
    guard lr.len >= kx && li.len >= kx && hr.len >= k2 && hi.len >= k2 else { return; }
    for k in kx {
        xr[k] = lr[k];
        xi[k] = li[k];
    }
    for k in kx..k2 {
        xr[k] = hr[k];
        xi[k] = hi[k];
    }
    for k in k2..64 {
        xr[k] = 0.0;
        xi[k] = 0.0;
    }

    for k in 32 {
        let k2i = (k << 1) & 62;
        let krev = (63 - k2i) & 63;
        let ar = xr[k2i];
        let br = xr[krev];
        let ai = xi[k2i];
        let bi = xi[krev];
        let pr = SBR_QMF_DCT4_PRE_RE[k];
        let pi = SBR_QMF_DCT4_PRE_IM[k];
        c_in_re[k] = ar * pr + br * pi;
        c_in_im[k] = ar * pi - br * pr;
        s_in_re[k] = ai * pr - bi * pi;
        s_in_im[k] = ai * pi + bi * pr;
    }
    sbr_ifft32_cf(c_in_re, c_in_im, zc_re, zc_im);
    sbr_ifft32_cf(s_in_re, s_in_im, zs_re, zs_im);

    let vh = (v_head - 1) & 15;
    v_head = vh;
    let h0 = vh * 128;
    let h1 = ((vh + 1) & 15) * 128;
    let h2 = ((vh + 2) & 15) * 128;
    let h3 = ((vh + 3) & 15) * 128;
    let h4 = ((vh + 4) & 15) * 128;
    let h5 = ((vh + 5) & 15) * 128;
    let h6 = ((vh + 6) & 15) * 128;
    let h7 = ((vh + 7) & 15) * 128;
    let h8 = ((vh + 8) & 15) * 128;
    let h9 = ((vh + 9) & 15) * 128;
    let e0 = h0 + 128;
    guard h0 >= 0 && e0 >= h0 && e0 <= v_syn.len else { return; }
    guard zc_re.len >= 32 && zc_im.len >= 32 && zs_re.len >= 32 && zs_im.len >= 32 else { return; }
    let zcr = zc_re[0..32];
    let zci = zc_im[0..32];
    let zsr = zs_re[0..32];
    let zsi = zs_im[0..32];
    let dst = v_syn[h0..e0];
    guard dst.len == 128 && zcr.len == 32 && zci.len == 32 && zsr.len == 32 && zsi.len == 32 else { return; }
    for n in 32 {
        let qr = SBR_QMF_DCT4_POST_RE[n];
        let qi = SBR_QMF_DCT4_POST_IM[n];
        let cr = zcr[n];
        let ci = zci[n];
        let vc_re = cr * qr - ci * qi;
        let vc_im = cr * qi + ci * qr;

        let sr = zsr[n];
        let si = zsi[n];
        let vs_re = sr * qr - si * qi;
        let vs_im = sr * qi + si * qr;

        let m0 = (n << 1) & 62;
        dst[m0] = vs_im - vc_re;
        dst[(127 - m0) & 127] = vc_re + vs_im;

        let m1 = (63 - m0) & 63;
        dst[m1] = vs_re - vc_im;
        dst[64 + m0] = vc_im + vs_re;
    }

    let b0e = h0 + 64;
    let b1s = h1 + 64; let b1e = h1 + 128;
    let b2e = h2 + 64;
    let b3s = h3 + 64; let b3e = h3 + 128;
    let b4e = h4 + 64;
    let b5s = h5 + 64; let b5e = h5 + 128;
    let b6e = h6 + 64;
    let b7s = h7 + 64; let b7e = h7 + 128;
    let b8e = h8 + 64;
    let b9s = h9 + 64; let b9e = h9 + 128;
    guard h0 >= 0 && b0e >= h0 && b0e <= v_syn.len &&
          b1s >= 0 && b1e >= b1s && b1e <= v_syn.len &&
          h2 >= 0 && b2e >= h2 && b2e <= v_syn.len &&
          b3s >= 0 && b3e >= b3s && b3e <= v_syn.len &&
          h4 >= 0 && b4e >= h4 && b4e <= v_syn.len &&
          b5s >= 0 && b5e >= b5s && b5e <= v_syn.len &&
          h6 >= 0 && b6e >= h6 && b6e <= v_syn.len &&
          b7s >= 0 && b7e >= b7s && b7e <= v_syn.len &&
          h8 >= 0 && b8e >= h8 && b8e <= v_syn.len &&
          b9s >= 0 && b9e >= b9s && b9e <= v_syn.len else { return; }
    let b0 = v_syn[h0..b0e];
    let b1 = v_syn[b1s..b1e];
    let b2 = v_syn[h2..b2e];
    let b3 = v_syn[b3s..b3e];
    let b4 = v_syn[h4..b4e];
    let b5 = v_syn[b5s..b5e];
    let b6 = v_syn[h6..b6e];
    let b7 = v_syn[b7s..b7e];
    let b8 = v_syn[h8..b8e];
    let b9 = v_syn[b9s..b9e];
    guard b0.len == 64 && b1.len == 64 && b2.len == 64 && b3.len == 64 && b4.len == 64 &&
          b5.len == 64 && b6.len == 64 && b7.len == 64 && b8.len == 64 && b9.len == 64 else { return; }

    if out_stride == 1 {
        let out_end = out_base + 64;
        guard out_base >= 0 && out_end >= out_base && out_end <= out_pcm.len else { return; }
        let dst_p = out_pcm[out_base..out_end];
        guard dst_p.len == 64 else { return; }
        for n in 64 {
            dst_p[n] =
                b0[n] * SBR_QMF_C[n] + b1[n] * SBR_QMF_C[64 + n] +
                b2[n] * SBR_QMF_C[128 + n] + b3[n] * SBR_QMF_C[192 + n] +
                b4[n] * SBR_QMF_C[256 + n] + b5[n] * SBR_QMF_C[320 + n] +
                b6[n] * SBR_QMF_C[384 + n] + b7[n] * SBR_QMF_C[448 + n] +
                b8[n] * SBR_QMF_C[512 + n] + b9[n] * SBR_QMF_C[576 + n];
        }
    } else if out_stride == 2 {
        let out_end = out_base + 127;
        guard out_base >= 0 && out_end >= out_base && out_end <= out_pcm.len else { return; }
        let dst_p = out_pcm[out_base..out_end];
        guard dst_p.len == 127 else { return; }
        for n in 64 {
            dst_p[(n << 1) & 126] =
                b0[n] * SBR_QMF_C[n] + b1[n] * SBR_QMF_C[64 + n] +
                b2[n] * SBR_QMF_C[128 + n] + b3[n] * SBR_QMF_C[192 + n] +
                b4[n] * SBR_QMF_C[256 + n] + b5[n] * SBR_QMF_C[320 + n] +
                b6[n] * SBR_QMF_C[384 + n] + b7[n] * SBR_QMF_C[448 + n] +
                b8[n] * SBR_QMF_C[512 + n] + b9[n] * SBR_QMF_C[576 + n];
        }
    } else {
        var d = out_base;
        for n in 64 {
            guard d >= 0 && d < out_pcm.len else { break; }
            out_pcm[d] =
                b0[n] * SBR_QMF_C[n] + b1[n] * SBR_QMF_C[64 + n] +
                b2[n] * SBR_QMF_C[128 + n] + b3[n] * SBR_QMF_C[192 + n] +
                b4[n] * SBR_QMF_C[256 + n] + b5[n] * SBR_QMF_C[320 + n] +
                b6[n] * SBR_QMF_C[384 + n] + b7[n] * SBR_QMF_C[448 + n] +
                b8[n] * SBR_QMF_C[512 + n] + b9[n] * SBR_QMF_C[576 + n];
            d += out_stride;
        }
    }
}

// Executes one 64-band complex QMF synthesis slot from `low[0..kx-1]` and `hi[kx..k2-1]` into `out_pcm`.
fn sbr_qmf_synth_slot(
    v_syn:      f32[:],
    v_head:     i64&,
    low_re:     const f32[:],
    low_im:     const f32[:],
    low_off:    i64,
    hi_re:      const f32[:],
    hi_im:      const f32[:],
    hi_off:     i64,
    kx:         i64,
    k2:         i64,
    out_pcm:    f32[:],
    out_base:   i64,
    out_stride: i64,
) {
    var xr:      f32[64] = [0.0; 64];
    var xi:      f32[64] = [0.0; 64];
    var c_in_re: f32[32] = [0.0; 32];
    var c_in_im: f32[32] = [0.0; 32];
    var s_in_re: f32[32] = [0.0; 32];
    var s_in_im: f32[32] = [0.0; 32];
    var zc_re:   f32[32] = [0.0; 32];
    var zc_im:   f32[32] = [0.0; 32];
    var zs_re:   f32[32] = [0.0; 32];
    var zs_im:   f32[32] = [0.0; 32];
    sbr_qmf_synth_step(
        v_syn, v_head, low_re, low_im, low_off, hi_re, hi_im, hi_off,
        kx, k2, out_pcm, out_base, out_stride,
        xr[..], xi[..], c_in_re[..], c_in_im[..], s_in_re[..], s_in_im[..],
        zc_re[..], zc_im[..], zs_re[..], zs_im[..],
    );
}

// Executes 64-band complex QMF synthesis across `num_slots` time slots (`30` or `32`).
checkfree fn sbr_qmf_synthesis(
    ch:         AacSbrChanState&,
    scratch:    AacSbrScratch&,
    kx:         i64,
    k2:         i64,
    num_slots:  i64,
    out_pcm:    f32[:],
    pcm_ch:     i64,
    out_stride: i64,
) {
    guard (num_slots == 30 || num_slots == 32) && kx >= 0 && kx <= 32 && k2 >= kx && k2 <= 64 else { return; }
    guard pcm_ch >= 0 && out_stride >= 1 && pcm_ch < out_stride else { return; }
    guard out_pcm.len >= num_slots * 64 * out_stride else { return; }

    var xr:      f32[64] = [0.0; 64];
    var xi:      f32[64] = [0.0; 64];
    var c_in_re: f32[32] = [0.0; 32];
    var c_in_im: f32[32] = [0.0; 32];
    var s_in_re: f32[32] = [0.0; 32];
    var s_in_im: f32[32] = [0.0; 32];
    var zc_re:   f32[32] = [0.0; 32];
    var zc_im:   f32[32] = [0.0; 32];
    var zs_re:   f32[32] = [0.0; 32];
    var zs_im:   f32[32] = [0.0; 32];

    for slot in num_slots {
        sbr_qmf_synth_step(
            ch.v_syn[..], ch.v_head,
            scratch.x_low_re[..], scratch.x_low_im[..], (2 + slot) * 32,
            scratch.x_high_re[..], scratch.x_high_im[..], (2 + slot) * 64,
            kx, k2, out_pcm, slot * 64 * out_stride + pcm_ch, out_stride,
            xr[..], xi[..], c_in_re[..], c_in_im[..], s_in_re[..], s_in_im[..],
            zc_re[..], zc_im[..], zs_re[..], zs_im[..],
        );
    }
}

// Performs SBR HF generation (chirp smoothing, 2nd-order complex LPC, and subband patching)
// into `scratch.x_high_re/im[2..39]`, preserving `2..2+t_e[0]-1` from `ch.y_tail`.
checkfree fn sbr_hf_generation(
    ch:        AacSbrChanState&,
    scratch:   AacSbrScratch&,
    tbls:      const AacSbrTables&,
    grid:      const AacSbrGrid&,
    invf_row:  const u8[:],
    num_slots: i64,
) {
    let k0 = tbls.k0 as i64;
    let kx = tbls.kx as i64;
    let k2 = tbls.k2 as i64;
    let nq = tbls.nq as i64;
    let np = tbls.num_patches as i64;
    let n_env = grid.num_env as i64;
    let ana_end = 8 + num_slots;
    guard k0 >= 1 && k0 <= 32 && kx >= 1 && kx <= 32 && k2 > kx && k2 <= 64 else { return; }
    guard nq >= 1 && nq <= AAC_SBR_MAX_Q && invf_row.len >= nq else { return; }
    guard n_env >= 1 && n_env <= AAC_SBR_MAX_ENV && ana_end >= 3 && ana_end <= 40 else { return; }
    guard np >= 0 && np <= tbls.patch_start.len && np <= tbls.patch_num.len && nq < tbls.f_noise.len else { return; }

    // Restores overlap slots `34..39` from previous frame into `X_high[2..7]`.
    let yt_dst_re = scratch.x_high_re[128..512];
    let yt_dst_im = scratch.x_high_im[128..512];
    yt_dst_re.copy_from(ch.y_tail_re[..]);
    yt_dst_im.copy_from(ch.y_tail_im[..]);

    // Updates inverse filtering chirp factors (`bwArray`) with asymmetric temporal hysteresis.
    for q in nq {
        let mode = invf_row[q] as i64;
        let new_bw: f32 = if mode >= 0 && mode < 4 { SBR_BW_NEW[mode] } else { 0.0 };
        let prev_bw = ch.bw_prev[q];
        var bw: f32 = if new_bw < prev_bw {
            0.75 * new_bw + 0.25 * prev_bw
        } else {
            0.90625 * new_bw + 0.09375 * prev_bw
        };
        if bw < AAC_SBR_INVF_HYST_MIN { bw = 0.0; }
        scratch.bw[q] = bw;
        ch.bw_prev[q] = bw;
    }

    // Computes 2nd-order complex LPC coefficients (`a0`, `a1`) in `f64` for `k in 1..k0-1`.
    // Slides `(x2, x1, x0)` in registers and derives `phi_12`/`phi_22` from `phi_01`/`phi_11`
    // via boundary adjustments to avoid redundant loads and products.
    scratch.a0_re[0] = 0.0;
    scratch.a0_im[0] = 0.0;
    scratch.a1_re[0] = 0.0;
    scratch.a1_im[0] = 0.0;
    for k in 1..k0 {
        var x2r: f64 = scratch.x_low_re[k];
        var x2i: f64 = scratch.x_low_im[k];
        var x1r: f64 = scratch.x_low_re[32 + k];
        var x1i: f64 = scratch.x_low_im[32 + k];
        let first_12r = x1r * x2r + x1i * x2i;
        let first_12i = x1i * x2r - x1r * x2i;
        let first_22 = x2r * x2r + x2i * x2i;
        var p01_r:    f64 = 0.0; var p01_i: f64 = 0.0;
        var p02_r:    f64 = 0.0; var p02_i: f64 = 0.0;
        var p11:      f64 = 0.0;
        var last_01r: f64 = 0.0; var last_01i: f64 = 0.0;
        var last_11:  f64 = 0.0;
        for l in 2..ana_end {
            let i0 = l * 32 + k;
            guard i0 >= 0 && i0 < 1280 else { break; }
            let x0r: f64 = scratch.x_low_re[i0];
            let x0i: f64 = scratch.x_low_im[i0];
            last_01r = x0r * x1r + x0i * x1i;
            last_01i = x0i * x1r - x0r * x1i;
            p01_r += last_01r;
            p01_i += last_01i;
            p02_r += x0r * x2r + x0i * x2i;
            p02_i += x0i * x2r - x0r * x2i;
            last_11 = x1r * x1r + x1i * x1i;
            p11 += last_11;
            x2r = x1r;
            x2i = x1i;
            x1r = x0r;
            x1i = x0i;
        }
        let p12_r = (p01_r - last_01r) + first_12r;
        let p12_i = (p01_i - last_01i) + first_12i;
        let p22 = (p11 - last_11) + first_22;

        let p12_sq = p12_r * p12_r + p12_i * p12_i;
        let det = p11 * p22 * 1.000001 - p12_sq;
        var a1r: f64 = 0.0;
        var a1i: f64 = 0.0;
        if det > 0.0 {
            let num1_r = (p01_r * p12_r - p01_i * p12_i) - p02_r * p11;
            let num1_i = (p01_r * p12_i + p01_i * p12_r) - p02_i * p11;
            a1r = num1_r / det;
            a1i = num1_i / det;
        }
        var a0r: f64 = 0.0;
        var a0i: f64 = 0.0;
        if p11 > 0.0 {
            // `-((phi_01 + a1 * conj(phi_12)) / phi_11)`
            let prod_r = a1r * p12_r + a1i * p12_i;
            let prod_i = a1i * p12_r - a1r * p12_i;
            a0r = -(p01_r + prod_r) / p11;
            a0i = -(p01_i + prod_i) / p11;
        }
        let mag0 = a0r * a0r + a0i * a0i;
        let mag1 = a1r * a1r + a1i * a1i;
        if mag0 >= 16.0 || mag1 >= 16.0 {
            a0r = 0.0; a0i = 0.0;
            a1r = 0.0; a1i = 0.0;
        }
        scratch.a0_re[k] = a0r as f32;
        scratch.a0_im[k] = a0i as f32;
        scratch.a1_re[k] = a1r as f32;
        scratch.a1_im[k] = a1i as f32;
    }

    let ts0: i64 = 2 + grid.t_e[0];
    let ts1: i64 = 2 + grid.t_e[n_env];
    guard ts0 >= 2 && ts1 > ts0 && ts1 <= ana_end else { return; }

    let f_noise = tbls.f_noise[..];
    var q_idx: i64 = 0;
    var g_dst = kx;
    for p in np {
        let ps = tbls.patch_start[p] as i64;
        let pn = tbls.patch_num[p] as i64;
        for b in pn {
            let src_k = ps + b;
            let dst_k = g_dst + b;
            guard src_k >= 1 && src_k < k0 && dst_k >= kx && dst_k < k2 else { continue; }

            while q_idx >= 0 && q_idx + 1 < nq {
                let qn = q_idx + 1;
                guard qn >= 0 && qn < f_noise.len else { break; }
                if dst_k < f_noise[qn] {
                    break;
                }
                q_idx = qn;
            }
            let bw: f32 = if q_idx >= 0 && q_idx < nq { scratch.bw[q_idx] } else { scratch.bw[nq - 1] };
            if bw == 0.0 {
                for l in ts0..ts1 {
                    let s_i = l * 32 + src_k;
                    let d_i = l * 64 + dst_k;
                    guard s_i >= 0 && s_i < 1280 && d_i >= 0 && d_i < 2560 else { break; }
                    scratch.x_high_re[d_i] = scratch.x_low_re[s_i];
                    scratch.x_high_im[d_i] = scratch.x_low_im[s_i];
                }
            } else {
                let bw2 = bw * bw;
                let c0r = scratch.a0_re[src_k] * bw;
                let c0i = scratch.a0_im[src_k] * bw;
                let c1r = scratch.a1_re[src_k] * bw2;
                let c1i = scratch.a1_im[src_k] * bw2;
                let si2 = (ts0 - 2) * 32 + src_k;
                let si1 = (ts0 - 1) * 32 + src_k;
                guard si2 >= 0 && si2 < 1280 && si1 >= 0 && si1 < 1280 else { continue; }
                var x2r = scratch.x_low_re[si2];
                var x2i = scratch.x_low_im[si2];
                var x1r = scratch.x_low_re[si1];
                var x1i = scratch.x_low_im[si1];
                for l in ts0..ts1 {
                    let s_i = l * 32 + src_k;
                    let d_i = l * 64 + dst_k;
                    guard s_i >= 0 && s_i < 1280 && d_i >= 0 && d_i < 2560 else { break; }
                    let x0r = scratch.x_low_re[s_i];
                    let x0i = scratch.x_low_im[s_i];
                    scratch.x_high_re[d_i] = x0r + (c0r * x1r - c0i * x1i) + (c1r * x2r - c1i * x2i);
                    scratch.x_high_im[d_i] = x0i + (c0r * x1i + c0i * x1r) + (c1r * x2i + c1i * x2r);
                    x2r = x1r;
                    x2i = x1i;
                    x1r = x0r;
                    x1i = x0i;
                }
            }
        }
        g_dst += pn;
    }
}

fn sbr_map_sinusoids(
    ch:       const AacSbrChanState&,
    scratch:  AacSbrScratch&,
    tbls:     const AacSbrTables&,
    grid:     const AacSbrGrid&,
    sins_row: const u8[:],
) {
    for i in 240 {
        scratch.s_m[i] = 0;
    }
    let n_env = grid.num_env as i64;
    let kx = tbls.kx as i64;
    let nh = tbls.nh as i64;
    let l_a: i64 = grid.l_a;
    guard n_env <= AAC_SBR_MAX_ENV && nh <= AAC_SBR_MAX_BANDS && sins_row.len >= nh else { return; }

    for k in nh {
        if sins_row[k] == 0 {
            continue;
        }
        let mid: i64 = ((tbls.fh[k] as i64 + tbls.fh[k + 1]) >> 1) - kx;
        guard mid >= 0 && mid < AAC_SBR_MAX_BANDS else { continue; }
        for e in n_env {
            let active = e >= l_a || ch.s_prev[k] != 0;
            if active {
                scratch.s_m[e * AAC_SBR_MAX_BANDS + mid] = 1;
            }
        }
    }
}

// Computes SBR envelope/noise/sine adjustment gains, applies limiter/boost and 5-tap temporal smoothing,
// and assembles final HF subbands in `scratch.x_high_re/im[2..39]`.
checkfree fn sbr_hf_adjustment(
    ch:        AacSbrChanState&,
    scratch:   AacSbrScratch&,
    hdr:       const AacSbrHeader&,
    tbls:      const AacSbrTables&,
    grid:      const AacSbrGrid&,
    e_orig:    const f32[:],
    q_orig:    const f32[:],
    sins_row:  const u8[:],
    num_slots: i64,
) {
    let kx = tbls.kx as i64;
    let k2 = tbls.k2 as i64;
    let m_bands = tbls.m_bands as i64;
    let n_env = grid.num_env as i64;
    let l_a: i64 = grid.l_a;
    let nq = tbls.nq as i64;
    let n_lim = tbls.n_lim as i64;
    guard m_bands >= 1 && m_bands <= AAC_SBR_MAX_BANDS && k2 == kx + m_bands else { return; }
    guard kx >= 0 && k2 <= 64 && (num_slots == 30 || num_slots == 32) else { return; }
    guard n_env >= 1 && n_env <= AAC_SBR_MAX_ENV else { return; }
    guard nq >= 1 && nq <= AAC_SBR_MAX_Q && nq < tbls.f_noise.len && n_lim >= 0 && n_lim < 32 else { return; }
    guard e_orig.len >= n_env * AAC_SBR_MAX_BANDS && q_orig.len >= 2 * AAC_SBR_MAX_Q else { return; }

    sbr_map_sinusoids(ch, scratch, tbls, grid, sins_row);

    let lg_idx: i64 = if hdr.limiter_gains < 4 { hdr.limiter_gains } else { 2 };
    guard lg_idx >= 0 && lg_idx < 4 else { return; }
    let lim_gain = SBR_LIM_GAINS[lg_idx];
    let g_arr = scratch.g_arr[0..m_bands];
    let q_arr = scratch.q_arr[0..m_bands];
    let s_arr = scratch.s_arr[0..m_bands];
    let ec_arr = scratch.e_curr[0..m_bands];
    let qv_arr = scratch.q_vec[0..m_bands];
    guard g_arr.len == m_bands && q_arr.len == m_bands && s_arr.len == m_bands &&
          ec_arr.len == m_bands && qv_arr.len == m_bands else { return; }

    for e in n_env {
        let ts0: i64 = 2 + grid.t_e[e];
        let ts1: i64 = 2 + grid.t_e[e + 1];
        guard ts0 >= 2 && ts1 > ts0 && ts1 <= 40 else { continue; }
        let n_env_slots = ts1 - ts0;
        let inv_slots: f32 = 1.0 / n_env_slots;
        let fres = grid.fres[e];
        let nb: i64 = if fres != 0 { tbls.nh } else { tbls.nl };
        guard nb >= 0 && nb <= AAC_SBR_MAX_BANDS else { continue; }
        let sm_off = e * AAC_SBR_MAX_BANDS;
        let eo_off = e * AAC_SBR_MAX_BANDS;
        let s_m_env = scratch.s_m[sm_off..sm_off + AAC_SBR_MAX_BANDS];
        let e_orig_env = e_orig[eo_off..eo_off + AAC_SBR_MAX_BANDS];
        let f_tab = if fres != 0 { tbls.fh[..] } else { tbls.fl[..] };
        guard f_tab.len >= nb + 1 && s_m_env.len >= m_bands && e_orig_env.len >= nb else { continue; }

        // 1. Estimate patched HF energy `E_curr` with row-major sequential reads.
        for m in m_bands {
            ec_arr[m] = 0.0;
        }
        for l in ts0..ts1 {
            let row_lo = l * 64 + kx;
            let row_hi = row_lo + m_bands;
            guard row_lo >= 0 && row_hi >= row_lo && row_hi <= 2560 else { break; }
            let xhr = scratch.x_high_re[row_lo..row_hi];
            let xhi = scratch.x_high_im[row_lo..row_hi];
            guard xhr.len == m_bands && xhi.len == m_bands else { break; }
            for m in m_bands {
                let xr = xhr[m];
                let xi = xhi[m];
                ec_arr[m] += xr * xr + xi * xi;
            }
        }
        if hdr.interp_freq != 0 {
            for m in m_bands {
                ec_arr[m] *= inv_slots;
            }
        } else {
            for j in nb {
                let lo_m: i64 = f_tab[j] - kx;
                let hi_m: i64 = f_tab[j + 1] - kx;
                guard lo_m >= 0 && hi_m > lo_m && hi_m <= m_bands else { continue; }
                var sum_e: f32 = 0.0;
                for m in lo_m..hi_m {
                    sum_e += ec_arr[m];
                }
                let avg = (sum_e * inv_slots) / (hi_m - lo_m);
                for m in lo_m..hi_m {
                    ec_arr[m] = avg;
                }
            }
        }

        // 2. Compute un-limited gains (`G`, `Q_M`, `S_M`) and store per-subband reference energy `q_vec`.
        let delta: i64 = if e == l_a || (e == 0 && ch.l_a_prev == 1) { 0 } else { 1 };
        let q_env: i64 = if grid.num_noise > 1 && grid.t_e[e] >= grid.t_q[1] { 1 } else { 0 };
        let q_row = q_orig[q_env * AAC_SBR_MAX_Q..q_env * AAC_SBR_MAX_Q + AAC_SBR_MAX_Q];
        guard q_row.len >= AAC_SBR_MAX_Q else { continue; }
        var any_sine = false;
        for j in nb {
            let lo_m: i64 = f_tab[j] - kx;
            let hi_m: i64 = f_tab[j + 1] - kx;
            guard lo_m >= 0 && hi_m > lo_m && hi_m <= m_bands else { continue; }
            let e_ref = e_orig_env[j];

            var has_sine = false;
            for m in lo_m..hi_m {
                if s_m_env[m] != 0 {
                    has_sine = true;
                    any_sine = true;
                    break;
                }
            }

            var q_idx:        i64 = 0;
            var cached_q_idx: i64 = -1;
            var g_num:        f32 = e_ref;
            var q_gain:       f32 = 0.0;
            var s_gain:       f32 = 0.0;
            for m in lo_m..hi_m {
                qv_arr[m] = e_ref;
                let m_abs = kx + m;
                let f_noise = tbls.f_noise[..];
                while q_idx >= 0 && q_idx + 1 < nq {
                    let qn = q_idx + 1;
                    guard qn >= 0 && qn < f_noise.len else { break; }
                    if m_abs < f_noise[qn] {
                        break;
                    }
                    q_idx = qn;
                }
                guard q_idx >= 0 && q_idx < AAC_SBR_MAX_Q else { break; }
                if q_idx != cached_q_idx {
                    cached_q_idx = q_idx;
                    let q_ref = q_row[q_idx];
                    let inv_den_q: f32 = 1.0 / (1.0 + q_ref);
                    if has_sine {
                        g_num = (e_ref * q_ref) * inv_den_q;
                        q_gain = aac_sqrt_f32(g_num);
                        s_gain = aac_sqrt_f32(e_ref * inv_den_q);
                    } else if delta == 1 {
                        g_num = e_ref * inv_den_q;
                        q_gain = aac_sqrt_f32(g_num * q_ref);
                        s_gain = 0.0;
                    } else {
                        g_num = e_ref;
                        q_gain = 0.0;
                        s_gain = 0.0;
                    }
                }
                let ec = ec_arr[m] + 1.0;

                if has_sine && s_m_env[m] != 0 {
                    g_arr[m] = 0.0;
                    q_arr[m] = 0.0;
                    s_arr[m] = s_gain;
                } else {
                    g_arr[m] = aac_sqrt_f32(g_num / ec);
                    q_arr[m] = q_gain;
                    s_arr[m] = 0.0;
                }
            }
        }

        // 3. Apply gain limiter and boost compensation per limiter band.
        for lb in n_lim {
            let f_lo: i64 = tbls.f_lim[lb];
            let f_hi: i64 = tbls.f_lim[lb + 1];
            let m_lo = f_lo - kx;
            let m_hi = f_hi - kx;
            guard m_lo >= 0 && m_hi > m_lo && m_hi <= m_bands else { continue; }

            var sum_orig: f32 = 0.0;
            var sum_curr: f32 = 0.0;
            for m in m_lo..m_hi {
                sum_orig += qv_arr[m];
                sum_curr += ec_arr[m];
            }
            let g_max = aac_sqrt_f32((sum_orig + 1.0) / (sum_curr + 1.0)) * lim_gain;

            var sum_app: f32 = 0.0;
            for m in m_lo..m_hi {
                var gl = g_arr[m];
                var ql = q_arr[m];
                if gl > g_max && gl > 0.0 {
                    ql *= g_max / gl;
                    gl = g_max;
                    g_arr[m] = gl;
                    q_arr[m] = ql;
                }
                let sl = s_arr[m];
                sum_app += ec_arr[m] * gl * gl + ql * ql + sl * sl;
            }
            var g_boost = aac_sqrt_f32((sum_orig + 1.0) / (sum_app + 1.0));
            if g_boost > AAC_SBR_GAIN_BOOST { g_boost = AAC_SBR_GAIN_BOOST; }
            for m in m_lo..m_hi {
                g_arr[m] *= g_boost;
                q_arr[m] *= g_boost;
                s_arr[m] *= g_boost;
            }
        }

        // 4. Temporal gain smoothing (`h_smooth`) via 5-row ring and additive noise/sinusoid assembly.
        // Only the first 4 slots of a smoothed envelope blend prior history; steady slots reuse `g_arr`/`q_arr`
        // directly (sum of `SBR_H_SMOOTH` is `1.0`) and write the surviving ring rows once.
        let smooth_on = hdr.smoothing_mode == 0 && delta == 1 && !ch.reset_flag;
        var gh = ch.g_hist_head;
        if gh < 0 || gh >= 5 { gh = 0; }
        let smooth_steps: i64 = if smooth_on { min(4, n_env_slots) } else { 0 };
        var n_idx_cur = ch.index_noise as i64;
        var sp_idx = (ch.index_sine as i64) & 3;

        for step in smooth_steps {
            let l = ts0 + step;
            gh = if gh == 0 { 4 } else { gh - 1 };
            guard gh >= 0 && gh < 5 else { break; }
            let row = gh * AAC_SBR_MAX_BANDS;
            let gd = ch.g_temp_hist[row..row + AAC_SBR_MAX_BANDS];
            let qd = ch.q_temp_hist[row..row + AAC_SBR_MAX_BANDS];
            guard gd.len >= m_bands && qd.len >= m_bands else { break; }
            for m in m_bands {
                gd[m] = g_arr[m];
                qd[m] = q_arr[m];
            }

            let h0 = gh;
            let h1 = if h0 >= 4 { 0 } else { h0 + 1 };
            let h2 = if h1 >= 4 { 0 } else { h1 + 1 };
            let h3 = if h2 >= 4 { 0 } else { h2 + 1 };
            let h4 = if h3 >= 4 { 0 } else { h3 + 1 };
            guard h0 >= 0 && h0 < 5 && h1 >= 0 && h1 < 5 && h2 >= 0 && h2 < 5 && h3 >= 0 && h3 < 5 && h4 >= 0 && h4 < 5 else { break; }
            let g0 = ch.g_temp_hist[h0 * AAC_SBR_MAX_BANDS..h0 * AAC_SBR_MAX_BANDS + m_bands];
            let g1 = ch.g_temp_hist[h1 * AAC_SBR_MAX_BANDS..h1 * AAC_SBR_MAX_BANDS + m_bands];
            let g2 = ch.g_temp_hist[h2 * AAC_SBR_MAX_BANDS..h2 * AAC_SBR_MAX_BANDS + m_bands];
            let g3 = ch.g_temp_hist[h3 * AAC_SBR_MAX_BANDS..h3 * AAC_SBR_MAX_BANDS + m_bands];
            let g4 = ch.g_temp_hist[h4 * AAC_SBR_MAX_BANDS..h4 * AAC_SBR_MAX_BANDS + m_bands];
            let q0 = ch.q_temp_hist[h0 * AAC_SBR_MAX_BANDS..h0 * AAC_SBR_MAX_BANDS + m_bands];
            let q1 = ch.q_temp_hist[h1 * AAC_SBR_MAX_BANDS..h1 * AAC_SBR_MAX_BANDS + m_bands];
            let q2 = ch.q_temp_hist[h2 * AAC_SBR_MAX_BANDS..h2 * AAC_SBR_MAX_BANDS + m_bands];
            let q3 = ch.q_temp_hist[h3 * AAC_SBR_MAX_BANDS..h3 * AAC_SBR_MAX_BANDS + m_bands];
            let q4 = ch.q_temp_hist[h4 * AAC_SBR_MAX_BANDS..h4 * AAC_SBR_MAX_BANDS + m_bands];
            guard g0.len == m_bands && g1.len == m_bands && g2.len == m_bands && g3.len == m_bands && g4.len == m_bands else { break; }
            guard q0.len == m_bands && q1.len == m_bands && q2.len == m_bands && q3.len == m_bands && q4.len == m_bands else { break; }

            let x_lo = l * 64 + kx;
            let x_hi = x_lo + m_bands;
            guard x_lo >= 0 && x_hi >= x_lo && x_hi <= 2560 else { break; }
            let xhr = scratch.x_high_re[x_lo..x_hi];
            let xhi = scratch.x_high_im[x_lo..x_hi];
            guard xhr.len == m_bands && xhi.len == m_bands else { break; }

            let psi_re: f32 = if sp_idx == 0 { 1.0 } else if sp_idx == 2 { -1.0 } else { 0.0 };
            let psi_im: f32 = if sp_idx == 1 { 1.0 } else if sp_idx == 3 { -1.0 } else { 0.0 };
            let n_start = (n_idx_cur + 1) & 511;
            let n_hi = (n_start + m_bands) * 2;
            if !any_sine && n_start >= 0 && n_hi >= n_start * 2 && n_hi <= SBR_NOISE_TAB.len {
                let n_tab = SBR_NOISE_TAB[n_start * 2..n_hi];
                guard n_tab.len == m_bands * 2 else { break; }
                for m in m_bands {
                    let g_use =
                        g0[m] * SBR_H_SMOOTH[0] + g1[m] * SBR_H_SMOOTH[1] +
                        g2[m] * SBR_H_SMOOTH[2] + g3[m] * SBR_H_SMOOTH[3] + g4[m] * SBR_H_SMOOTH[4];
                    let q_use =
                        q0[m] * SBR_H_SMOOTH[0] + q1[m] * SBR_H_SMOOTH[1] +
                        q2[m] * SBR_H_SMOOTH[2] + q3[m] * SBR_H_SMOOTH[3] + q4[m] * SBR_H_SMOOTH[4];
                    let no = m * 2;
                    xhr[m] = xhr[m] * g_use + q_use * n_tab[no];
                    xhi[m] = xhi[m] * g_use + q_use * n_tab[no + 1];
                }
                n_idx_cur = (n_idx_cur + m_bands) & 511;
            } else {
                guard m_bands <= s_arr.len else { break; }
                for m in m_bands {
                    let g_use =
                        g0[m] * SBR_H_SMOOTH[0] + g1[m] * SBR_H_SMOOTH[1] +
                        g2[m] * SBR_H_SMOOTH[2] + g3[m] * SBR_H_SMOOTH[3] + g4[m] * SBR_H_SMOOTH[4];
                    let q_use =
                        q0[m] * SBR_H_SMOOTH[0] + q1[m] * SBR_H_SMOOTH[1] +
                        q2[m] * SBR_H_SMOOTH[2] + q3[m] * SBR_H_SMOOTH[3] + q4[m] * SBR_H_SMOOTH[4];
                    n_idx_cur = (n_idx_cur + 1) & 511;
                    let n_off = n_idx_cur * 2;
                    var yr = xhr[m] * g_use + q_use * SBR_NOISE_TAB[n_off];
                    var yi = xhi[m] * g_use + q_use * SBR_NOISE_TAB[n_off + 1];
                    let sm_val = s_arr[m];
                    if sm_val != 0.0 {
                        let rev: f32 = if ((kx + m) & 1) != 0 { -1.0 } else { 1.0 };
                        yr += sm_val * psi_re;
                        yi += sm_val * psi_im * rev;
                    }
                    xhr[m] = yr;
                    xhi[m] = yi;
                }
            }
            sp_idx = (sp_idx + 1) & 3;
        }

        for l in (ts0 + smooth_steps)..ts1 {
            let x_lo = l * 64 + kx;
            let x_hi = x_lo + m_bands;
            guard x_lo >= 0 && x_hi >= x_lo && x_hi <= 2560 else { break; }
            let xhr = scratch.x_high_re[x_lo..x_hi];
            let xhi = scratch.x_high_im[x_lo..x_hi];
            guard xhr.len == m_bands && xhi.len == m_bands else { break; }
            let n_start = (n_idx_cur + 1) & 511;
            let n_hi = (n_start + m_bands) * 2;
            if !any_sine && n_start >= 0 && n_hi >= n_start * 2 && n_hi <= SBR_NOISE_TAB.len {
                let n_tab = SBR_NOISE_TAB[n_start * 2..n_hi];
                guard n_tab.len == m_bands * 2 else { break; }
                for m in m_bands {
                    let g_use = g_arr[m];
                    let q_use = q_arr[m];
                    let no = m * 2;
                    xhr[m] = xhr[m] * g_use + q_use * n_tab[no];
                    xhi[m] = xhi[m] * g_use + q_use * n_tab[no + 1];
                }
                n_idx_cur = (n_idx_cur + m_bands) & 511;
            } else {
                let psi_re: f32 = if sp_idx == 0 { 1.0 } else if sp_idx == 2 { -1.0 } else { 0.0 };
                let psi_im: f32 = if sp_idx == 1 { 1.0 } else if sp_idx == 3 { -1.0 } else { 0.0 };
                for m in m_bands {
                    let g_use = g_arr[m];
                    let q_use = q_arr[m];
                    n_idx_cur = (n_idx_cur + 1) & 511;
                    let n_off = n_idx_cur * 2;
                    var yr = xhr[m] * g_use + q_use * SBR_NOISE_TAB[n_off];
                    var yi = xhi[m] * g_use + q_use * SBR_NOISE_TAB[n_off + 1];
                    let sm_val = s_arr[m];
                    if sm_val != 0.0 {
                        let rev: f32 = if ((kx + m) & 1) != 0 { -1.0 } else { 1.0 };
                        yr += sm_val * psi_re;
                        yi += sm_val * psi_im * rev;
                    }
                    xhr[m] = yr;
                    xhi[m] = yi;
                }
            }
            sp_idx = (sp_idx + 1) & 3;
        }

        if ch.reset_flag || n_env_slots >= 5 {
            for j in 5 {
                let row = j * AAC_SBR_MAX_BANDS;
                let gd = ch.g_temp_hist[row..row + AAC_SBR_MAX_BANDS];
                let qd = ch.q_temp_hist[row..row + AAC_SBR_MAX_BANDS];
                guard gd.len >= m_bands && qd.len >= m_bands else { break; }
                for m in m_bands {
                    gd[m] = g_arr[m];
                    qd[m] = q_arr[m];
                }
            }
            gh = 0;
            ch.reset_flag = false;
        } else if !smooth_on {
            for _ in n_env_slots {
                gh = if gh == 0 { 4 } else { gh - 1 };
                guard gh >= 0 && gh < 5 else { break; }
                let row = gh * AAC_SBR_MAX_BANDS;
                let gd = ch.g_temp_hist[row..row + AAC_SBR_MAX_BANDS];
                let qd = ch.q_temp_hist[row..row + AAC_SBR_MAX_BANDS];
                guard gd.len >= m_bands && qd.len >= m_bands else { break; }
                for m in m_bands {
                    gd[m] = g_arr[m];
                    qd[m] = q_arr[m];
                }
            }
        }
        ch.index_noise = n_idx_cur as! u16;
        ch.index_sine = sp_idx as! u8;
        ch.g_hist_head = gh;
    }
}

// Runs Parametric Stereo hybrid analysis, transient-limited decorrelation, and interpolated mixing for `num_slots`.
// Replaces Left QMF subbands in `scratch.x_low/x_high` and writes Right QMF subbands to `ps.r_qmf_re/im`.
fn ps_process_frame(
    ps:        AacPsState&,
    scratch:   AacSbrScratch&,
    kx:        i64,
    k2:        i64,
    num_slots: i64,
) {
    let n_env: i64 = ps.num_env;
    guard (num_slots == 30 || num_slots == 32) && n_env >= 1 && n_env <= 4 else { return; }
    guard kx >= 0 && kx <= 32 && k2 >= kx && k2 <= 64 else { return; }

    let n_par:  i64 = if ps.use34 { 34 } else { 20 };
    let hyb_k:  i64 = if ps.use34 { 5 } else { 3 };
    let n_hyb:  i64 = if ps.use34 { 32 } else { 10 };
    let ap_cut: i64 = if ps.use34 { 5 } else { 3 };
    guard n_par <= 34 && hyb_k <= 5 && n_hyb <= 32 else { return; }

    if !ps.dsp_init || ps.prev_use34 != ps.use34 {
        ps_reset_decorrelator(ps);
        for i in 65 {
            ps.hyb_hist_re[i] = 0.0;
            ps.hyb_hist_im[i] = 0.0;
        }
        // Seed hybrid FIR history with slots `0..7` so `ahead = 8 + slot` yields center tap at `2 + slot`.
        for s in 8 {
            for k in hyb_k {
                let hb = k * 13;
                var n: i64 = 12;
                while n >= 1 {
                    ps.hyb_hist_re[hb + n] = ps.hyb_hist_re[hb + n - 1];
                    ps.hyb_hist_im[hb + n] = ps.hyb_hist_im[hb + n - 1];
                    n -= 1;
                }
                let ar: f32 = if k < kx { scratch.x_low_re[s * 32 + k] } else { scratch.x_high_re[s * 64 + k] };
                let ai: f32 = if k < kx { scratch.x_low_im[s * 32 + k] } else { scratch.x_high_im[s * 64 + k] };
                ps.hyb_hist_re[hb] = ar;
                ps.hyb_hist_im[hb] = ai;
            }
        }
        if ps.dsp_init {
            if ps.use34 {
                var b: i64 = 33;
                while b >= 0 {
                    let src_b: i64 = PS_MAP_20_TO_34[b];
                    guard src_b >= 0 && src_b < 34 else { break; }
                    ps.prev_h11_re[b] = ps.prev_h11_re[src_b]; ps.prev_h11_im[b] = ps.prev_h11_im[src_b];
                    ps.prev_h12_re[b] = ps.prev_h12_re[src_b]; ps.prev_h12_im[b] = ps.prev_h12_im[src_b];
                    ps.prev_h21_re[b] = ps.prev_h21_re[src_b]; ps.prev_h21_im[b] = ps.prev_h21_im[src_b];
                    ps.prev_h22_re[b] = ps.prev_h22_re[src_b]; ps.prev_h22_im[b] = ps.prev_h22_im[src_b];
                    b -= 1;
                }
                var ib: i64 = 16;
                while ib >= 0 {
                    let src_i: i64 = PS_MAP_20_TO_34[ib];
                    guard src_i >= 0 && src_i < 17 else { break; }
                    ps.ipd_hist[ib] = ps.ipd_hist[src_i];
                    ps.opd_hist[ib] = ps.opd_hist[src_i];
                    ib -= 1;
                }
            } else {
                let map34: u8[20] = [0, 2, 3, 5, 6, 8, 10, 11, 12, 14, 16, 17, 18, 19, 20, 22, 24, 26, 28, 32];
                for b in 20 {
                    let src_b: i64 = map34[b];
                    guard src_b >= 0 && src_b < 34 else { break; }
                    ps.prev_h11_re[b] = ps.prev_h11_re[src_b]; ps.prev_h11_im[b] = ps.prev_h11_im[src_b];
                    ps.prev_h12_re[b] = ps.prev_h12_re[src_b]; ps.prev_h12_im[b] = ps.prev_h12_im[src_b];
                    ps.prev_h21_re[b] = ps.prev_h21_re[src_b]; ps.prev_h21_im[b] = ps.prev_h21_im[src_b];
                    ps.prev_h22_re[b] = ps.prev_h22_re[src_b]; ps.prev_h22_im[b] = ps.prev_h22_im[src_b];
                }
                for ib in 11 {
                    let src_i: i64 = map34[ib];
                    guard src_i >= 0 && src_i < 17 else { break; }
                    ps.ipd_hist[ib] = ps.ipd_hist[src_i];
                    ps.opd_hist[ib] = ps.opd_hist[src_i];
                }
            }
        }
        ps.prev_use34 = ps.use34;
    }

    var tgt11_r: f32[34] = [0.0; 34]; var tgt11_i: f32[34] = [0.0; 34];
    var tgt12_r: f32[34] = [0.0; 34]; var tgt12_i: f32[34] = [0.0; 34];
    var tgt21_r: f32[34] = [0.0; 34]; var tgt21_i: f32[34] = [0.0; 34];
    var tgt22_r: f32[34] = [0.0; 34]; var tgt22_i: f32[34] = [0.0; 34];

    var dh11_r: f32[34] = [0.0; 34]; var dh11_i: f32[34] = [0.0; 34];
    var dh12_r: f32[34] = [0.0; 34]; var dh12_i: f32[34] = [0.0; 34];
    var dh21_r: f32[34] = [0.0; 34]; var dh21_i: f32[34] = [0.0; 34];
    var dh22_r: f32[34] = [0.0; 34]; var dh22_i: f32[34] = [0.0; 34];

    var m_raw_r: f32[64] = [0.0; 64]; var m_raw_i: f32[64] = [0.0; 64];
    var m_qmf_r: f32[64] = [0.0; 64]; var m_qmf_i: f32[64] = [0.0; 64];
    var d_qmf_r: f32[64] = [0.0; 64]; var d_qmf_i: f32[64] = [0.0; 64];
    var m_hyb_r: f32[32] = [0.0; 32]; var m_hyb_i: f32[32] = [0.0; 32];
    var d_hyb_r: f32[32] = [0.0; 32]; var d_hyb_i: f32[32] = [0.0; 32];
    var l_qmf_r: f32[64] = [0.0; 64]; var l_qmf_i: f32[64] = [0.0; 64];
    var r_qmf_r: f32[64] = [0.0; 64]; var r_qmf_i: f32[64] = [0.0; 64];
    var p_band:  f32[34] = [0.0; 34];
    var g_tr:    f32[34] = [1.0; 34];

    for seg in (n_env + 1) {
        var s0: i64 = 0;
        var s1: i64 = 0;
        if seg < n_env {
            s0 = clamp(ps.border_pos[seg] as i64, 0, num_slots);
            s1 = clamp(ps.border_pos[seg + 1] as i64, s0, num_slots);
            if s1 <= s0 { continue; }
            ps_calc_env_matrices(
                ps, seg, tgt11_r[..], tgt11_i[..], tgt12_r[..], tgt12_i[..],
                tgt21_r[..], tgt21_i[..], tgt22_r[..], tgt22_i[..],
            );
            if !ps.dsp_init {
                for b in n_par {
                    ps.prev_h11_re[b] = tgt11_r[b]; ps.prev_h11_im[b] = tgt11_i[b];
                    ps.prev_h12_re[b] = tgt12_r[b]; ps.prev_h12_im[b] = tgt12_i[b];
                    ps.prev_h21_re[b] = tgt21_r[b]; ps.prev_h21_im[b] = tgt21_i[b];
                    ps.prev_h22_re[b] = tgt22_r[b]; ps.prev_h22_im[b] = tgt22_i[b];
                }
                ps.dsp_init = true;
            }
            let inv_len: f32 = 1.0 / (s1 - s0);
            for b in n_par {
                dh11_r[b] = (tgt11_r[b] - ps.prev_h11_re[b]) * inv_len;
                dh11_i[b] = (tgt11_i[b] - ps.prev_h11_im[b]) * inv_len;
                dh12_r[b] = (tgt12_r[b] - ps.prev_h12_re[b]) * inv_len;
                dh12_i[b] = (tgt12_i[b] - ps.prev_h12_im[b]) * inv_len;
                dh21_r[b] = (tgt21_r[b] - ps.prev_h21_re[b]) * inv_len;
                dh21_i[b] = (tgt21_i[b] - ps.prev_h21_im[b]) * inv_len;
                dh22_r[b] = (tgt22_r[b] - ps.prev_h22_re[b]) * inv_len;
                dh22_i[b] = (tgt22_i[b] - ps.prev_h22_im[b]) * inv_len;
            }
        } else {
            s0 = clamp(ps.border_pos[n_env] as i64, 0, num_slots);
            s1 = num_slots;
            if s1 <= s0 { continue; }
            for b in n_par {
                dh11_r[b] = 0.0; dh11_i[b] = 0.0;
                dh12_r[b] = 0.0; dh12_i[b] = 0.0;
                dh21_r[b] = 0.0; dh21_i[b] = 0.0;
                dh22_r[b] = 0.0; dh22_i[b] = 0.0;
            }
        }

        guard s0 >= 0 && s1 > s0 && s1 <= 32 else { continue; }
        for slot in s0..s1 {
            let l_slot = 2 + slot;
            let a_slot = 8 + slot;
            let l_low_re = scratch.x_low_re[l_slot * 32..l_slot * 32 + 32];
            let l_low_im = scratch.x_low_im[l_slot * 32..l_slot * 32 + 32];
            let l_hi_re = scratch.x_high_re[l_slot * 64..l_slot * 64 + 64];
            let l_hi_im = scratch.x_high_im[l_slot * 64..l_slot * 64 + 64];
            let a_low_re = scratch.x_low_re[a_slot * 32..a_slot * 32 + 32];
            let a_low_im = scratch.x_low_im[a_slot * 32..a_slot * 32 + 32];
            let a_hi_re = scratch.x_high_re[a_slot * 64..a_slot * 64 + 64];
            let a_hi_im = scratch.x_high_im[a_slot * 64..a_slot * 64 + 64];
            guard l_low_re.len >= 32 && l_low_im.len >= 32 && l_hi_re.len >= 64 && l_hi_im.len >= 64 else { break; }
            guard a_low_re.len >= 32 && a_low_im.len >= 32 && a_hi_re.len >= 64 && a_hi_im.len >= 64 else { break; }
            for k in kx {
                m_raw_r[k] = l_low_re[k];
                m_raw_i[k] = l_low_im[k];
            }
            for k in kx..k2 {
                m_raw_r[k] = l_hi_re[k];
                m_raw_i[k] = l_hi_im[k];
            }
            for k in k2..64 {
                m_raw_r[k] = 0.0;
                m_raw_i[k] = 0.0;
            }

            var ahead_r: f32[5] = [0.0; 5];
            var ahead_i: f32[5] = [0.0; 5];
            for k in hyb_k {
                ahead_r[k] = if k < kx { a_low_re[k] } else { a_hi_re[k] };
                ahead_i[k] = if k < kx { a_low_im[k] } else { a_hi_im[k] };
            }
            ps_hybrid_analyze_slot(ps, ahead_r[..], ahead_i[..], ps.use34, m_hyb_r[..], m_hyb_i[..]);

            for k in hyb_k..64 {
                m_qmf_r[k] = m_raw_r[k];
                m_qmf_i[k] = m_raw_i[k];
            }

            let hyb_to_par = if ps.use34 { PS_HYB34_TO_PAR34[..] } else { PS_HYB20_TO_PAR20[..] };
            let qmf_to_par = if ps.use34 { PS_QMF_TO_PAR34[..] } else { PS_QMF_TO_PAR20[..] };
            let phi_re = if ps.use34 { PS_HYB34_PHI_RE[..] } else { PS_HYB20_PHI_RE[..] };
            let phi_im = if ps.use34 { PS_HYB34_PHI_IM[..] } else { PS_HYB20_PHI_IM[..] };
            let q_re = if ps.use34 { PS_HYB34_Q_RE[..] } else { PS_HYB20_Q_RE[..] };
            let q_im = if ps.use34 { PS_HYB34_Q_IM[..] } else { PS_HYB20_Q_IM[..] };
            guard hyb_to_par.len >= n_hyb && qmf_to_par.len >= k2 else { break; }
            guard phi_re.len >= n_hyb && phi_im.len >= n_hyb && q_re.len >= n_hyb * 3 && q_im.len >= n_hyb * 3 else { break; }

            for b in n_par { p_band[b] = 0.0; }
            for c in n_hyb {
                let pb: i64 = hyb_to_par[c];
                guard pb >= 0 && pb < 34 else { break; }
                p_band[pb] += m_hyb_r[c] * m_hyb_r[c] + m_hyb_i[c] * m_hyb_i[c];
            }
            for k in hyb_k..k2 {
                let pb: i64 = qmf_to_par[k];
                guard pb >= 0 && pb < 34 else { break; }
                p_band[pb] += m_qmf_r[k] * m_qmf_r[k] + m_qmf_i[k] * m_qmf_i[k];
            }
            for b in n_par {
                let p = p_band[b];
                ps.peak_decay[b] = max(ps.peak_decay[b] * AAC_PS_PEAK_DECAY, p);
                ps.peak_diff[b] += (ps.peak_decay[b] - p - ps.peak_diff[b]) * 0.25;
                ps.nrg_smooth[b] += (p - ps.nrg_smooth[b]) * 0.25;
                g_tr[b] = if ps.peak_diff[b] > 0.0 {
                    min(1.0, ps.nrg_smooth[b] / (1.5 * ps.peak_diff[b]))
                } else {
                    1.0
                };
            }

            for c in n_hyb {
                let pb: i64 = hyb_to_par[c];
                guard pb >= 0 && pb < 34 else { break; }
                let dr, di = ps_allpass_step(
                    ps, c, m_hyb_r[c], m_hyb_i[c],
                    phi_re[c], phi_im[c], q_re, q_im, c * 3, 1.0,
                );
                let tr = g_tr[pb];
                d_hyb_r[c] = dr * tr;
                d_hyb_i[c] = di * tr;
            }
            for k in hyb_k..23 {
                let pb: i64 = qmf_to_par[k];
                guard pb >= 0 && pb < 34 else { break; }
                let g: f32 = if k <= ap_cut { 1.0 } else { max(0.0, 1.0 - 0.05 * ((k - ap_cut) as f32)) };
                let dr, di = ps_allpass_step(
                    ps, 32 + k, m_qmf_r[k], m_qmf_i[k],
                    PS_QMF_PHI_RE[k], PS_QMF_PHI_IM[k],
                    PS_QMF_Q_RE[..], PS_QMF_Q_IM[..], k * 3, g,
                );
                let tr = g_tr[pb];
                d_qmf_r[k] = dr * tr;
                d_qmf_i[k] = di * tr;
            }
            let hi_wr = ((ps.hi_delay_pos as i64) & 15) * 41;
            let hi_rd = (((ps.hi_delay_pos as i64) + 2) & 15) * 41;
            guard hi_wr >= 0 && hi_wr + 41 <= 656 && hi_rd >= 0 && hi_rd + 41 <= 656 else { break; }
            let hi_w_re = ps.hi_delay_re[hi_wr..hi_wr + 41];
            let hi_w_im = ps.hi_delay_im[hi_wr..hi_wr + 41];
            let hi_r_re = ps.hi_delay_re[hi_rd..hi_rd + 41];
            let hi_r_im = ps.hi_delay_im[hi_rd..hi_rd + 41];
            for k in 23..k2 {
                let pb: i64 = qmf_to_par[k];
                guard pb >= 0 && pb < 34 else { break; }
                let hk = k - 23;
                let dr = hi_r_re[hk];
                let di = hi_r_im[hk];
                hi_w_re[hk] = m_qmf_r[k];
                hi_w_im[hk] = m_qmf_i[k];
                let tr = g_tr[pb];
                d_qmf_r[k] = dr * tr;
                d_qmf_i[k] = di * tr;
            }

            ps.hi_delay_pos = (ps.hi_delay_pos + 1) & 15;
            ps.ap_d0_pos = (ps.ap_d0_pos + 1) & 1;
            ps.ap_idx0 = if ps.ap_idx0 >= 2 { 0 } else { ps.ap_idx0 + 1 };
            ps.ap_idx1 = (ps.ap_idx1 + 1) & 3;
            ps.ap_idx2 = if ps.ap_idx2 >= 4 { 0 } else { ps.ap_idx2 + 1 };

            for b in n_par {
                ps.prev_h11_re[b] += dh11_r[b]; ps.prev_h11_im[b] += dh11_i[b];
                ps.prev_h12_re[b] += dh12_r[b]; ps.prev_h12_im[b] += dh12_i[b];
                ps.prev_h21_re[b] += dh21_r[b]; ps.prev_h21_im[b] += dh21_i[b];
                ps.prev_h22_re[b] += dh22_r[b]; ps.prev_h22_im[b] += dh22_i[b];
            }

            for k in hyb_k {
                l_qmf_r[k] = 0.0; l_qmf_i[k] = 0.0;
                r_qmf_r[k] = 0.0; r_qmf_i[k] = 0.0;
            }
            for c in n_hyb {
                let pb: i64 = hyb_to_par[c];
                guard pb >= 0 && pb < 34 else { break; }
                let qk: i64 = if !ps.use34 {
                    if c < 6 { 0 } else if c < 8 { 1 } else { 2 }
                } else {
                    if c < 12 { 0 } else if c < 20 { 1 } else if c < 24 { 2 } else if c < 28 { 3 } else { 4 }
                };
                let mr = m_hyb_r[c]; let mi = m_hyb_i[c];
                let dr = d_hyb_r[c]; let di = d_hyb_i[c];
                l_qmf_r[qk] += (ps.prev_h11_re[pb] * mr - ps.prev_h11_im[pb] * mi) +
                               (ps.prev_h12_re[pb] * dr - ps.prev_h12_im[pb] * di);
                l_qmf_i[qk] += (ps.prev_h11_re[pb] * mi + ps.prev_h11_im[pb] * mr) +
                               (ps.prev_h12_re[pb] * di + ps.prev_h12_im[pb] * dr);
                r_qmf_r[qk] += (ps.prev_h21_re[pb] * mr - ps.prev_h21_im[pb] * mi) +
                               (ps.prev_h22_re[pb] * dr - ps.prev_h22_im[pb] * di);
                r_qmf_i[qk] += (ps.prev_h21_re[pb] * mi + ps.prev_h21_im[pb] * mr) +
                               (ps.prev_h22_re[pb] * di + ps.prev_h22_im[pb] * dr);
            }
            for k in hyb_k..k2 {
                let pb: i64 = qmf_to_par[k];
                guard pb >= 0 && pb < 34 else { break; }
                let mr = m_qmf_r[k]; let mi = m_qmf_i[k];
                let dr = d_qmf_r[k]; let di = d_qmf_i[k];
                l_qmf_r[k] = (ps.prev_h11_re[pb] * mr - ps.prev_h11_im[pb] * mi) +
                             (ps.prev_h12_re[pb] * dr - ps.prev_h12_im[pb] * di);
                l_qmf_i[k] = (ps.prev_h11_re[pb] * mi + ps.prev_h11_im[pb] * mr) +
                             (ps.prev_h12_re[pb] * di + ps.prev_h12_im[pb] * dr);
                r_qmf_r[k] = (ps.prev_h21_re[pb] * mr - ps.prev_h21_im[pb] * mi) +
                             (ps.prev_h22_re[pb] * dr - ps.prev_h22_im[pb] * di);
                r_qmf_i[k] = (ps.prev_h21_re[pb] * mi + ps.prev_h21_im[pb] * mr) +
                             (ps.prev_h22_re[pb] * di + ps.prev_h22_im[pb] * dr);
            }

            let r_off = slot * 64;
            let r_end = r_off + 64;
            guard r_off >= 0 && r_end >= r_off && r_end <= 2048 else { break; }
            let r_re_out = ps.r_qmf_re[r_off..r_end];
            let r_im_out = ps.r_qmf_im[r_off..r_end];
            guard r_re_out.len >= k2 && r_im_out.len >= k2 else { break; }
            for k in kx {
                l_low_re[k] = l_qmf_r[k];
                l_low_im[k] = l_qmf_i[k];
                r_re_out[k] = r_qmf_r[k];
                r_im_out[k] = r_qmf_i[k];
            }
            for k in kx..k2 {
                l_hi_re[k] = l_qmf_r[k];
                l_hi_im[k] = l_qmf_i[k];
                r_re_out[k] = r_qmf_r[k];
                r_im_out[k] = r_qmf_i[k];
            }
        }
    }
}

// Processes one core channel (`num_slots * 32` samples) through the SBR (+ optional PS) QMF/HF pipeline.
// Falls back to pure 32->64 QMF upsampling when `has_work == false` (e.g. LFE or AOT5 frame without FIL).
fn sbr_process_channel(
    ch:         AacSbrChanState&,
    ps:         AacPsState&,
    scratch:    AacSbrScratch&,
    work:       const AacSbrElemWork&,
    sub_idx:    i64,
    has_work:   bool,
    has_ps:     bool,
    num_slots:  i64,
    core_pcm:   const f32[:],
    out_pcm:    f32[:],
    pcm_ch:     i64,
    out_stride: i64,
) {
    sbr_qmf_analysis(ch, scratch, core_pcm, num_slots);

    var kx: i64 = 32;
    var k2: i64 = 32;
    if has_work && sub_idx >= 0 && sub_idx < 2 {
        let grid = work.grid[sub_idx];
        let invf_off = sub_idx * AAC_SBR_MAX_Q;
        let eo_off = sub_idx * 5 * AAC_SBR_MAX_BANDS;
        let qo_off = sub_idx * 2 * AAC_SBR_MAX_Q;
        let sins_off = sub_idx * AAC_SBR_MAX_BANDS;

        sbr_hf_generation(
            ch, scratch, work.tbls, grid,
            work.invf[invf_off..invf_off + AAC_SBR_MAX_Q], num_slots,
        );
        sbr_hf_adjustment(
            ch, scratch, work.hdr, work.tbls, grid,
            work.e_orig[eo_off..eo_off + 5 * AAC_SBR_MAX_BANDS],
            work.q_orig[qo_off..qo_off + 2 * AAC_SBR_MAX_Q],
            work.sins[sins_off..sins_off + AAC_SBR_MAX_BANDS], num_slots,
        );

        let y_tail_start = 2 + num_slots;
        let yt_src_lo = y_tail_start * 64;
        let yt_src_hi = yt_src_lo + 384;
        if yt_src_lo >= 0 && yt_src_hi <= 2560 {
            ch.y_tail_re.copy_from(scratch.x_high_re[yt_src_lo..yt_src_hi]);
            ch.y_tail_im.copy_from(scratch.x_high_im[yt_src_lo..yt_src_hi]);
        }
        let le_off = sub_idx * AAC_SBR_MAX_BANDS;
        let lq_off = sub_idx * AAC_SBR_MAX_Q;
        for k in AAC_SBR_MAX_BANDS {
            ch.e_prev[k] = work.last_e[le_off + k];
            ch.s_prev[k] = work.sins[sins_off + k];
        }
        for k in AAC_SBR_MAX_Q {
            ch.q_prev[k] = work.last_q[lq_off + k];
        }
        ch.fres_prev = work.last_fres[sub_idx];
        let la: i64 = grid.l_a;
        let ne: i64 = grid.num_env;
        ch.l_a_prev = if la >= 0 && la == ne - 1 { 1 } else { 0 };
        kx = work.tbls.kx;
        k2 = work.tbls.k2;
    } else {
        aac_zero_f32(ch.y_tail_re[..], 384);
        aac_zero_f32(ch.y_tail_im[..], 384);
    }

    if has_ps && out_stride >= 2 {
        if ps.has_header && ps.num_env >= 1 {
            ps_process_frame(ps, scratch, kx, k2, num_slots);
            sbr_qmf_synthesis(ch, scratch, kx, k2, num_slots, out_pcm, 0, out_stride);
            for slot in num_slots {
                let r_off = slot * 64;
                sbr_qmf_synth_slot(
                    ps.v_syn_r[..], ps.v_head_r,
                    ps.r_qmf_re[..], ps.r_qmf_im[..], r_off,
                    ps.r_qmf_re[..], ps.r_qmf_im[..], r_off,
                    k2, k2, out_pcm, slot * 64 * out_stride + 1, out_stride,
                );
            }
        } else {
            sbr_qmf_synthesis(ch, scratch, kx, k2, num_slots, out_pcm, 0, out_stride);
            let tot_fr = num_slots * 64;
            let req_len = tot_fr * out_stride;
            guard tot_fr >= 0 && out_stride >= 2 && req_len >= tot_fr && out_pcm.len >= req_len else { return; }
            if out_stride == 2 {
                let dst_len = tot_fr * 2;
                guard dst_len >= 0 && dst_len <= out_pcm.len else { return; }
                let dst_p = out_pcm[0..dst_len];
                for i in tot_fr {
                    let j = i * 2;
                    guard j + 1 < dst_p.len else { break; }
                    dst_p[j + 1] = dst_p[j];
                }
            } else {
                var d: i64 = 0;
                for _ in tot_fr {
                    guard d + 1 < out_pcm.len else { break; }
                    out_pcm[d + 1] = out_pcm[d];
                    d += out_stride;
                }
            }
        }
        return;
    }

    sbr_qmf_synthesis(ch, scratch, kx, k2, num_slots, out_pcm, pcm_ch, out_stride);
}

// Decodes one `raw_data_block()` using `br` into `out_pcm` (`rem_blocks * (960|1024|1920|2048)` frames per channel).
// Preserves all cross-frame state on `dec` unless bitstream parsing, SBR CRC/syntax, channel/size checks, and pulses all pass.
fn aac_decode_rdb(
    dec:             AacDecoder&,
    br:              BitReader&,
    src:             const u8[:],
    out_pcm:         f32[:],
    sr_idx_cfg:      i64,
    ch_cfg_hint:     u8,
    channels_cfg:    u8,
    rem_blocks:      i64,
    reset_on_commit: bool,
) -> CodecError {
    let is_960:       bool = !reset_on_commit && dec.core_frame_len == AAC_960_SAMPLES;
    let core_samples: i64  = if is_960 { AAC_960_SAMPLES } else { AAC_FRAME_SAMPLES };
    let sbr_samples:  i64  = core_samples * 2;
    let num_slots:    i64  = if is_960 { 30 } else { 32 };

    var cur_sr_idx:        i64    = sr_idx_cfg;
    var cur_channels:      u8     = channels_cfg;
    var cur_ch_cfg:        u8     = ch_cfg_hint;
    var ch_decoded:        i64    = 0;
    var rng:               u32    = dec.pns_rng;
    var has_pce_map:       bool   = false;
    var pce_map:           u8[8]  = [0, 1, 2, 3, 4, 5, 6, 7];
    var last_elem_valid:   bool   = false;
    var last_elem_claimed: bool   = false;
    var last_is_cpe:       bool   = false;
    var last_ch_base:      i64    = 0;
    var last_elem_idx:     i64    = 0;
    var next_elem_idx:     i64    = 0;
    var n_staged:          i64    = 0;
    var stage_off:         i64    = 0;
    var ch_work_local:     i8[8]  = [-1; 8];
    var ch_sub_local:      u8[8]  = [0; 8];
    var chan_max_nz:       i64[8] = [1024; 8];

    loop {
        let id, ok_id = br.read_u32(src, 3);
        guard ok_id else { return CodecError.CorruptedBitstream; }
        if id == AAC_ID_END {
            br.align_byte();
            break;
        }

        if id == AAC_ID_SCE || id == AAC_ID_LFE {
            guard ch_decoded >= 0 && ch_decoded < AAC_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
            let _tag, ok_t = br.read_u32(src, 4);
            guard ok_t else { return CodecError.CorruptedBitstream; }
            let s_off = ch_decoded * AAC_FRAME_SAMPLES;
            let sp = dec.chan_spec[s_off..s_off + AAC_FRAME_SAMPLES];
            let nz, err = aac_decode_ics_spec(br, src, cur_sr_idx, is_960, false, dec.ics0, dec.quant0[..], sp, rng);
            if !err.ok() { return err; }
            aac_apply_tns(cur_sr_idx, is_960, dec.ics0, sp);
            chan_max_nz[ch_decoded] = if dec.ics0.tns.present { 1024 } else { nz };
            dec.chan_wseq[ch_decoded] = dec.ics0.window_seq;
            dec.chan_wshp[ch_decoded] = dec.ics0.window_shape;
            dec.chan_is_lfe[ch_decoded] = id == AAC_ID_LFE;
            if id == AAC_ID_SCE {
                last_elem_valid = true;
                last_elem_claimed = false;
                last_is_cpe = false;
                last_ch_base = ch_decoded;
                last_elem_idx = next_elem_idx;
                next_elem_idx += 1;
            } else {
                last_elem_valid = false;
                last_elem_claimed = false;
            }
            ch_decoded += 1;
        } else if id == AAC_ID_CPE {
            guard ch_decoded >= 0 && ch_decoded + 2 <= AAC_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
            let _tag, ok_t = br.read_u32(src, 4);
            let cw, ok_cw = br.read_u32(src, 1);
            guard ok_t && ok_cw else { return CodecError.CorruptedBitstream; }
            let common_win = cw != 0;
            var ms_mask_present: u32 = 0;

            if common_win {
                let info_err = aac_parse_ics_info(br, src, cur_sr_idx, is_960, dec.ics0);
                if !info_err.ok() { return info_err; }
                dec.ics1.window_seq = dec.ics0.window_seq;
                dec.ics1.window_shape = dec.ics0.window_shape;
                dec.ics1.max_sfb = dec.ics0.max_sfb;
                dec.ics1.num_windows = dec.ics0.num_windows;
                dec.ics1.num_window_groups = dec.ics0.num_window_groups;
                dec.ics1.num_swb = dec.ics0.num_swb;
                dec.ics1.tns_max_bands = dec.ics0.tns_max_bands;
                for g in AAC_MAX_GROUPS {
                    dec.ics1.group_len[g] = dec.ics0.group_len[g];
                }

                let ms_p, ok_ms = br.read_u32(src, 2);
                guard ok_ms else { return CodecError.CorruptedBitstream; }
                guard ms_p != 3 else { return CodecError.ReservedField; }
                ms_mask_present = ms_p;
                if ms_p == 1 {
                    let ms_ng = dec.ics0.num_window_groups;
                    let ms_sfb = dec.ics0.max_sfb;
                    guard ms_ng >= 0 && ms_ng <= AAC_MAX_GROUPS && ms_sfb >= 0 && ms_sfb <= 52 else {
                        return CodecError.CorruptedBitstream;
                    }
                    for g in ms_ng {
                        let g_off = g * 52;
                        let ms_row = dec.ms_used[g_off..g_off + 52];
                        for sfb in ms_sfb {
                            let bit, ok_b = br.read_u32(src, 1);
                            guard ok_b else { return CodecError.CorruptedBitstream; }
                            ms_row[sfb] = bit as! u8;
                        }
                    }
                }
            }

            let s0_off = ch_decoded * AAC_FRAME_SAMPLES;
            let s0_end = s0_off + AAC_FRAME_SAMPLES;
            let s1_off = (ch_decoded + 1) * AAC_FRAME_SAMPLES;
            let s1_end = s1_off + AAC_FRAME_SAMPLES;
            guard s0_off >= 0 && s0_end >= s0_off && s0_end <= dec.chan_spec.len &&
                  s1_off >= 0 && s1_end >= s1_off && s1_end <= dec.chan_spec.len else {
                return CodecError.UnsupportedChannelLayout;
            }
            let sp0 = dec.chan_spec[s0_off..s0_end];
            let sp1 = dec.chan_spec[s1_off..s1_end];

            let nz0, e0 = aac_decode_ics_spec(br, src, cur_sr_idx, is_960, common_win, dec.ics0, dec.quant0[..], sp0, rng);
            if !e0.ok() { return e0; }
            let nz1, e1 = aac_decode_ics_spec(br, src, cur_sr_idx, is_960, common_win, dec.ics1, dec.quant1[..], sp1, rng);
            if !e1.ok() { return e1; }
            var c0_nz: i64 = if dec.ics0.tns.present { 1024 } else { nz0 };
            var c1_nz: i64 = if dec.ics1.tns.present { 1024 } else { nz1 };
            if common_win {
                aac_apply_ms_and_pns_corr(
                    cur_sr_idx, is_960, dec.ics0, dec.ics1, ms_mask_present, dec.ms_used[..], sp0, sp1,
                );
                if dec.ics1.has_is {
                    aac_apply_intensity_stereo(
                        cur_sr_idx, is_960, dec.ics1, ms_mask_present, dec.ms_used[..], sp0, sp1,
                    );
                }
                if ms_mask_present != 0 || dec.ics1.has_is {
                    c0_nz = 1024;
                    c1_nz = 1024;
                }
            }
            aac_apply_tns(cur_sr_idx, is_960, dec.ics0, sp0);
            aac_apply_tns(cur_sr_idx, is_960, dec.ics1, sp1);
            let ch0 = ch_decoded;
            let ch1 = ch_decoded + 1;
            guard ch0 >= 0 && ch1 < AAC_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
            chan_max_nz[ch0] = c0_nz;
            chan_max_nz[ch1] = c1_nz;

            dec.chan_wseq[ch0] = dec.ics0.window_seq;
            dec.chan_wshp[ch0] = dec.ics0.window_shape;
            dec.chan_is_lfe[ch0] = false;
            dec.chan_wseq[ch1] = dec.ics1.window_seq;
            dec.chan_wshp[ch1] = dec.ics1.window_shape;
            dec.chan_is_lfe[ch1] = false;
            last_elem_valid = true;
            last_elem_claimed = false;
            last_is_cpe = true;
            last_ch_base = ch0;
            last_elem_idx = next_elem_idx;
            next_elem_idx += 1;
            ch_decoded += 2;
        } else if id == AAC_ID_DSE {
            let _tag, ok_t = br.read_u32(src, 4);
            let align_f, ok_a = br.read_u32(src, 1);
            let cnt0, ok_c = br.read_u32(src, 8);
            guard ok_t && ok_a && ok_c else { return CodecError.CorruptedBitstream; }
            var cnt: i64 = cnt0;
            if cnt0 == 255 {
                let esc, ok_e = br.read_u32(src, 8);
                guard ok_e else { return CodecError.CorruptedBitstream; }
                cnt += esc;
            }
            if align_f != 0 {
                br.align_byte();
            }
            for _ in cnt {
                let _, ok_b = br.read_u32(src, 8);
                guard ok_b else { return CodecError.CorruptedBitstream; }
            }
        } else if id == AAC_ID_PCE {
            let pce_sr, pce_ch, pce_err = aac_parse_pce_mapped(br, src, pce_map[..]);
            if !pce_err.ok() { return pce_err; }
            guard pce_ch >= 1 && pce_ch <= AAC_MAX_CHANNELS else { return CodecError.UnsupportedChannelLayout; }
            has_pce_map = true;
            if cur_channels == 0 {
                cur_channels = pce_ch;
                cur_sr_idx = pce_sr;
            }
        } else if id == AAC_ID_FIL {
            let cnt0, ok_c = br.read_u32(src, 4);
            guard ok_c else { return CodecError.CorruptedBitstream; }
            var cnt: i64 = cnt0;
            if cnt0 == 15 {
                let esc, ok_e = br.read_u32(src, 8);
                guard ok_e else { return CodecError.CorruptedBitstream; }
                let esc_i: i64 = esc;
                cnt += esc_i - 1;
            }
            if cnt > 0 {
                let b0, ok_b0 = br.read_u32(src, 8);
                guard ok_b0 else { return CodecError.CorruptedBitstream; }
                let ext_type = (b0 >> 4) & 0xF;
                if (ext_type == 0xD || ext_type == 0xE) && !dec.sbr_explicit_off {
                    let s_end = stage_off + cnt;
                    let cb = last_ch_base;
                    guard last_elem_valid && !last_elem_claimed &&
                          n_staged >= 0 && n_staged < AAC_SBR_MAX_ELEM &&
                          last_elem_idx >= 0 && last_elem_idx < AAC_SBR_MAX_ELEM &&
                          cb >= 0 && cb < AAC_MAX_CHANNELS && (!last_is_cpe || cb + 1 < AAC_MAX_CHANNELS) &&
                          cnt >= 1 && cnt <= AAC_SBR_MAX_FIL && stage_off >= 0 && s_end > stage_off && s_end <= 2048 else {
                        return CodecError.CorruptedBitstream;
                    }
                    let s_buf = dec.sbr.scratch.stage_buf[stage_off..s_end];
                    guard s_buf.len >= cnt else { return CodecError.CorruptedBitstream; }
                    s_buf[0] = b0 as! u8;
                    var bpos = br.byte_pos;
                    var bbuf = br.bit_buf;
                    var bcnt = br.bit_count;
                    var fi: i64 = 1;
                    while fi < cnt {
                        if bcnt < 32 {
                            aac_leaf_refill(bpos, bbuf, bcnt, src);
                        }
                        if bcnt >= 32 && fi + 4 <= cnt {
                            s_buf[fi] = (bbuf >> 56) as! u8;
                            s_buf[fi + 1] = (bbuf >> 48) as! u8;
                            s_buf[fi + 2] = (bbuf >> 40) as! u8;
                            s_buf[fi + 3] = (bbuf >> 32) as! u8;
                            bbuf <<= 32;
                            bcnt -= 32;
                            fi += 4;
                        } else {
                            guard bcnt >= 8 else { return CodecError.CorruptedBitstream; }
                            s_buf[fi] = (bbuf >> 56) as! u8;
                            bbuf <<= 8;
                            bcnt -= 8;
                            fi += 1;
                        }
                    }
                    br.byte_pos = bpos;
                    br.bit_buf = bbuf;
                    br.bit_count = bcnt;
                    dec.sbr.scratch.stage_len[n_staged] = cnt as! u16;
                    dec.sbr.scratch.stage_ch[n_staged] = cb as! u8;
                    dec.sbr.scratch.stage_cpe[n_staged] = last_is_cpe;
                    dec.sbr.scratch.stage_elem[n_staged] = last_elem_idx as! u8;
                    ch_work_local[cb] = n_staged as! i8;
                    ch_sub_local[cb] = 0;
                    if last_is_cpe {
                        ch_work_local[cb + 1] = n_staged as! i8;
                        ch_sub_local[cb + 1] = 1;
                    }
                    last_elem_claimed = true;
                    stage_off += cnt;
                    n_staged += 1;
                } else {
                    for _ in 1..cnt {
                        let _, ok_bi = br.read_u32(src, 8);
                        guard ok_bi else { return CodecError.CorruptedBitstream; }
                    }
                }
            }
        } else {
            return CodecError.UnsupportedChannelLayout;
        }
    }

    guard ch_decoded >= 1 && ch_decoded <= AAC_MAX_CHANNELS else {
        return CodecError.UnsupportedChannelLayout;
    }
    let nch: i64 = if cur_channels > 0 { cur_channels } else { ch_decoded };
    guard ch_decoded == nch else { return CodecError.UnsupportedChannelLayout; }

    guard n_staged >= 0 && n_staged <= AAC_SBR_MAX_ELEM else { return CodecError.CorruptedBitstream; }
    guard cur_sr_idx >= 0 && cur_sr_idx < 13 else { return CodecError.InvalidHeader; }
    let has_sbr_this_blk = !dec.sbr_explicit_off && (n_staged > 0 || (!reset_on_commit && dec.sbr_present));
    let allow_ps_this_blk = !dec.ps_explicit_off && nch == 1;
    dec.sbr.ps.work.seen = false;
    if n_staged > 0 {
        guard cur_sr_idx < 12 else { return CodecError.InvalidHeader; }
        let sbr_fs_parse: u32 = if !reset_on_commit && dec.sbr_sample_rate > 0 {
            dec.sbr_sample_rate
        } else {
            AAC_SAMPLE_RATES[cur_sr_idx] * 2
        };
        var parse_off: i64 = 0;
        for s in n_staged {
            let slen: i64 = dec.sbr.scratch.stage_len[s];
            let serr = sbr_parse_staged_element(
                dec.sbr, s, parse_off, slen, sbr_fs_parse, num_slots,
                reset_on_commit, allow_ps_this_blk,
            );
            if !serr.ok() { return serr; }
            parse_off += slen;
        }
    }

    let has_ps_this_blk = has_sbr_this_blk && allow_ps_this_blk &&
                          (dec.sbr.ps.work.seen || (!reset_on_commit && (dec.ps_present || dec.sbr.ps.has_header)));
    let out_ch:      i64 = if has_ps_this_blk { 2 } else if dec.downmix_stereo && nch > 2 { 2 } else { nch };
    let out_samples: i64 = if has_sbr_this_blk { sbr_samples } else { core_samples };
    let blk_req:     i64 = if rem_blocks > 0 { rem_blocks } else { 1 };
    guard out_pcm.len >= blk_req * out_samples * out_ch else { return CodecError.OutputBufferTooSmall; }

    // Commit point: all parsing, SBR validation, and output capacity checks passed.
    if reset_on_commit {
        dec.reset();
    }
    dec.overlap_dirty = true;
    dec.pns_rng = rng;
    dec.sr_idx = cur_sr_idx;
    dec.core_sample_rate = AAC_SAMPLE_RATES[cur_sr_idx];
    if has_sbr_this_blk {
        dec.sbr_present = true;
        if (nch as! u8) > dec.sbr_ch_dirty {
            dec.sbr_ch_dirty = nch as! u8;
        }
        if dec.sbr_sample_rate == 0 || reset_on_commit {
            dec.sbr_sample_rate = dec.core_sample_rate * 2;
            dec.sbr_sr_idx = aac_sr_to_index(dec.sbr_sample_rate);
        }
        dec.sample_rate = dec.sbr_sample_rate;
        dec.samples_per_frame = sbr_samples;
        for s in n_staged {
            let ei: i64 = dec.sbr.work[s].elem_idx;
            if dec.sbr.work[s].has_new_hdr && ei >= 0 && ei < AAC_SBR_MAX_ELEM {
                dec.sbr.elem[ei].has_hdr = true;
                dec.sbr.elem[ei].hdr = dec.sbr.work[s].hdr;
                dec.sbr.elem[ei].tbls = dec.sbr.work[s].tbls;
            }
        }
        if has_ps_this_blk {
            dec.ps_present = true;
            dec.ps_dirty = true;
            ps_commit_work(dec.sbr.ps, num_slots);
        }
        dec.sbr.scratch.stage_cnt = n_staged as! u8;
        for c in AAC_MAX_CHANNELS {
            dec.sbr.scratch.ch_work[c] = ch_work_local[c];
            dec.sbr.scratch.ch_sub[c] = ch_sub_local[c];
        }
    } else {
        dec.sample_rate = dec.core_sample_rate;
        dec.samples_per_frame = core_samples;
    }
    dec.raw_channels = nch as! u8;
    dec.channels = out_ch as! u8;
    if cur_ch_cfg > 0 {
        dec.channel_config = cur_ch_cfg;
    }
    if has_pce_map {
        for c in AAC_MAX_CHANNELS {
            dec.ch_map[c] = pce_map[c];
        }
        dec.has_asc_pce = false;
    } else if cur_ch_cfg > 0 {
        aac_fill_ch_map(cur_ch_cfg, dec.ch_map[..]);
        dec.has_asc_pce = false;
    } else if !dec.has_asc_pce && (reset_on_commit || dec.frames_seen == 0) {
        aac_fill_ch_map(nch as! u8, dec.ch_map[..]);
    }

    if out_ch != nch && !has_ps_this_blk {
        aac_zero_f32(out_pcm, out_samples * 2);
        for c in nch {
            let s_off = c * AAC_FRAME_SAMPLES;
            let pcm_ch: i64 = dec.ch_map[c];
            aac_window_overlap_channel(
                dec.chan_spec[s_off..s_off + AAC_FRAME_SAMPLES],
                is_960, dec.chan_wseq[c], dec.chan_wshp[c], dec.prev_win_shape[c],
                dec.work_re[..], dec.work_im[..], dec.time_buf[..],
                dec.overlap[s_off..s_off + AAC_FRAME_SAMPLES],
                dec.core_pcm[..], 0, 1, chan_max_nz[c],
            );
            dec.prev_win_shape[c] = dec.chan_wshp[c];
            let g = aac_downmix_gains(nch, pcm_ch);
            if has_sbr_this_blk {
                let w_idx: i64 = dec.sbr.scratch.ch_work[c];
                let sub_i: i64 = dec.sbr.scratch.ch_sub[c];
                let has_w = w_idx >= 0 && w_idx < n_staged && !dec.chan_is_lfe[c];
                let use_w = if has_w { w_idx } else { 0 };
                guard use_w >= 0 && use_w < AAC_SBR_MAX_ELEM else { return CodecError.CorruptedBitstream; }
                sbr_process_channel(
                    dec.sbr.ch[c], dec.sbr.ps, dec.sbr.scratch, dec.sbr.work[use_w],
                    sub_i, has_w, false, num_slots, dec.core_pcm[..], dec.time_buf[..], 0, 1,
                );
                aac_accum_downmix(dec.time_buf[..], out_pcm, sbr_samples, g.l, g.r);
            } else {
                aac_accum_downmix(dec.core_pcm[..], out_pcm, core_samples, g.l, g.r);
            }
        }
    } else if has_sbr_this_blk {
        for c in nch {
            let s_off = c * AAC_FRAME_SAMPLES;
            let pcm_ch: i64 = dec.ch_map[c];
            aac_window_overlap_channel(
                dec.chan_spec[s_off..s_off + AAC_FRAME_SAMPLES],
                is_960, dec.chan_wseq[c], dec.chan_wshp[c], dec.prev_win_shape[c],
                dec.work_re[..], dec.work_im[..], dec.time_buf[..],
                dec.overlap[s_off..s_off + AAC_FRAME_SAMPLES],
                dec.core_pcm[..], 0, 1, chan_max_nz[c],
            );
            dec.prev_win_shape[c] = dec.chan_wshp[c];
            let w_idx: i64 = dec.sbr.scratch.ch_work[c];
            let sub_i: i64 = dec.sbr.scratch.ch_sub[c];
            let has_w = w_idx >= 0 && w_idx < n_staged && !dec.chan_is_lfe[c];
            let use_w = if has_w { w_idx } else { 0 };
            guard use_w >= 0 && use_w < AAC_SBR_MAX_ELEM else { return CodecError.CorruptedBitstream; }
            sbr_process_channel(
                dec.sbr.ch[c], dec.sbr.ps, dec.sbr.scratch, dec.sbr.work[use_w],
                sub_i, has_w, has_ps_this_blk && c == 0, num_slots,
                dec.core_pcm[..], out_pcm, pcm_ch, out_ch,
            );
        }
    } else if nch == 6 && out_ch == 6 && !is_960 {
        var slot_src:  i64[6] = [0, 1, 2, 3, 4, 5];
        var used_mask: u32    = 0;
        var map_ok = true;
        for c in 6 {
            let dst_ch: i64 = dec.ch_map[c];
            if dst_ch < 0 || dst_ch >= 6 {
                map_ok = false;
                break;
            }
            let bit = (1 as u32) << (dst_ch as! u32);
            if (used_mask & bit) != 0 {
                map_ok = false;
                break;
            }
            used_mask |= bit;
            slot_src[dst_ch] = c;
        }
        if map_ok {
            let can_batch4 = dec.chan_wseq[1] == AAC_WIN_ONLY_LONG && dec.chan_wseq[2] == AAC_WIN_ONLY_LONG &&
                dec.chan_wseq[3] == AAC_WIN_ONLY_LONG && dec.chan_wseq[4] == AAC_WIN_ONLY_LONG &&
                chan_max_nz[1] > 16 && chan_max_nz[2] > 16 && chan_max_nz[3] > 16 && chan_max_nz[4] > 16 &&
                dec.prev_win_shape[1] == dec.prev_win_shape[2] &&
                dec.prev_win_shape[1] == dec.prev_win_shape[3] &&
                dec.prev_win_shape[1] == dec.prev_win_shape[4] &&
                dec.chan_wshp[1] == dec.chan_wshp[2] &&
                dec.chan_wshp[1] == dec.chan_wshp[3] &&
                dec.chan_wshp[1] == dec.chan_wshp[4];
            if can_batch4 {
                let lwin_prev4 = if dec.prev_win_shape[1] != 0 { AAC_KBD_1024_SC[..] } else { AAC_SINE_1024_SC[..] };
                let lwin_cur4 = if dec.chan_wshp[1] != 0 { AAC_KBD_1024_SC_REV[..] } else { AAC_SINE_1024_SC_REV[..] };
                aac_imdct_2048_ola_inplace_4ch(
                    dec.chan_spec[1024..2048],
                    dec.chan_spec[2048..3072],
                    dec.chan_spec[3072..4096],
                    dec.chan_spec[4096..5120],
                    dec.overlap[1024..2048],
                    dec.overlap[2048..3072],
                    dec.overlap[3072..4096],
                    dec.overlap[4096..5120],
                    lwin_prev4,
                    lwin_cur4,
                    dec.time_buf[0..4096],
                );
                dec.prev_win_shape[1] = dec.chan_wshp[1];
                dec.prev_win_shape[2] = dec.chan_wshp[2];
                dec.prev_win_shape[3] = dec.chan_wshp[3];
                dec.prev_win_shape[4] = dec.chan_wshp[4];
            }
            for c in 6 {
                if can_batch4 && c >= 1 && c <= 4 {
                    continue;
                }
                let s_off = c * AAC_FRAME_SAMPLES;
                let buf = dec.chan_spec[s_off..s_off + AAC_FRAME_SAMPLES];
                let ovl = dec.overlap[s_off..s_off + AAC_FRAME_SAMPLES];
                if dec.chan_wseq[c] == AAC_WIN_ONLY_LONG {
                    if chan_max_nz[c] == 0 {
                        buf.copy_from(ovl);
                        for i in 1024 {
                            ovl[i] = 0.0;
                        }
                    } else {
                        let lwin_prev = if dec.prev_win_shape[c] != 0 { AAC_KBD_1024_SC[..] } else { AAC_SINE_1024_SC[..] };
                        let lwin_cur_rev = if dec.chan_wshp[c] != 0 { AAC_KBD_1024_SC_REV[..] } else { AAC_SINE_1024_SC_REV[..] };
                        aac_imdct_2048_ola_inplace(
                            buf, dec.work_re[..], dec.work_im[..], lwin_prev, lwin_cur_rev, ovl, chan_max_nz[c],
                        );
                    }
                } else {
                    aac_window_overlap_channel(
                        buf, false, dec.chan_wseq[c], dec.chan_wshp[c], dec.prev_win_shape[c],
                        dec.work_re[..], dec.work_im[..], dec.time_buf[..],
                        ovl, dec.core_pcm[..], 0, 1, chan_max_nz[c],
                    );
                    buf.copy_from(dec.core_pcm[0..AAC_FRAME_SAMPLES]);
                }
                dec.prev_win_shape[c] = dec.chan_wshp[c];
            }
            let c0 = slot_src[0];
            let c1 = slot_src[1];
            let c2 = slot_src[2];
            let c3 = slot_src[3];
            let c4 = slot_src[4];
            let c5 = slot_src[5];
            guard c0 >= 0 && c0 < 6 && c1 >= 0 && c1 < 6 && c2 >= 0 && c2 < 6 &&
                  c3 >= 0 && c3 < 6 && c4 >= 0 && c4 < 6 && c5 >= 0 && c5 < 6 else {
                return CodecError.UnsupportedChannelLayout;
            }
            let o0 = c0 * AAC_FRAME_SAMPLES;
            let o1 = c1 * AAC_FRAME_SAMPLES;
            let o2 = c2 * AAC_FRAME_SAMPLES;
            let o3 = c3 * AAC_FRAME_SAMPLES;
            let o4 = c4 * AAC_FRAME_SAMPLES;
            let o5 = c5 * AAC_FRAME_SAMPLES;
            aac_interleave_6ch(
                dec.chan_spec[o0..o0 + AAC_FRAME_SAMPLES],
                dec.chan_spec[o1..o1 + AAC_FRAME_SAMPLES],
                dec.chan_spec[o2..o2 + AAC_FRAME_SAMPLES],
                dec.chan_spec[o3..o3 + AAC_FRAME_SAMPLES],
                dec.chan_spec[o4..o4 + AAC_FRAME_SAMPLES],
                dec.chan_spec[o5..o5 + AAC_FRAME_SAMPLES],
                out_pcm,
            );
        } else {
            for c in nch {
                let s_off = c * AAC_FRAME_SAMPLES;
                let pcm_ch: i64 = dec.ch_map[c];
                aac_window_overlap_channel(
                    dec.chan_spec[s_off..s_off + AAC_FRAME_SAMPLES],
                    is_960, dec.chan_wseq[c], dec.chan_wshp[c], dec.prev_win_shape[c],
                    dec.work_re[..], dec.work_im[..], dec.time_buf[..],
                    dec.overlap[s_off..s_off + AAC_FRAME_SAMPLES],
                    out_pcm, pcm_ch, out_ch, chan_max_nz[c],
                );
                dec.prev_win_shape[c] = dec.chan_wshp[c];
            }
        }
    } else if nch == 2 && out_ch == 2 && !is_960 &&
              ((dec.ch_map[0] == 0 && dec.ch_map[1] == 1) || (dec.ch_map[0] == 1 && dec.ch_map[1] == 0)) {
        for c in 2 {
            let s_off = c * AAC_FRAME_SAMPLES;
            let buf = dec.chan_spec[s_off..s_off + AAC_FRAME_SAMPLES];
            let ovl = dec.overlap[s_off..s_off + AAC_FRAME_SAMPLES];
            if dec.chan_wseq[c] == AAC_WIN_ONLY_LONG {
                if chan_max_nz[c] == 0 {
                    buf.copy_from(ovl);
                    aac_zero_f32(ovl, AAC_FRAME_SAMPLES);
                } else {
                    let lwin_prev = if dec.prev_win_shape[c] != 0 { AAC_KBD_1024_SC[..] } else { AAC_SINE_1024_SC[..] };
                    let lwin_cur_rev = if dec.chan_wshp[c] != 0 { AAC_KBD_1024_SC_REV[..] } else { AAC_SINE_1024_SC_REV[..] };
                    aac_imdct_2048_ola_inplace(
                        buf, dec.work_re[..], dec.work_im[..], lwin_prev, lwin_cur_rev, ovl, chan_max_nz[c],
                    );
                }
            } else {
                aac_window_overlap_channel(
                    buf, false, dec.chan_wseq[c], dec.chan_wshp[c], dec.prev_win_shape[c],
                    dec.work_re[..], dec.work_im[..], dec.time_buf[..],
                    ovl, dec.core_pcm[..], 0, 1, chan_max_nz[c],
                );
                buf.copy_from(dec.core_pcm[0..AAC_FRAME_SAMPLES]);
            }
            dec.prev_win_shape[c] = dec.chan_wshp[c];
        }
        let l_off: i64 = if dec.ch_map[0] == 0 { 0 } else { AAC_FRAME_SAMPLES };
        let r_off: i64 = AAC_FRAME_SAMPLES - l_off;
        aac_interleave_2ch(
            dec.chan_spec[l_off..l_off + AAC_FRAME_SAMPLES],
            dec.chan_spec[r_off..r_off + AAC_FRAME_SAMPLES],
            out_pcm,
        );
    } else {
        for c in nch {
            let s_off = c * AAC_FRAME_SAMPLES;
            let pcm_ch: i64 = dec.ch_map[c];
            aac_window_overlap_channel(
                dec.chan_spec[s_off..s_off + AAC_FRAME_SAMPLES],
                is_960, dec.chan_wseq[c], dec.chan_wshp[c], dec.prev_win_shape[c],
                dec.work_re[..], dec.work_im[..], dec.time_buf[..],
                dec.overlap[s_off..s_off + AAC_FRAME_SAMPLES],
                out_pcm, pcm_ch, out_ch, chan_max_nz[c],
            );
            dec.prev_win_shape[c] = dec.chan_wshp[c];
        }
    }

    dec.frames_seen += 1;
    return CodecError.None;
}

// Decodes one raw AAC-LC / HE-AAC `raw_data_block` access unit (e.g. MP4/M4A `mdat` sample) into interleaved `out_pcm`.
// Caller must have initialized `dec` via `dec.init_raw_asc(asc)` first.
//
// Example:
//   let res = dec.decode_raw_block(mp4_sample, pcm_buf);
fn decode_raw_block(dec: AacDecoder&, frame: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    guard dec.initialized else { return DecodeResult { err: CodecError.InvalidHeader }; }
    guard frame.len >= 1 else { return DecodeResult { err: CodecError.NeedMoreInput }; }
    let out_ch: i64 = dec.channels;
    let req_fr: i64 = dec.samples_per_frame;
    if out_ch > 0 && out_pcm.len < req_fr * out_ch {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    var br = BitReader {};
    let err = aac_decode_rdb(
        dec, br, frame, out_pcm, dec.sr_idx, 0, dec.raw_channels, 1, false,
    );
    if !err.ok() {
        return DecodeResult { err: err };
    }
    return DecodeResult {
        bytes_consumed: frame.len,
        frames_written: dec.samples_per_frame,
        err:            CodecError.None,
    };
}

// Parses and decodes one complete ADTS AAC frame (1..4 raw data blocks) into interleaved `out_pcm`.
// Updates stream configuration (including implicit SBR 2x rate) automatically only after frame validation succeeds.
//
// Example:
//   let res = dec.decode_adts_frame(adts_bytes[off..], pcm_buf);
fn decode_adts_frame(dec: AacDecoder&, src: const u8[:], out_pcm: f32[:]) -> DecodeResult {
    let hdr, hdr_err = aac_parse_adts_header(src);
    if !hdr_err.ok() {
        return DecodeResult { err: hdr_err };
    }
    if src.len < hdr.frame_bytes {
        return DecodeResult { err: CodecError.NeedMoreInput };
    }

    let need_reset = !dec.initialized || !dec.is_adts || dec.core_sample_rate != hdr.sample_rate ||
                     (hdr.channels > 0 && dec.raw_channels != hdr.channels);
    let raw_eff: i64 = if hdr.channels > 0 {
        hdr.channels
    } else if !need_reset {
        dec.raw_channels
    } else {
        0
    };
    let eff_ch: i64 = if !need_reset && dec.ps_present && raw_eff == 1 {
        2
    } else if raw_eff > 0 {
        if dec.downmix_stereo && raw_eff > 2 { 2 } else { raw_eff }
    } else {
        0
    };
    let fr_per_blk: i64 = if !need_reset && dec.sbr_present && !dec.sbr_explicit_off { AAC_SBR_FRAME_SAMPLES } else { AAC_FRAME_SAMPLES };
    let min_req = if eff_ch > 0 { hdr.num_raw_blocks * fr_per_blk * eff_ch } else { hdr.num_raw_blocks * fr_per_blk };
    if out_pcm.len < min_req {
        return DecodeResult { err: CodecError.OutputBufferTooSmall };
    }

    guard hdr.frame_bytes <= src.len && hdr.num_raw_blocks >= 1 && hdr.num_raw_blocks <= 4 else {
        return DecodeResult { err: CodecError.InvalidHeader };
    }
    let frame_slice = src[..hdr.frame_bytes];
    if hdr.num_raw_blocks == 1 || hdr.protection_absent {
        var br = BitReader { byte_pos: hdr.header_bytes };
        var total_frames: i64 = 0;
        for b in hdr.num_raw_blocks {
            let cur_sr_idx: i64 = if b == 0 { hdr.sr_idx } else { dec.sr_idx };
            let cur_raw_ch: u8  = if b == 0 { hdr.channels } else { dec.raw_channels };
            let cur_out_ch: i64 = if (!need_reset || b > 0) && dec.ps_present && cur_raw_ch == 1 {
                2
            } else if cur_raw_ch > 0 {
                if dec.downmix_stereo && cur_raw_ch > 2 { 2 } else { cur_raw_ch }
            } else {
                0
            };
            let out_off: i64 = if cur_out_ch > 0 { total_frames * cur_out_ch } else { 0 };
            guard out_off >= 0 && out_off <= out_pcm.len else {
                return DecodeResult { err: CodecError.OutputBufferTooSmall };
            }
            let rem_blks = hdr.num_raw_blocks - b;
            let rerr = aac_decode_rdb(
                dec, br, frame_slice, out_pcm[out_off..],
                cur_sr_idx, hdr.channel_config, cur_raw_ch, rem_blks, b == 0 && need_reset,
            );
            if !rerr.ok() {
                return DecodeResult { err: rerr };
            }
            if b == 0 {
                dec.is_adts = true;
                dec.initialized = true;
                dec.last_header = hdr;
            }
            total_frames += dec.samples_per_frame;
        }
        return DecodeResult {
            bytes_consumed: hdr.frame_bytes,
            frames_written: total_frames,
            err:            CodecError.None,
        };
    }

    // Multiple RDBs with CRC: validate `raw_data_block_position[1..num_rdb]` up front before mutation.
    let num_rdb = hdr.num_raw_blocks - 1;
    var blk_starts: i64[4] = [0; 4];
    var blk_ends:   i64[4] = [0; 4];
    var scan_start: i64    = hdr.header_bytes;
    for b in hdr.num_raw_blocks {
        var scan_end: i64 = hdr.frame_bytes;
        if b < num_rdb {
            scan_end = codec_read_be_u16(frame_slice, 7 + b * 2);
            guard scan_end >= scan_start && scan_end <= hdr.frame_bytes else {
                return DecodeResult { err: CodecError.InvalidHeader };
            }
        }
        blk_starts[b] = scan_start;
        blk_ends[b] = scan_end;
        scan_start = scan_end;
    }

    var total_frames: i64 = 0;
    for b in hdr.num_raw_blocks {
        let cur_sr_idx: i64 = if b == 0 { hdr.sr_idx } else { dec.sr_idx };
        let cur_raw_ch: u8  = if b == 0 { hdr.channels } else { dec.raw_channels };
        let cur_out_ch: i64 = if (!need_reset || b > 0) && dec.ps_present && cur_raw_ch == 1 {
            2
        } else if cur_raw_ch > 0 {
            if dec.downmix_stereo && cur_raw_ch > 2 { 2 } else { cur_raw_ch }
        } else {
            0
        };
        let out_off: i64 = if cur_out_ch > 0 { total_frames * cur_out_ch } else { 0 };
        guard out_off >= 0 && out_off <= out_pcm.len else {
            return DecodeResult { err: CodecError.OutputBufferTooSmall };
        }
        let bs = blk_starts[b];
        let be = blk_ends[b];
        guard bs >= 0 && be >= bs && be <= frame_slice.len else {
            return DecodeResult { err: CodecError.InvalidHeader };
        }
        let rem_blks = hdr.num_raw_blocks - b;
        var br = BitReader {};
        let rerr = aac_decode_rdb(
            dec, br, frame_slice[bs..be], out_pcm[out_off..],
            cur_sr_idx, hdr.channel_config, cur_raw_ch, rem_blks, b == 0 && need_reset,
        );
        if !rerr.ok() {
            return DecodeResult { err: rerr };
        }
        if b == 0 {
            dec.is_adts = true;
            dec.initialized = true;
            dec.last_header = hdr;
        }
        total_frames += dec.samples_per_frame;
    }

    return DecodeResult {
        bytes_consumed: hdr.frame_bytes,
        frames_written: total_frames,
        err:            CodecError.None,
    };
}

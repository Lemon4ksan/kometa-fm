# kometa Benchmarks

Public, reproducible single-threaded decode, container demuxing, streaming pipeline, and DSP throughput benchmarks comparing pure-Goose `kometa` modules (zero heap allocations, zero `libm`, zero C shims, zero hand-written SIMD) against single-threaded `ffmpeg` (C with hand-tuned SSE/AVX2 SIMD).

## Test environment

- Date: 2026-12-25 (HEAD `8988aee`)
- CPU: 12th Gen Intel Core i5-12400F (6 cores / 12 threads, single thread measured, `bench_codecs.py --build --loops 5`; 4.5 GB free RAM at measurement time, 2 light background `goose` processes)
- OS: Windows 11 x86_64
- Pure-Goose compiler: `goose build -O2` (C backend via `gcc` 16.2.0 `-mno-avx` / `clutch` driver)
- Reference baseline: `ffmpeg 9.0.2-full_build-www.gyan.dev` (GCC 16.2.0, `-threads 1 -f null -`)
- Workload: Deterministic musical chords with percussive transients (`50.0` audio seconds for long 10 s fixtures; `loops * 200` passes for short fixtures `ape`, `mpc_sv8`, `he_aac_sbr`, `wma_pro`, `wma_lossless`; `85.3` audio seconds per DSP kernel at 48 kHz), warmed up once before timing.

## Decode and container throughput (37 format variants + 1 pipeline row, single thread)

| Format | Fixture | kometa (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg | Heap allocs |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1,764,078 B) | 8,417.5x RT | 742.42 MS/s | 858.4x RT | 980.6% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3,528,092 B) | 7,678.5x RT | 677.24 MS/s | 1,088.5x RT | 705.4% | 0 |
| `wav_ms_adpcm` | 44.1 kHz stereo MS-ADPCM WAV (446,588 B) | 4,184.4x RT | 369.07 MS/s | 860.1x RT | 486.5% | 0 |
| `wav_ima_adpcm` | 44.1 kHz stereo IMA-ADPCM WAV (444,510 B) | 3,500.3x RT | 308.73 MS/s | 838.2x RT | 417.6% | 0 |
| `aiff_i16` | 44.1 kHz stereo 16-bit BE AIFF (1,764,054 B) | 15,685.3x RT | 1,383.44 MS/s | 807.3x RT | 1,943.0% | 0 |
| `dsd_dsf` | 2.8224 MHz mono DSD64 DSF -> 88.2 kHz (3,530,844 B) | 1,192.2x RT | 105.15 MS/s | 332.1x RT | 359.0% | 0 |
| `dsd128_dsf` | 5.6448 MHz mono DSD128 DSF -> 176.4 kHz (7,057,500 B) | 642.7x RT | 56.68 MS/s | 194.9x RT | 329.7% | 0 |
| `dsd_dff` | 2.8224 MHz mono DSD64 DSDIFF -> 88.2 kHz (3,528,126 B) | 1,037.8x RT | 91.53 MS/s | 280.4x RT | 370.0% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367,285 B) | 1,118.3x RT | 98.63 MS/s | 652.6x RT | 171.4% | 0 |
| `flac_51` | 48 kHz 5.1 16-bit FLAC (1,051,075 B) | 321.2x RT | 92.51 MS/s | 271.9x RT | 118.1% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160,496 B) | 1,024.7x RT | 90.38 MS/s | 652.2x RT | 157.1% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (360,889 B) | 1,070.7x RT | 94.44 MS/s | 643.0x RT | 166.5% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72,154 B) | 982.9x RT | 86.70 MS/s | 648.9x RT | 151.5% | 0 |
| `ogg_vorbis_51` | 48 kHz 5.1 Vorbis I (174,206 B) | 434.7x RT | 125.19 MS/s | 412.4x RT | 105.4% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218,242 B) | 359.0x RT | 34.46 MS/s | 300.5x RT | 119.5% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13,530 B) | 1,080.5x RT | 51.87 MS/s | 409.2x RT | 264.1% | 0 |
| `ogg_opus_51` | 48 kHz 5.1 Ogg Opus (437,495 B) | 199.6x RT | 57.50 MS/s | 114.0x RT | 175.1% | 0 |
| `aac_adts_128k` | 44.1 kHz stereo ADTS AAC-LC 128k (169,858 B) | 2,036.2x RT | 179.60 MS/s | 675.3x RT | 301.5% | 0 |
| `aac_adts_51` | 48 kHz 5.1 ADTS AAC-LC 320k (404,793 B) | 920.1x RT | 264.99 MS/s | 486.3x RT | 189.2% | 0 |
| `mp4_aac_lc` | 44.1 kHz stereo MP4 AAC-LC 128k (169,368 B) | 2,394.4x RT | 211.19 MS/s | 668.0x RT | 358.5% | 0 |
| `he_aac_sbr` | 48 kHz stereo ADTS HE-AAC SBR (979 B) | 1,989.8x RT | 95.51 MS/s | 1,589.0x RT | 125.2% | 0 |
| `mp4_opus` | 48 kHz stereo MP4 Opus 128k (219,582 B) | 557.4x RT | 53.51 MS/s | 290.5x RT | 191.9% | 0 |
| `mp4_flac` | 44.1 kHz stereo MP4 FLAC 16-bit (360,199 B) | 1,345.6x RT | 118.68 MS/s | 606.1x RT | 222.0% | 0 |
| `mp4_alac` | 44.1 kHz stereo MP4 ALAC (1,348,067 B) | 495.2x RT | 43.68 MS/s | 315.5x RT | 157.0% | 0 |
| `ac3` | 48 kHz stereo ATSC A/52 AC-3 192k (240,384 B) | 1,952.5x RT | 187.44 MS/s | 555.7x RT | 351.3% | 0 |
| `ac3_51` | 48 kHz 5.1 ATSC A/52 AC-3 448k (560,896 B) | 848.7x RT | 244.42 MS/s | 424.1x RT | 200.1% | 0 |
| `eac3` | 48 kHz stereo E-AC-3 192k (240,384 B) | 1,887.7x RT | 181.22 MS/s | 386.1x RT | 488.9% | 0 |
| `eac3_51` | 48 kHz 5.1 E-AC-3 448k (560,896 B) | 906.8x RT | 261.17 MS/s | 461.3x RT | 196.6% | 0 |
| `wavpack` | 44.1 kHz stereo WavPack (1,869,622 B) | 528.4x RT | 46.61 MS/s | 218.2x RT | 242.1% | 0 |
| `ape` | 44.1 kHz stereo Monkey's Audio (`MAC ` v3990, 8,232 B) | 1,489.0x RT | 131.33 MS/s | 643.7x RT | 231.3% | 0 |
| `mpc_sv8` | 48 kHz stereo Musepack SV8 (684 B) | 6,825.8x RT | 327.64 MS/s | 3,400.1x RT | 200.8% | 0 |
| `wma_v1` | 44.1 kHz stereo ASF WMAv1 128k (173,302 B) | 2,450.4x RT | 216.12 MS/s | 704.6x RT | 347.7% | 0 |
| `wma_v2` | 44.1 kHz stereo ASF WMAv2 128k (173,342 B) | 2,317.2x RT | 204.37 MS/s | 749.5x RT | 309.2% | 0 |
| `wma_pro` | 44.1 kHz stereo ASF WMA Pro (1,376 B) | 2,950.0x RT | 260.19 MS/s | 1,381.6x RT | 213.5% | 0 |
| `wma_lossless` | 44.1 kHz stereo ASF WMA Lossless (4,421 B) | 1,228.2x RT | 108.33 MS/s | 631.8x RT | 194.4% | 0 |
| `webm_opus` | 48 kHz stereo WebM Opus 128k (220,898 B) | 457.1x RT | 43.88 MS/s | 294.5x RT | 155.2% | 0 |
| `webm_vorbis` | 44.1 kHz stereo WebM Vorbis `-q:a 5` (79,361 B) | 1,715.0x RT | 151.26 MS/s | 610.7x RT | 280.8% | 0 |
| `pipeline_mp4_aac` | `AudioStreamPipeline` 16 KB chunks MP4 AAC (169,368 B) | 1,764.0x RT | 155.59 MS/s | 668.0x RT | 264.1% | 0 |

## DSP and spectral analysis throughput (85.3 audio seconds at 48 kHz)

| Kernel | Audio (s) | Elapsed (ms) | kometa_dsp (x RT) | Throughput | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `fft_wide_2048` | 85.3 | 23.38 | 3,649.7x RT | 175.19 MS/s | 0 |
| `fft_wide_16384` | 85.3 | 32.90 | 2,593.7x RT | 124.50 MS/s | 0 |
| `biquad_stereo` | 85.3 | 34.28 | 2,489.5x RT | 238.99 MS/s | 0 |
| `compressor_stereo` | 85.3 | 45.51 | 1,875.2x RT | 180.02 MS/s | 0 |
| `delay_stereo` | 85.3 | 6.13 | 13,912.0x RT | 1,335.55 MS/s | 0 |
| `stereopanner` | 85.3 | 2.08 | 41,114.6x RT | 3,947.00 MS/s | 0 |
| `waveshaper_4x` | 85.3 | 246.71 | 345.9x RT | 33.20 MS/s | 0 |
| `iir_filter` | 85.3 | 27.61 | 3,090.6x RT | 296.70 MS/s | 0 |

## Optimization highlights

1. **PCM & ADPCM (`wav_i16` 980.6%, `wav_f32` 705.4%, `aiff_i16` 1,943.0%, `wav_ms_adpcm` 486.5%, `wav_ima_adpcm` 417.6%)**: Direct IEEE-754 `binary::f32_of_bits` / `binary::f64_of_bits` bitcasts and vectorized `i16`/`BE-i16` conversion without per-sample branches.
2. **FLAC, ALAC, WavPack & APE (`flac` 171.4%, `flac_51` 118.1%, `mp4_flac` 222.0%, `ogg_flac` 166.5%, `mp4_alac` 157.0%, `wavpack` 242.1%, `ape` 231.3%)**: Register-cached 32-bit bulk-refill Rice/Golomb decoding with inline `clz`, `checkfree` unrolled LPC synthesis, trivial `pivot == 1` & exact `ov == 0` APE bypasses, exact Granlund-Montgomery `APE_RECIP_M/S` reciprocal LUT, deduplicated `ApePredState` (144 B -> 104 B), SWAR byte reversal/CRC-32, and branchless stereo decorrelation.
3. **MP3, Vorbis & Musepack (`mp3_128k` 157.1%, `ogg_vorbis` 151.5%, `ogg_vorbis_51` 105.4%, `webm_vorbis` 280.8%, `mpc_sv8` 200.8%)**: 46-multiply fast IMDCT-36 with zero-subband skip, Lee 80-multiply DCT-II-32 polyphase filterbank, O(1) codebook build with 10-bit Huffman LUT, reciprocal-multiply VQ, 4x-batched radix-2/4 IMDCT/Floor-1, double-buffered half-ring PQMF (`WE/WO/WER/WOR/WO0/WO16`), 1 KB SSE `MPC_DCT32_8_RING` basis, 4-byte `Sv8BitReader` with inline level-1 Huffman LUT, and exact Q2/Q3/Q4 reciprocal multiplies.
4. **Opus CELT & SILK (`ogg_opus_celt` 119.5%, `mp4_opus` 191.9%, `webm_opus` 155.2%, `ogg_opus_silk` 264.1%, `ogg_opus_51` 175.1%)**: 64-bit range coder with `CELT_SUDIV_MUL` in `ec_dec_uint`, backward-gallop `celt_cwrsi_sparse`, exact `celt_isqrt32` (`< 2^24`), paired `celt_mdct_backward`, specialized `celt_haar1` stride-1/2, 2-step Givens recurrence, fused 2/4-pt WHT fast paths, `checkfree` `inline` N=480 Kiss-FFT, and fused TDAC windowing.
5. **AAC-LC & HE-AAC SBR (`aac_adts_128k` 301.5%, `aac_adts_51` 189.2%, `mp4_aac_lc` 358.5%, `he_aac_sbr` 125.2%, `pipeline_mp4_aac` 264.1%)**: Bit-reversed pre-twiddle LUTs, `checkfree inline` 512-pt DIT IFFT, `checkfree` SBR QMF/HF kernels (`sbr_ifft32_cf`, sliding `(x2,x1,x0)` LPC covariance, row-major `E_curr`, wrap-free noise path), dirty-tracked channel/PS resets, `bcnt < 32` Huffman refill, 4-byte `AAC_ID_FIL`, and stereo `aac_interleave_2ch`.
6. **AC-3 / E-AC-3 & WMA v1/v2/Pro/Lossless (`ac3` 351.3%, `ac3_51` 200.1%, `eac3` 488.9%, `eac3_51` 196.6%, `wma_v1` 347.7%, `wma_v2` 309.2%, `wma_pro` 213.5%, `wma_lossless` 194.4%)**: 4-channel AoSoA (`[L, R, C, Ls]`) SSE2 512-pt IMDCT, inline 7-bit Huffman LUT + cached bit-buffer in WMA Pro, `WMA_PRO_POW10_LUT`, unrolled CDLMS/MCLMS lossless loops, zero-call AC-3 leaf mantissa decoder, and quarter-wave LFE IMDCT.
7. **DSD64 / DSD128 (`dsd_dsf` 359.0%, `dsd128_dsf` 329.7%, `dsd_dff` 370.0%)**: Hoisted `DsdHb1Scratch` + 24 KiB transposed `DSD_STAGE0_T` 4-wide SSE2 sliding register-window Stage-0 FIR over unified MSB-first `s0_ring`, feeding the unit-stride HB27/Final-63 FIR chain.
8. **DSP (`fft_wide_2048` 3,649.7x RT, `fft_wide_16384` 2,593.7x RT, `delay_stereo` 13,912.0x RT, `waveshaper_4x` 345.9x RT, `compressor_stereo` 1,875.2x RT, `iir_filter` 3,090.6x RT)**: `FFT_REV8` 256-entry LUT + real-input `N/2` FFT (`max err 3.62e-14`) + `norm_sq` `fft_fast_log2_unit`, block-4 state-space `WaveShaper` `X4` with 32-frame C-stack tile and IEEE NaN/denormal handling, division-free polynomial `log2`/`db_to_lin` in `CompressorStereo`, specialized `order == 3` `IirFilter`, and power-of-two masked `StereoDelayLine`.

## Conformance & golden-vector coverage

- **Differential oracle (`python tools/diff_oracle.py`, release & `--debug`)**: `107/107 PASS` against `ffmpeg 9.0.2`, including elementary decode, container pipelines (`mp4`, `fmp4`, `webm`, `mkv`, `asf`, `ogg`), sample-accurate seeking, and 5.1-to-stereo downmix.
- **Covered edge codecs**: `ape` (`ape_large`, `pipeline_ape_large`, `seek_ape_large`), `mpc` (`mpc_sv7_main`, `mpc_sv8_mono`, `mpc_sv8_stereo`, `pipeline_mpc_sv8_mono`, `seek_mpc_sv8_mono`), `wma_pro`, `wma_lossless`, and `he_aac_sbr` (`sbr_mono_0d_adts`, `sbr_st_crc_adts`, `sbr_51_adts`, `ps_10b_mkv`).

## Reproducing locally

Generate the 10-second deterministic fixtures (requires `ffmpeg` on `PATH`), build the pure-Goose benchmark executable at `-O2`, and run the comparison harness:

```powershell
$env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path
python tools/bench_codecs.py --build --loops 5
```

Run the 107-case differential conformance oracle against `ffmpeg 9.0.2` (both `-O2` release and `-O0 --debug`), the 16-target `wasm32` freestanding check, or the standalone parser/codec/runtime fuzzer:

```powershell
python tools/diff_oracle.py
python tools/diff_oracle.py --debug
python tools/verify_wasm32.py
python tools/fuzz_kometa.py --suite media --mode debug --max-iters 5000
python tools/fuzz_kometa.py --suite runtime --mode debug --max-iters 5000
```

Fixtures are written to `benches/data/` (gitignored) and generated deterministically from synthetic chords and percussive transients so every run encodes identical bitstreams.

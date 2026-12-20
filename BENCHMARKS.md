# kometa Benchmarks

Public, reproducible single-threaded decode, container demuxing, streaming pipeline, and DSP throughput benchmarks comparing pure-Goose `kometa` modules (zero heap allocations, zero `libm`, zero C shims, zero hand-written SIMD) against single-threaded `ffmpeg` (C with hand-tuned SSE/AVX2 SIMD).

## Test environment

- Date: 2026-12-15 (HEAD `6f85fbd`)
- CPU: 12th Gen Intel Core i5-12400F (6 cores / 12 threads, single thread measured, `bench_codecs.py --build --loops 5`)
- OS: Windows 11 x86_64
- Pure-Goose compiler: `goose build -O2` (C backend via `gcc` 16.2.0 `-mno-avx` / `clutch` driver)
- Reference baseline: `ffmpeg 9.0.2-full_build-www.gyan.dev` (GCC 16.2.0, `-threads 1 -f null -`)
- Workload: Deterministic musical chords with percussive transients (`50.0` audio seconds for long 10 s fixtures; `loops * 200` passes for short fixtures `ape`, `mpc_sv8`, `he_aac_sbr`, `wma_pro`, `wma_lossless`; `85.3` audio seconds per DSP kernel at 48 kHz), warmed up once before timing.

## Decode and container throughput (37 format variants + 1 pipeline row, single thread)

| Format | Fixture | kometa (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg | Heap allocs |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1,764,078 B) | 21,297.4x RT | 1,878.43 MS/s | 839.0x RT | 2,538.4% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3,528,092 B) | 10,992.4x RT | 969.53 MS/s | 1,112.5x RT | 988.1% | 0 |
| `wav_ms_adpcm` | 44.1 kHz stereo MS-ADPCM WAV (446,588 B) | 4,749.4x RT | 418.89 MS/s | 839.9x RT | 565.5% | 0 |
| `wav_ima_adpcm` | 44.1 kHz stereo IMA-ADPCM WAV (444,510 B) | 3,538.4x RT | 312.08 MS/s | 883.3x RT | 400.6% | 0 |
| `aiff_i16` | 44.1 kHz stereo 16-bit BE AIFF (1,764,054 B) | 16,692.3x RT | 1,472.26 MS/s | 946.5x RT | 1,763.6% | 0 |
| `dsd_dsf` | 2.8224 MHz mono DSD64 DSF -> 88.2 kHz (3,530,844 B) | 1,443.5x RT | 127.32 MS/s | 372.2x RT | 387.8% | 0 |
| `dsd128_dsf` | 5.6448 MHz mono DSD128 DSF -> 176.4 kHz (7,057,500 B) | 632.9x RT | 55.83 MS/s | 218.0x RT | 290.4% | 0 |
| `dsd_dff` | 2.8224 MHz mono DSD64 DSDIFF -> 88.2 kHz (3,528,126 B) | 1,151.5x RT | 101.56 MS/s | 441.6x RT | 260.7% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367,285 B) | 1,482.7x RT | 130.78 MS/s | 628.3x RT | 236.0% | 0 |
| `flac_51` | 48 kHz 5.1 16-bit FLAC (1,051,075 B) | 461.7x RT | 132.97 MS/s | 309.0x RT | 149.4% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160,496 B) | 1,381.8x RT | 121.88 MS/s | 491.3x RT | 281.2% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (360,889 B) | 1,482.5x RT | 130.75 MS/s | 647.4x RT | 229.0% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72,154 B) | 1,407.7x RT | 124.15 MS/s | 636.9x RT | 221.0% | 0 |
| `ogg_vorbis_51` | 48 kHz 5.1 Vorbis I (174,206 B) | 653.4x RT | 188.17 MS/s | 456.2x RT | 143.2% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218,242 B) | 458.9x RT | 44.06 MS/s | 307.3x RT | 149.3% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13,530 B) | 1,727.3x RT | 82.91 MS/s | 640.4x RT | 269.7% | 0 |
| `ogg_opus_51` | 48 kHz 5.1 Ogg Opus (437,495 B) | 165.4x RT | 47.64 MS/s | 162.4x RT | 101.9% | 0 |
| `aac_adts_128k` | 44.1 kHz stereo ADTS AAC-LC 128k (169,858 B) | 2,157.1x RT | 190.26 MS/s | 776.0x RT | 278.0% | 0 |
| `aac_adts_51` | 48 kHz 5.1 ADTS AAC-LC 320k (404,793 B) | 777.0x RT | 223.77 MS/s | 567.0x RT | 137.0% | 0 |
| `mp4_aac_lc` | 44.1 kHz stereo MP4 AAC-LC 128k (169,368 B) | 2,107.0x RT | 185.84 MS/s | 787.6x RT | 267.5% | 0 |
| `he_aac_sbr` | 48 kHz stereo ADTS HE-AAC SBR (979 B) | 1,951.1x RT | 93.65 MS/s | 1,562.2x RT | 124.9% | 0 |
| `mp4_opus` | 48 kHz stereo MP4 Opus 128k (219,582 B) | 377.6x RT | 36.25 MS/s | 332.6x RT | 113.6% | 0 |
| `mp4_flac` | 44.1 kHz stereo MP4 FLAC 16-bit (360,199 B) | 1,616.9x RT | 142.61 MS/s | 685.1x RT | 236.0% | 0 |
| `mp4_alac` | 44.1 kHz stereo MP4 ALAC (1,348,067 B) | 504.7x RT | 44.51 MS/s | 304.4x RT | 165.8% | 0 |
| `ac3` | 48 kHz stereo ATSC A/52 AC-3 192k (240,384 B) | 1,624.0x RT | 155.91 MS/s | 741.8x RT | 218.9% | 0 |
| `ac3_51` | 48 kHz 5.1 ATSC A/52 AC-3 448k (560,896 B) | 916.5x RT | 263.95 MS/s | 540.8x RT | 169.5% | 0 |
| `eac3` | 48 kHz stereo E-AC-3 192k (240,384 B) | 2,102.5x RT | 201.84 MS/s | 715.4x RT | 293.9% | 0 |
| `eac3_51` | 48 kHz 5.1 E-AC-3 448k (560,896 B) | 954.8x RT | 274.97 MS/s | 559.2x RT | 170.7% | 0 |
| `wavpack` | 44.1 kHz stereo WavPack (1,869,622 B) | 577.0x RT | 50.89 MS/s | 350.1x RT | 164.8% | 0 |
| `ape` | 44.1 kHz stereo Monkey's Audio (`MAC ` v3990, 8,232 B) | 795.3x RT | 70.15 MS/s | 802.3x RT | 99.1% | 0 |
| `mpc_sv8` | 48 kHz stereo Musepack SV8 (684 B) | 3,800.3x RT | 182.41 MS/s | 3,796.2x RT | 100.1% | 0 |
| `wma_v1` | 44.1 kHz stereo ASF WMAv1 128k (173,302 B) | 2,913.7x RT | 256.98 MS/s | 899.1x RT | 324.1% | 0 |
| `wma_v2` | 44.1 kHz stereo ASF WMAv2 128k (173,342 B) | 2,705.5x RT | 238.63 MS/s | 805.8x RT | 335.8% | 0 |
| `wma_pro` | 44.1 kHz stereo ASF WMA Pro (1,376 B) | 3,145.0x RT | 277.39 MS/s | 1,404.2x RT | 224.0% | 0 |
| `wma_lossless` | 44.1 kHz stereo ASF WMA Lossless (4,421 B) | 1,296.6x RT | 114.36 MS/s | 693.2x RT | 187.0% | 0 |
| `webm_opus` | 48 kHz stereo WebM Opus 128k (220,898 B) | 461.1x RT | 44.26 MS/s | 269.9x RT | 170.8% | 0 |
| `webm_vorbis` | 44.1 kHz stereo WebM Vorbis `-q:a 5` (79,361 B) | 1,565.8x RT | 138.10 MS/s | 700.2x RT | 223.6% | 0 |
| `pipeline_mp4_aac` | `AudioStreamPipeline` 16 KB chunks MP4 AAC (169,368 B) | 2,093.7x RT | 184.67 MS/s | 787.6x RT | 265.8% | 0 |

## DSP and spectral analysis throughput (85.3 audio seconds at 48 kHz)

| Kernel | Audio (s) | Elapsed (ms) | kometa_dsp (x RT) | Throughput | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `fft_wide_2048` | 85.3 | 132.16 | 645.7x RT | 30.99 MS/s | 0 |
| `fft_wide_16384` | 85.3 | 193.64 | 440.7x RT | 21.15 MS/s | 0 |
| `biquad_stereo` | 85.3 | 32.99 | 2,586.5x RT | 248.30 MS/s | 0 |
| `compressor_stereo` | 85.3 | 87.21 | 978.5x RT | 93.94 MS/s | 0 |
| `delay_stereo` | 85.3 | 19.21 | 4,442.6x RT | 430.67 MS/s | 0 |
| `stereopanner` | 85.3 | 1.27 | 66,928.1x RT | 6,425.10 MS/s | 0 |
| `waveshaper_4x` | 85.3 | 506.04 | 168.6x RT | 16.19 MS/s | 0 |
| `iir_filter` | 85.3 | 43.85 | 1,945.8x RT | 186.80 MS/s | 0 |

## Optimization highlights

1. **PCM & ADPCM (`wav_i16` 2,538.4%, `wav_f32` 988.1%, `aiff_i16` 1,763.6%, `wav_ms_adpcm` 565.5%, `wav_ima_adpcm` 400.6%)**: Direct IEEE-754 `binary::f32_of_bits` / `binary::f64_of_bits` bitcasts and vectorized `i16`/`BE-i16` conversion without per-sample branches.
2. **FLAC, ALAC, WavPack & APE (`flac` 236.0%, `flac_51` 149.4%, `mp4_flac` 236.0%, `ogg_flac` 229.0%, `mp4_alac` 165.8%, `wavpack` 164.8%, `ape` 99.1%)**: Register-cached 32-bit bulk-refill Rice/Golomb decoding with inline `clz`, `checkfree` unrolled LPC synthesis, register-cached APE range coder + 256-entry symbol hint LUT at 0 kept BCE lines, SWAR byte reversal/CRC-32, and branchless stereo decorrelation.
3. **MP3, Vorbis & Musepack (`mp3_128k` 281.2%, `ogg_vorbis` 221.0%, `ogg_vorbis_51` 143.2%, `webm_vorbis` 223.6%, `mpc_sv8` 100.1%)**: 46-multiply fast IMDCT-36 with zero-subband skip, Lee 80-multiply DCT-II-32 polyphase filterbank, O(1) codebook build with 10-bit Huffman LUT, reciprocal-multiply VQ, and 4x-batched radix-2/4 IMDCT/Floor-1.
4. **Opus CELT & SILK (`ogg_opus_celt` 149.3%, `mp4_opus` 113.6%, `webm_opus` 170.8%, `ogg_opus_silk` 269.7%, `ogg_opus_51` 101.9%)**: 64-bit range coder, branchless CELT PVQ/math LUTs and closed-form `n=2/3` PVQ, `checkfree` `inline` N=480 single-buffer Kiss-FFT, fused TDAC windowing into postfilter memory, and `f32` Newton-Raphson `rsqrt`.
5. **AAC-LC & HE-AAC SBR (`aac_adts_128k` 278.0%, `aac_adts_51` 137.0%, `mp4_aac_lc` 267.5%, `he_aac_sbr` 124.9%, `pipeline_mp4_aac` 265.8%)**: Bit-reversed pre-twiddle LUTs, `checkfree inline` 512-pt DIT IFFT, 32-pt DCT-IV/DST-IV SBR QMF synthesis + power-of-2 ring histories (`v_syn`/`x_ana`), sparse-spectrum LFE skip, and single-pass section/Huffman refill.
6. **AC-3 / E-AC-3 & WMA v1/v2/Pro/Lossless (`ac3` 218.9%, `ac3_51` 169.5%, `eac3` 293.9%, `eac3_51` 170.7%, `wma_v1` 324.1%, `wma_v2` 335.8%, `wma_pro` 224.0%, `wma_lossless` 187.0%)**: 4-channel AoSoA (`[L, R, C, Ls]`) SSE2 512-pt IMDCT, inline 7-bit Huffman LUT + cached bit-buffer in WMA Pro, `WMA_PRO_POW10_LUT`, unrolled CDLMS/MCLMS lossless loops, zero-call AC-3 leaf mantissa decoder, and quarter-wave LFE IMDCT.
7. **DSD64 / DSD128 (`dsd_dsf` 387.8%, `dsd128_dsf` 290.4%, `dsd_dff` 260.7%)**: Hoisted `DsdHb1Scratch` + 24 KiB transposed `DSD_STAGE0_T` 4-wide SSE2 sliding register-window Stage-0 FIR over unified MSB-first `s0_ring`, feeding the unit-stride HB27/Final-63 FIR chain.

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

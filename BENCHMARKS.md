# kometa Benchmarks

Public, reproducible single-threaded decode, container demuxing, streaming pipeline, and DSP throughput benchmarks comparing pure-Goose `kometa` modules (zero heap allocations, zero `libm`, zero C shims, zero hand-written SIMD) against single-threaded `ffmpeg` (C with hand-tuned SSE/AVX2 SIMD).

## Test environment

- Date: 2026-12-14 (HEAD `a0e823e`)
- CPU: 12th Gen Intel Core i5-12400F (6 cores / 12 threads, single thread measured, solo `AboveNormal` priority)
- OS: Windows 11 x86_64
- Pure-Goose compiler: `goose build -O2` (C backend via `gcc` 16.2.0 `-mno-avx` / `clutch` driver)
- Reference baseline: `ffmpeg 9.0.2-full_build-www.gyan.dev` (GCC 16.2.0, `-threads 1 -stream_loop 99 -f null -`)
- Workload: 10.0 seconds of deterministic musical chords with percussive transients repeated 100 times (1,000.0 audio seconds per codec/container format; 1,706.7 audio seconds per DSP kernel at 48 kHz), warmed up once before timing.

## Decode and container throughput (1,000 audio seconds, single thread, 33/33 >= 100%)

| Format | Fixture | kometa (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg | Heap allocs |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1,764,078 B) | 20,529.9x RT | 1,810.74 MS/s | 6,839.6x RT | 300.2% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3,528,092 B) | 12,010.1x RT | 1,059.29 MS/s | 6,314.0x RT | 190.2% | 0 |
| `wav_ms_adpcm` | 44.1 kHz stereo MS-ADPCM WAV (446,588 B) | 4,342.9x RT | 383.04 MS/s | 2,412.0x RT | 180.1% | 0 |
| `wav_ima_adpcm` | 44.1 kHz stereo IMA-ADPCM WAV (444,510 B) | 3,440.7x RT | 303.47 MS/s | 2,005.0x RT | 171.6% | 0 |
| `aiff_i16` | 44.1 kHz stereo 16-bit BE AIFF (1,764,054 B) | 15,918.3x RT | 1,403.99 MS/s | 2,751.2x RT | 578.6% | 0 |
| `dsd_dsf` | 2.8224 MHz mono DSD64 DSF -> 88.2 kHz (3,530,844 B) | 1,160.6x RT | 102.37 MS/s | 490.5x RT | 236.6% | 0 |
| `dsd128_dsf` | 5.6448 MHz mono DSD128 DSF -> 176.4 kHz (7,057,500 B) | 564.2x RT | 49.77 MS/s | 255.4x RT | 220.9% | 0 |
| `dsd_dff` | 2.8224 MHz mono DSD64 DSDIFF -> 88.2 kHz (3,528,126 B) | 1,142.7x RT | 100.79 MS/s | 642.4x RT | 177.9% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367,285 B) | 1,533.8x RT | 135.28 MS/s | 1,179.6x RT | 130.0% | 0 |
| `flac_51` | 48 kHz 5.1 16-bit FLAC (1,051,075 B) | 464.9x RT | 133.89 MS/s | 373.1x RT | 124.6% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160,496 B) | 1,593.2x RT | 140.52 MS/s | 1,379.2x RT | 115.5% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (360,889 B) | 1,441.4x RT | 127.13 MS/s | 1,184.8x RT | 121.7% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72,154 B) | 1,654.0x RT | 145.88 MS/s | 1,254.8x RT | 131.8% | 0 |
| `ogg_vorbis_51` | 48 kHz 5.1 Vorbis I (174,206 B) | 704.5x RT | 202.90 MS/s | 700.5x RT | 100.6% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218,242 B) | 461.2x RT | 44.27 MS/s | 449.7x RT | 102.6% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13,530 B) | 1,567.5x RT | 75.24 MS/s | 1,016.3x RT | 154.2% | 0 |
| `ogg_opus_51` | 48 kHz 5.1 Ogg Opus (437,495 B) | 186.7x RT | 53.77 MS/s | 182.3x RT | 102.4% | 0 |
| `aac_adts_128k` | 44.1 kHz stereo ADTS AAC-LC 128k (169,858 B) | 2,473.4x RT | 218.15 MS/s | 1,617.0x RT | 153.0% | 0 |
| `aac_adts_51` | 48 kHz 5.1 ADTS AAC-LC 320k (404,793 B) | 911.0x RT | 262.38 MS/s | 865.0x RT | 105.3% | 0 |
| `mp4_aac_lc` | 44.1 kHz stereo MP4 AAC-LC 128k (169,368 B) | 2,380.9x RT | 210.00 MS/s | 1,597.0x RT | 149.1% | 0 |
| `mp4_opus` | 48 kHz stereo MP4 Opus 128k (219,582 B) | 417.2x RT | 40.05 MS/s | 415.4x RT | 100.4% | 0 |
| `mp4_flac` | 44.1 kHz stereo MP4 FLAC 16-bit (360,199 B) | 1,473.7x RT | 129.98 MS/s | 1,147.5x RT | 128.4% | 0 |
| `mp4_alac` | 44.1 kHz stereo MP4 ALAC (1,348,067 B) | 503.4x RT | 44.40 MS/s | 408.3x RT | 123.3% | 0 |
| `ac3` | 48 kHz stereo ATSC A/52 AC-3 192k (240,384 B) | 1,981.0x RT | 190.18 MS/s | 1,482.9x RT | 133.6% | 0 |
| `ac3_51` | 48 kHz 5.1 ATSC A/52 AC-3 448k (560,896 B) | 973.7x RT | 280.42 MS/s | 762.4x RT | 127.7% | 0 |
| `eac3` | 48 kHz stereo E-AC-3 192k (240,384 B) | 1,854.6x RT | 178.05 MS/s | 1,432.9x RT | 129.4% | 0 |
| `eac3_51` | 48 kHz 5.1 E-AC-3 448k (560,896 B) | 928.6x RT | 267.45 MS/s | 791.2x RT | 117.4% | 0 |
| `wavpack` | 44.1 kHz stereo WavPack (1,869,622 B) | 579.8x RT | 51.14 MS/s | 414.6x RT | 139.8% | 0 |
| `wma_v1` | 44.1 kHz stereo ASF WMAv1 128k (173,302 B) | 2,711.3x RT | 239.13 MS/s | 2,072.2x RT | 130.8% | 0 |
| `wma_v2` | 44.1 kHz stereo ASF WMAv2 128k (173,342 B) | 2,741.2x RT | 241.78 MS/s | 2,140.2x RT | 128.1% | 0 |
| `webm_opus` | 48 kHz stereo WebM Opus 128k (220,898 B) | 433.4x RT | 41.60 MS/s | 414.9x RT | 104.4% | 0 |
| `webm_vorbis` | 44.1 kHz stereo WebM Vorbis `-q:a 5` (79,361 B) | 1,621.2x RT | 142.99 MS/s | 1,209.5x RT | 134.0% | 0 |
| `pipeline_mp4_aac` | `AudioStreamPipeline` 16 KB chunks MP4 AAC (169,368 B) | 2,270.8x RT | 200.29 MS/s | 1,597.0x RT | 142.2% | 0 |

## DSP and spectral analysis throughput (1,706.7 audio seconds at 48 kHz)

| Kernel | Audio (s) | Elapsed (ms) | kometa_dsp (x RT) | Throughput | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `fft_wide_2048` | 1,706.7 | 2,615.34 | 652.6x RT | 31.32 MS/s | 0 |
| `fft_wide_16384` | 1,706.7 | 3,623.62 | 471.0x RT | 22.61 MS/s | 0 |
| `biquad_stereo` | 1,706.7 | 572.28 | 2,982.2x RT | 286.30 MS/s | 0 |
| `compressor_stereo` | 1,706.7 | 1,682.41 | 1,014.4x RT | 97.38 MS/s | 0 |
| `delay_stereo` | 1,706.7 | 380.43 | 4,486.2x RT | 430.67 MS/s | 0 |
| `stereopanner` | 1,706.7 | 24.84 | 68,703.3x RT | 6,595.52 MS/s | 0 |
| `waveshaper_4x` | 1,706.7 | 9,401.25 | 181.5x RT | 17.43 MS/s | 0 |
| `iir_filter` | 1,706.7 | 757.53 | 2,252.9x RT | 216.28 MS/s | 0 |

## Optimization highlights

1. **PCM & ADPCM (`wav_i16` 300.2%, `wav_f32` 190.2%, `aiff_i16` 578.6%, `wav_ms_adpcm` 180.1%, `wav_ima_adpcm` 171.6%)**: Direct IEEE-754 `binary::f32_of_bits` / `binary::f64_of_bits` bitcasts and vectorized `i16`/`BE-i16` conversion without per-sample branches.
2. **FLAC & ALAC & WavPack (`flac` 130.0%, `flac_51` 124.6%, `mp4_flac` 128.4%, `ogg_flac` 121.7%, `mp4_alac` 123.3%, `wavpack` 139.8%)**: Register-cached 32-bit bulk-refill Rice/Golomb decoding with inline `clz`, `checkfree` unrolled LPC synthesis with `i64`-widened FIXED predictors, SWAR byte reversal/CRC-32, and branchless stereo decorrelation.
3. **MP3 & Vorbis (`mp3_128k` 115.5%, `ogg_vorbis` 131.8%, `ogg_vorbis_51` 100.6%, `webm_vorbis` 134.0%)**: 46-multiply fast IMDCT-36 with zero-subband skip, Lee 80-multiply DCT-II-32 polyphase filterbank, O(1) codebook build with 10-bit Huffman LUT, reciprocal-multiply VQ, and 4x-batched radix-2/4 IMDCT/Floor-1.
4. **Opus CELT & SILK (`ogg_opus_celt` 102.6%, `mp4_opus` 100.4%, `webm_opus` 104.4%, `ogg_opus_silk` 154.2%, `ogg_opus_51` 102.4%)**: 64-bit range coder, branchless CELT PVQ/math LUTs and closed-form `n=2/3` PVQ, `checkfree` `inline` N=480 single-buffer Kiss-FFT, fused TDAC windowing into postfilter memory, and `f32` Newton-Raphson `rsqrt`.
5. **AAC-LC (`aac_adts_128k` 153.0%, `aac_adts_51` 105.3%, `mp4_aac_lc` 149.1%, `pipeline_mp4_aac` 142.2%)**: Bit-reversed pre-twiddle LUTs, `checkfree inline` 512-pt DIT IFFT + decoupled SSE2 Stage-9/post-twiddle + stack-scratch 4-pass OLA with reversed cur-window LUTs, sparse-spectrum LFE skip, and single-pass section/Huffman refill.
6. **AC-3 / E-AC-3 & WMA (`ac3` 133.6%, `ac3_51` 127.7%, `eac3` 129.4%, `eac3_51` 117.4%, `wma_v1` 130.8%, `wma_v2` 128.1%)**: 4-channel AoSoA (`[L, R, C, Ls]`) SSE2 512-pt IMDCT + direct 5.1 OLA interleave, zero-call leaf mantissa decoder with inner triple `bap=1/2` loops and `AC3_DITH_F32` power-of-two SSE2 dither, quarter-wave LFE IMDCT (`AC3_LFE_T0`/`T1`), and compact `Ac3BitAllocScratch`.
7. **DSD64 / DSD128 (`dsd_dsf` 236.6%, `dsd128_dsf` 220.9%, `dsd_dff` 177.9%)**: Hoisted `DsdHb1Scratch` + 24 KiB transposed `DSD_STAGE0_T` 4-wide SSE2 sliding register-window Stage-0 FIR over unified MSB-first `s0_ring`, feeding the unit-stride HB27/Final-63 FIR chain.

## Conformance & golden-vector coverage

- **Differential oracle (`python tools/diff_oracle.py`, release & `--debug`)**: `103/103 PASS` against `ffmpeg 9.0.2`, including elementary decode, container pipelines (`mp4`, `fmp4`, `webm`, `mkv`, `asf`, `ogg`), sample-accurate seeking, and 5.1-to-stereo downmix.
- **Additional codecs verified in `diff_oracle.py` & `tests/`**: `ape` (`ape_large`, `pipeline_ape_large`, `seek_ape_large`), `mpc` (`mpc_sv7_main`, `mpc_sv8_mono`, `mpc_sv8_stereo`, `pipeline_mpc_sv8_mono`, `seek_mpc_sv8_mono`), `wma_pro`, `wma_lossless`, and `he_aac_sbr` (`sbr_mono_0d_adts`, `sbr_st_crc_adts`, `sbr_51_adts`, `ps_10b_mkv`).

## Reproducing locally

Generate the 10-second deterministic fixtures (requires `ffmpeg` on `PATH`), build the pure-Goose benchmark executable at `-O2`, and run the comparison harness:

```powershell
$env:GOOSE_CC = (Resolve-Path tools/gcc_noavx.cmd).Path
python tools/bench_codecs.py --build --loops 100
```

Run the 103-case differential conformance oracle against `ffmpeg 9.0.2` (both `-O2` release and `-O0 --debug`), the 16-target `wasm32` freestanding check, or the standalone parser/codec/runtime fuzzer:

```powershell
python tools/diff_oracle.py
python tools/diff_oracle.py --debug
python tools/verify_wasm32.py
python tools/fuzz_kometa.py --suite media --mode debug --max-iters 5000
python tools/fuzz_kometa.py --suite runtime --mode debug --max-iters 5000
```

Fixtures are written to `benches/data/` (gitignored) and generated deterministically from synthetic chords and percussive transients so every run encodes identical bitstreams.

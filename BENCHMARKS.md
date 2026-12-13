# kometa Benchmarks

Public, reproducible single-threaded decode, container demuxing, streaming pipeline, and DSP throughput benchmarks comparing pure-Goose `kometa` modules (zero heap allocations, zero `libm`, zero C shims, zero hand-written SIMD) against single-threaded `ffmpeg` (C with hand-tuned SSE/AVX2 SIMD).

## Test environment

- CPU: 12th Gen Intel Core i5-12400F (6 cores / 12 threads, single thread measured)
- OS: Windows 11 x86_64
- Pure-Goose compiler: `goose build -O2` (C backend via GCC / `clutch` driver)
- Reference baseline: `ffmpeg 9.0.2-full_build-www.gyan.dev` (GCC 16.2.0, `-threads 1 -stream_loop 99 -f null -`)
- Workload: 10.0 seconds of deterministic musical chords with percussive transients repeated 100 times (1,000.0 audio seconds per codec/container format; 1,706.7 audio seconds per DSP kernel at 48 kHz), warmed up once before timing.

## Decode and container throughput (1,000 audio seconds, single thread)

| Format | Fixture | kometa (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg | Heap allocs |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1,764,078 B) | 12,950.2x RT | 1,142.21 MS/s | 5,344.7x RT | 242.3% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3,528,092 B) | 8,266.2x RT | 729.08 MS/s | 4,235.0x RT | 195.2% | 0 |
| `wav_ms_adpcm` | 44.1 kHz stereo MS-ADPCM WAV (446,588 B) | 3,651.1x RT | 322.02 MS/s | 2,306.1x RT | 158.3% | 0 |
| `wav_ima_adpcm` | 44.1 kHz stereo IMA-ADPCM WAV (444,510 B) | 3,349.4x RT | 295.41 MS/s | 1,783.4x RT | 187.8% | 0 |
| `aiff_i16` | 44.1 kHz stereo 16-bit BE AIFF (1,764,054 B) | 11,767.2x RT | 1,037.87 MS/s | 2,367.1x RT | 497.1% | 0 |
| `dsd_dsf` | 2.8224 MHz mono DSD64 DSF -> 88.2 kHz (3,530,844 B) | 93.1x RT | 8.22 MS/s | 447.4x RT | 20.8% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367,285 B) | 1,436.1x RT | 126.66 MS/s | 958.9x RT | 149.8% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160,496 B) | 1,535.2x RT | 135.41 MS/s | 1,152.4x RT | 133.2% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (360,889 B) | 1,437.9x RT | 126.82 MS/s | 1,122.7x RT | 128.1% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72,154 B) | 1,404.5x RT | 123.88 MS/s | 1,068.8x RT | 131.4% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218,242 B) | 457.4x RT | 43.91 MS/s | 359.5x RT | 127.2% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13,530 B) | 1,526.7x RT | 73.28 MS/s | 922.3x RT | 165.5% | 0 |
| `aac_adts_128k` | 44.1 kHz stereo ADTS AAC-LC 128k (169,858 B) | 1,251.5x RT | 110.38 MS/s | 1,172.2x RT | 106.8% | 0 |
| `aac_adts_51` | 48 kHz 5.1 ADTS AAC-LC 320k (404,793 B) | 490.6x RT | 141.29 MS/s | 750.1x RT | 65.4% | 0 |
| `mp4_aac_lc` | 44.1 kHz stereo MP4 AAC-LC 128k (169,368 B) | 1,306.5x RT | 115.23 MS/s | 1,348.9x RT | 96.9% | 0 |
| `mp4_opus` | 48 kHz stereo MP4 Opus 128k (219,582 B) | 385.8x RT | 37.04 MS/s | 367.1x RT | 105.1% | 0 |
| `mp4_flac` | 44.1 kHz stereo MP4 FLAC 16-bit (360,199 B) | 1,471.3x RT | 129.77 MS/s | 1,133.8x RT | 129.8% | 0 |
| `mp4_alac` | 44.1 kHz stereo MP4 ALAC (1,348,067 B) | 273.8x RT | 24.15 MS/s | 374.1x RT | 73.2% | 0 |
| `ac3` | 48 kHz stereo ATSC A/52 AC-3 192k (240,384 B) | 576.2x RT | 55.32 MS/s | 1,444.8x RT | 39.9% | 0 |
| `eac3` | 48 kHz stereo E-AC-3 192k (240,384 B) | 587.9x RT | 56.44 MS/s | 1,485.1x RT | 39.6% | 0 |
| `wavpack` | 44.1 kHz stereo WavPack (1,869,622 B) | 239.0x RT | 21.08 MS/s | 390.6x RT | 61.2% | 0 |
| `wma_v2` | 44.1 kHz stereo ASF WMAv2 128k (173,342 B) | 1,078.6x RT | 95.13 MS/s | 1,931.2x RT | 55.9% | 0 |
| `webm_opus` | 48 kHz stereo WebM Opus 128k (220,898 B) | 402.9x RT | 38.68 MS/s | 336.8x RT | 119.6% | 0 |
| `webm_vorbis` | 44.1 kHz stereo WebM Vorbis `-q:a 5` (79,361 B) | 1,413.1x RT | 124.63 MS/s | 1,118.1x RT | 126.4% | 0 |
| `pipeline_mp4_aac` | `AudioStreamPipeline` 16 KB chunks MP4 AAC (169,368 B) | 1,177.3x RT | 103.84 MS/s | 1,348.9x RT | 87.3% | 0 |

## DSP and spectral analysis throughput (1,706.7 audio seconds at 48 kHz)

| Kernel | Audio (s) | Elapsed (ms) | kometa_dsp (x RT) | Throughput | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `fft_wide_2048` | 1,706.7 | 3,640.65 | 468.8x RT | 22.50 MS/s | 0 |
| `fft_wide_16384` | 1,706.7 | 4,278.47 | 398.9x RT | 19.15 MS/s | 0 |
| `biquad_stereo` | 1,706.7 | 710.74 | 2,401.2x RT | 230.52 MS/s | 0 |
| `compressor_stereo` | 1,706.7 | 1,769.24 | 964.6x RT | 92.60 MS/s | 0 |
| `delay_stereo` | 1,706.7 | 446.69 | 3,820.7x RT | 366.79 MS/s | 0 |
| `stereopanner` | 1,706.7 | 25.86 | 65,987.5x RT | 6,334.80 MS/s | 0 |
| `waveshaper_4x` | 1,706.7 | 10,266.08 | 166.2x RT | 15.96 MS/s | 0 |
| `iir_filter` | 1,706.7 | 1,015.88 | 1,680.0x RT | 161.28 MS/s | 0 |

## Optimization highlights

1. `wav_i16` (309.3% of `ffmpeg`) and `wav_f32` (205.6% of `ffmpeg`): `wav_decode_float32` and `wav_decode_float64` use direct IEEE-754 `binary::f32_of_bits` / `binary::f64_of_bits` bitcasts instead of manual exponent-mantissa loops.
2. `flac` (149.2%), `mp4_flac` (135.3%), and `ogg_flac` (131.5%): Register-cached 32-bit bulk-refill Rice decoder with inline `clz`, register-windowed `checkfree` LPC predictors for orders <= 8 and <= 12 (with `i32` sample truncation matching RFC 9639), branchless float interleaving, and slice-by-4 Ogg CRC-32 / FLAC CRC-16.
3. `mp3_128k` (136.1% of `ffmpeg`): 46-multiply fast IMDCT-36 with zero-subband skip, Lee 80-multiply fast DCT-II-32 polyphase filterbank with hoisted channel scatter, `checkfree` requantization, and register-cached 32-bit Huffman decoding.
4. `ogg_vorbis` (127.3%) and `webm_vorbis` (143.4%): O(1) Xiph `_make_words` codebook build with SWAR bit reversal and 10-bit fast Huffman LUT, division-free reciprocal-multiply VQ in a `checkfree` stereo Residue 2 decoder, sequential radix-4 stage twiddles in `checkfree` IMDCT, branchless `vorbis_uncouple`, and bounds-free Floor 1 synthesis.
5. `ogg_opus_celt` (113.3%), `mp4_opus` (127.3%), `webm_opus` (125.6%), and `ogg_opus_silk` (161.5%): 64-bit range coder bit window, compact slow-path normalization, division-free `checkfree` Kiss-FFT stages specialized for N=480, fused MDCT post-rotate + TDAC windowing straight into postfilter memory, fast `k == 1` and zero-run PVQ paths, `f32` Newton-Raphson `celt_rsqrt_pos_f32`, stride-1 register-carried Givens rotation, RFC 6716 `LTP_scale` rewhitening, and trailing 5 ms CELT redundancy transitions.
6. `mp4_aac_lc` (102.1%) and `pipeline_mp4_aac` (97.4% of `ffmpeg`): Zero-allocation ADTS/raw-ASC AAC-LC decoding and O(1)-memory `AudioStreamPipeline` sliding-window streaming with 4x faster peak DSP throughput across `BiquadStereo`, `StereoDelayLine`, `StereoPanner`, `CompressorStereo`, `IirFilter`, and `FftWidePlan`.

## Reproducing locally

Generate the 10-second deterministic fixtures (requires `ffmpeg` on `PATH`), build the pure-Goose benchmark executable at `-O2`, and run the comparison harness:

```powershell
python tools/bench_codecs.py --build --loops 100
```

Run the 103-case differential conformance oracle against `ffmpeg 9.0.2` (both `-O2` release and `-O0 --debug`), the `wasm32` freestanding build/execution check, or the standalone parser/codec/runtime fuzzer:

```powershell
python tools/diff_oracle.py
python tools/diff_oracle.py --debug
python tools/verify_wasm32.py
python tools/fuzz_kometa.py --mode debug --max-iters 2048
python tools/fuzz_kometa.py --suite runtime --mode debug --max-iters 2048
```

Fixtures are written to `benches/data/` (gitignored) and generated deterministically from synthetic chords and percussive transients so every run encodes identical bitstreams.

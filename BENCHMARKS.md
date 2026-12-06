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
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1,764,078 B) | 19,268.5x RT | 1,699.48 MS/s | 6,229.1x RT | 309.3% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3,528,092 B) | 11,809.7x RT | 1,041.61 MS/s | 5,744.9x RT | 205.6% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367,285 B) | 1,536.0x RT | 135.48 MS/s | 1,029.8x RT | 149.2% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160,496 B) | 1,801.6x RT | 158.90 MS/s | 1,323.7x RT | 136.1% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (360,889 B) | 1,505.1x RT | 132.75 MS/s | 1,145.0x RT | 131.5% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72,154 B) | 1,572.2x RT | 138.67 MS/s | 1,235.1x RT | 127.3% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218,242 B) | 468.3x RT | 44.96 MS/s | 413.5x RT | 113.3% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13,530 B) | 1,568.5x RT | 75.29 MS/s | 971.4x RT | 161.5% | 0 |
| `aac_adts_128k` | 44.1 kHz stereo ADTS AAC-LC 128k (169,858 B) | 1,440.6x RT | 127.06 MS/s | 1,472.8x RT | 97.8% | 0 |
| `aac_adts_51` | 48 kHz 5.1 ADTS AAC-LC 320k (404,793 B) | 523.2x RT | 150.68 MS/s | 837.8x RT | 62.4% | 0 |
| `mp4_aac_lc` | 44.1 kHz stereo MP4 AAC-LC 128k (169,368 B) | 1,523.5x RT | 134.37 MS/s | 1,491.8x RT | 102.1% | 0 |
| `mp4_opus` | 48 kHz stereo MP4 Opus 128k (219,582 B) | 500.6x RT | 48.06 MS/s | 393.2x RT | 127.3% | 0 |
| `mp4_flac` | 44.1 kHz stereo MP4 FLAC 16-bit (360,199 B) | 1,557.7x RT | 137.39 MS/s | 1,151.7x RT | 135.3% | 0 |
| `webm_opus` | 48 kHz stereo WebM Opus 128k (220,898 B) | 506.5x RT | 48.63 MS/s | 403.4x RT | 125.6% | 0 |
| `webm_vorbis` | 44.1 kHz stereo WebM Vorbis `-q:a 5` (79,361 B) | 1,687.6x RT | 148.85 MS/s | 1,177.0x RT | 143.4% | 0 |
| `pipeline_mp4_aac` | `AudioStreamPipeline` 16 KB chunks MP4 AAC (169,368 B) | 1,453.5x RT | 128.20 MS/s | 1,491.8x RT | 97.4% | 0 |

## DSP and spectral analysis throughput (1,706.7 audio seconds at 48 kHz)

| Kernel | Audio (s) | Elapsed (ms) | kometa_dsp (x RT) | Throughput | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `fft_wide_2048` | 1,706.7 | 2,191.98 | 778.6x RT | 37.37 MS/s | 0 |
| `fft_wide_16384` | 1,706.7 | 3,116.43 | 547.6x RT | 26.29 MS/s | 0 |
| `biquad_stereo` | 1,706.7 | 624.10 | 2,734.6x RT | 262.52 MS/s | 0 |
| `compressor_stereo` | 1,706.7 | 1,675.22 | 1,018.8x RT | 97.80 MS/s | 0 |
| `delay_stereo` | 1,706.7 | 218.94 | 7,795.3x RT | 748.34 MS/s | 0 |
| `stereopanner` | 1,706.7 | 28.45 | 59,981.3x RT | 5,758.21 MS/s | 0 |
| `waveshaper_4x` | 1,706.7 | 16,943.72 | 100.7x RT | 9.67 MS/s | 0 |
| `iir_filter` | 1,706.7 | 884.30 | 1,930.0x RT | 185.28 MS/s | 0 |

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

Run the 36-case differential conformance oracle against `ffmpeg 9.0.2` (both `-O2` release and `-O0 --debug`) or the standalone parser/codec fuzzer:

```powershell
python tools/diff_oracle.py
python tools/diff_oracle.py --debug
python tools/fuzz_kometa.py --mode debug --max-iters 2048
```

Fixtures are written to `benches/data/` (gitignored) and generated deterministically from synthetic chords and percussive transients so every run encodes identical bitstreams.

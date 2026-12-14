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
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1,764,078 B) | 20,504.9x RT | 1,808.53 MS/s | 6,820.5x RT | 300.6% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3,528,092 B) | 11,423.4x RT | 1,007.54 MS/s | 6,356.9x RT | 179.7% | 0 |
| `wav_ms_adpcm` | 44.1 kHz stereo MS-ADPCM WAV (446,588 B) | 4,629.1x RT | 408.29 MS/s | 2,451.2x RT | 188.8% | 0 |
| `wav_ima_adpcm` | 44.1 kHz stereo IMA-ADPCM WAV (444,510 B) | 3,856.9x RT | 340.18 MS/s | 2,050.9x RT | 188.1% | 0 |
| `aiff_i16` | 44.1 kHz stereo 16-bit BE AIFF (1,764,054 B) | 14,426.1x RT | 1,272.38 MS/s | 3,325.1x RT | 433.9% | 0 |
| `dsd_dsf` | 2.8224 MHz mono DSD64 DSF -> 88.2 kHz (3,530,844 B) | 792.2x RT | 69.87 MS/s | 504.4x RT | 157.1% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367,285 B) | 1,601.2x RT | 141.22 MS/s | 1,265.5x RT | 126.5% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160,496 B) | 1,689.7x RT | 149.03 MS/s | 1,559.9x RT | 108.3% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (360,889 B) | 1,523.4x RT | 134.36 MS/s | 1,261.3x RT | 120.8% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72,154 B) | 1,460.7x RT | 128.84 MS/s | 1,299.9x RT | 112.4% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218,242 B) | 485.7x RT | 46.63 MS/s | 456.1x RT | 106.5% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13,530 B) | 1,603.4x RT | 76.96 MS/s | 1,106.1x RT | 145.0% | 0 |
| `aac_adts_128k` | 44.1 kHz stereo ADTS AAC-LC 128k (169,858 B) | 2,508.1x RT | 221.21 MS/s | 1,630.0x RT | 153.9% | 0 |
| `aac_adts_51` | 48 kHz 5.1 ADTS AAC-LC 320k (404,793 B) | 984.6x RT | 283.55 MS/s | 967.0x RT | 101.8% | 0 |
| `mp4_aac_lc` | 44.1 kHz stereo MP4 AAC-LC 128k (169,368 B) | 2,595.6x RT | 228.94 MS/s | 1,659.2x RT | 156.4% | 0 |
| `mp4_opus` | 48 kHz stereo MP4 Opus 128k (219,582 B) | 530.1x RT | 50.89 MS/s | 464.1x RT | 114.2% | 0 |
| `mp4_flac` | 44.1 kHz stereo MP4 FLAC 16-bit (360,199 B) | 1,698.7x RT | 149.83 MS/s | 1,274.2x RT | 133.3% | 0 |
| `mp4_alac` | 44.1 kHz stereo MP4 ALAC (1,348,067 B) | 557.3x RT | 49.15 MS/s | 460.6x RT | 121.0% | 0 |
| `ac3` | 48 kHz stereo ATSC A/52 AC-3 192k (240,384 B) | 1,982.8x RT | 190.35 MS/s | 1,640.8x RT | 120.8% | 0 |
| `eac3` | 48 kHz stereo E-AC-3 192k (240,384 B) | 1,959.4x RT | 188.11 MS/s | 1,720.5x RT | 113.9% | 0 |
| `wavpack` | 44.1 kHz stereo WavPack (1,869,622 B) | 567.9x RT | 50.09 MS/s | 487.5x RT | 116.5% | 0 |
| `wma_v2` | 44.1 kHz stereo ASF WMAv2 128k (173,342 B) | 3,399.5x RT | 299.84 MS/s | 2,072.6x RT | 164.0% | 0 |
| `webm_opus` | 48 kHz stereo WebM Opus 128k (220,898 B) | 524.0x RT | 50.30 MS/s | 469.6x RT | 111.6% | 0 |
| `webm_vorbis` | 44.1 kHz stereo WebM Vorbis `-q:a 5` (79,361 B) | 1,649.0x RT | 145.44 MS/s | 1,304.0x RT | 126.5% | 0 |
| `pipeline_mp4_aac` | `AudioStreamPipeline` 16 KB chunks MP4 AAC (169,368 B) | 2,837.4x RT | 250.26 MS/s | 1,659.2x RT | 171.0% | 0 |

## DSP and spectral analysis throughput (1,706.7 audio seconds at 48 kHz)

| Kernel | Audio (s) | Elapsed (ms) | kometa_dsp (x RT) | Throughput | Heap allocs |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `fft_wide_2048` | 1,706.7 | 2,332.54 | 731.7x RT | 35.12 MS/s | 0 |
| `fft_wide_16384` | 1,706.7 | 3,292.87 | 518.3x RT | 24.88 MS/s | 0 |
| `biquad_stereo` | 1,706.7 | 540.88 | 3,155.4x RT | 302.92 MS/s | 0 |
| `compressor_stereo` | 1,706.7 | 1,533.06 | 1,113.2x RT | 106.87 MS/s | 0 |
| `delay_stereo` | 1,706.7 | 359.86 | 4,742.6x RT | 455.29 MS/s | 0 |
| `stereopanner` | 1,706.7 | 24.93 | 68,453.4x RT | 6,571.53 MS/s | 0 |
| `waveshaper_4x` | 1,706.7 | 8,766.88 | 194.7x RT | 18.69 MS/s | 0 |
| `iir_filter` | 1,706.7 | 1,158.67 | 1,473.0x RT | 141.40 MS/s | 0 |

## Optimization highlights

1. **PCM & ADPCM (`wav_i16` 300.6%, `wav_f32` 179.7%, `aiff_i16` 433.9%, `wav_ms_adpcm` 188.8%, `wav_ima_adpcm` 188.1%)**: Direct IEEE-754 `binary::f32_of_bits` / `binary::f64_of_bits` bitcasts and vectorized `i16`/`BE-i16` conversion without per-sample branches.
2. **FLAC & ALAC & WavPack (`flac` 126.5%, `mp4_flac` 133.3%, `ogg_flac` 120.8%, `mp4_alac` 121.0%, `wavpack` 116.5%)**: Register-cached 32-bit bulk-refill Rice/Golomb decoding with inline `clz`, `checkfree` unrolled LPC synthesis, SWAR byte reversal/CRC-32, and branchless stereo decorrelation.
3. **MP3 & Vorbis (`mp3_128k` 108.3%, `ogg_vorbis` 112.4%, `webm_vorbis` 126.5%)**: 46-multiply fast IMDCT-36 with zero-subband skip, Lee 80-multiply DCT-II-32 polyphase filterbank, O(1) codebook build with 10-bit Huffman LUT, reciprocal-multiply VQ, and `checkfree` radix-4 IMDCT/Floor-1.
4. **Opus CELT & SILK (`ogg_opus_celt` 106.5%, `mp4_opus` 114.2%, `webm_opus` 111.6%, `ogg_opus_silk` 145.0%)**: 64-bit range coder bit window, `checkfree` `inline` N=480 Kiss-FFT (zero `guard`s in radix-4 inner loops, unit-stride twiddles, packed `f32[4]` post-rotate), fused TDAC windowing into postfilter memory, and `f32` Newton-Raphson `rsqrt`.
5. **AAC-LC (`aac_adts_128k` 153.9%, `aac_adts_51` 101.8%, `mp4_aac_lc` 156.4%, `pipeline_mp4_aac` 171.0%)**: Bit-reversed pre-twiddle LUTs, `checkfree inline` 512-pt DIT IFFT + decoupled SSE2 Stage-9/post-twiddle + stack-scratch 4-pass OLA with reversed cur-window LUTs, sparse-spectrum LFE skip, and single-pass section/Huffman refill.
6. **AC-3 / E-AC-3 & WMAv2 (`ac3` 120.8%, `eac3` 113.9%, `wma_v2` 164.0%)**: Contiguous SSE2 complex radix-4 DIT IFFT stages, pre-packed radix-4/bit-reversed twiddle tables, stack-local `inline` FFT execution, and decoupled unit-stride window/OLA.
7. **DSD64 DSF (`dsd_dsf` 157.1%)**: 1024-byte split-even/odd unit-stride Stage-0/HB27/Final-63 FIR chain halving byte loads and eliminating strided gather/shuffle overhead.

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

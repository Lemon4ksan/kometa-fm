# kometa_codec Benchmarks

Public, reproducible single-threaded decode throughput benchmarks comparing pure-Goose `kometa_codec` decoders (zero heap allocations, zero `libm`, zero C shims, zero hand-written SIMD) against single-threaded `ffmpeg` (C with hand-tuned SSE/AVX2 SIMD).

## Test environment

- CPU: 12th Gen Intel Core i5-12400F (6 cores / 12 threads, single thread measured)
- OS: Windows 11 x86_64
- Pure-Goose compiler: `goose build -O2` (C backend via GCC)
- Reference baseline: `ffmpeg 9.0.2-full_build-www.gyan.dev` (GCC 16.2.0, `-threads 1 -stream_loop 99 -f null -`)
- Workload: 10.0 seconds of deterministic musical chords with percussive transients repeated 100 times (1,000.0 audio seconds per format, ~88M stereo samples or ~48M mono samples), warmed up once before timing.

## Results (1,000 audio seconds, single thread)

| Format | Fixture | kometa_codec (Pure Goose) | MSamples/s | ffmpeg (1T C+SIMD) | vs ffmpeg | Heap allocs |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1.76 MB) | 14,926.3x RT | 1,316.50 MS/s | 6,783.8x RT | 220.0% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3.53 MB) | 9,566.8x RT | 843.79 MS/s | 6,160.7x RT | 155.3% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367 KB) | 1,475.1x RT | 130.10 MS/s | 1,202.2x RT | 122.7% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160 KB) | 1,682.1x RT | 148.36 MS/s | 1,498.8x RT | 112.2% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (361 KB) | 1,480.0x RT | 130.53 MS/s | 1,159.0x RT | 127.7% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72 KB) | 1,416.1x RT | 124.90 MS/s | 1,226.7x RT | 115.4% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218 KB) | 457.6x RT | 43.93 MS/s | 440.1x RT | 104.0% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13.5 KB) | 1,399.3x RT | 67.17 MS/s | 1,109.6x RT | 126.1% | 0 |

## Optimization highlights

1. `wav_i16` (220.0% of `ffmpeg`) and `wav_f32` (155.3% of `ffmpeg`): `wav_decode_float32` and `wav_decode_float64` use direct IEEE-754 `binary::f32_of_bits` / `binary::f64_of_bits` bitcasts instead of manual exponent-mantissa loops, raising `wav_f32` from 1,552.4x RT (28.6%) to 9,566.8x RT (155.3%).
2. `flac` (122.7% of `ffmpeg`) and `ogg_flac` (127.7% of `ffmpeg`): Register-cached 32-bit bulk-refill Rice decoder with inline `clz`, register-windowed `checkfree` LPC predictors for orders <= 8 and <= 12, branchless float interleaving, and slice-by-4 Ogg CRC-32 / FLAC CRC-16.
3. `mp3_128k` (112.2% of `ffmpeg`): 46-multiply fast IMDCT-36 with zero-subband skip, Lee 80-multiply fast DCT-II-32 polyphase filterbank with hoisted channel scatter, `checkfree` requantization, and register-cached 32-bit Huffman decoding, raising throughput from 518.0x RT (37.8%) to 1,682.1x RT (112.2%).
4. `ogg_vorbis` (115.4% of `ffmpeg`): O(1) Xiph `_make_words` codebook build with SWAR bit reversal and 10-bit fast Huffman LUT, division-free reciprocal-multiply VQ in a `checkfree` stereo Residue 2 decoder, sequential radix-4 stage twiddles in `checkfree` IMDCT, branchless `vorbis_uncouple`, and bounds-free Floor 1 synthesis, raising throughput from 755.3x RT (65.1%) to 1,416.1x RT (115.4%).
5. `ogg_opus_celt` (104.0% of `ffmpeg`) and `ogg_opus_silk` (126.1% of `ffmpeg`): 64-bit range coder bit window, compact slow-path normalization, division-free `checkfree` Kiss-FFT stages specialized for N=480, fused MDCT post-rotate + TDAC windowing written straight into postfilter memory, fast `k == 1` and zero-run PVQ paths, `f32` Newton-Raphson `celt_rsqrt_pos_f32`, and stride-1 register-carried Givens rotation, raising CELT from 322.2x RT (79.9%) to 457.6x RT (104.0%).

## Reproducing locally

Generate the 10-second deterministic fixtures (requires `ffmpeg` on `PATH`), build the pure-Goose benchmark executable at `-O2`, and run the comparison harness:

```powershell
python tools/bench_codecs.py --fixtures-only
goose build benches/codec_bench.goose -O2 -o benches/codec_bench.exe
python tools/bench_codecs.py --bench-bin benches/codec_bench.exe --loops 100
```

Fixtures are written to `benches/data/` (gitignored) and generated deterministically from synthetic chords and percussive transients so every run encodes identical bitstreams.

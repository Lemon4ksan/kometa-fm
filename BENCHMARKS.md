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
| `wav_i16` | 44.1 kHz stereo 16-bit PCM (1.76 MB) | 16,212.6x RT | 1,429.95 MS/s | 6,049.1x RT | 268.0% | 0 |
| `wav_f32` | 44.1 kHz stereo 32-bit float (3.53 MB) | 1,552.4x RT | 136.92 MS/s | 5,426.0x RT | 28.6% | 0 |
| `flac` | 44.1 kHz stereo 16-bit FLAC (367 KB) | 1,008.0x RT | 88.91 MS/s | 1,140.2x RT | 88.4% | 0 |
| `mp3_128k` | 44.1 kHz stereo 128 kbps MP3 (160 KB) | 518.0x RT | 45.69 MS/s | 1,371.6x RT | 37.8% | 0 |
| `ogg_flac` | 44.1 kHz stereo Ogg FLAC 1.0 (361 KB) | 933.0x RT | 82.29 MS/s | 1,164.0x RT | 80.2% | 0 |
| `ogg_vorbis` | 44.1 kHz stereo Vorbis I `-q:a 5` (72 KB) | 755.3x RT | 66.61 MS/s | 1,159.5x RT | 65.1% | 0 |
| `ogg_opus_celt` | 48 kHz stereo CELT FB 128k (218 KB) | 322.2x RT | 30.93 MS/s | 403.2x RT | 79.9% | 0 |
| `ogg_opus_silk` | 48 kHz mono SILK WB 10k VoIP (13.5 KB) | 1,320.9x RT | 63.40 MS/s | 997.5x RT | 132.4% | 0 |

## Analysis and known bottlenecks

1. `flac` (88.4% of `ffmpeg`) and `ogg_flac` (80.2% of `ffmpeg`): The 64-bit `BitReader`, unary Rice decoder, and unrolled LPC predictor sit within 12% to 20% of `ffmpeg`'s assembly-accelerated FLAC decoder. The ~7% delta between raw `flac` and `ogg_flac` comes from Ogg page CRC-32 validation and packet reassembly.
2. `ogg_opus_celt` (79.9% of `ffmpeg`) and `ogg_opus_silk` (132.4% of `ffmpeg`): The mixed-radix Kiss-FFT conjugate-FFT IMDCT and scalar PVQ decoder reach 80% of `libopus`/FFmpeg SIMD throughput on fullband stereo CELT. On mono wideband SILK, inline zero-allocation state and the fused allpass + Catmull-Rom 48 kHz resampler outpace `ffmpeg`'s full demuxer/filtergraph path by 32%.
3. `ogg_vorbis` (65.1% of `ffmpeg`): The 8-bit Huffman LUT and O(N log N) N/4 radix-2 FFT IMDCT hit 755x real-time. Remaining gap vs `ffmpeg` is AVX2 vectorization in IMDCT windowing and residue deinterleaving.
4. `mp3_128k` (37.8% of `ffmpeg`): At 518x real-time, MP3 is plenty fast for real-time radio and browser decoding, though it has the largest gap against `ffmpeg`. The main hotspots are the scalar 32-subband polyphase synthesis matrix and 36-point IMDCT in `codec/mp3_synth.goose`, which can be rewritten with Lee's fast DCT-32 butterfly decomposition.
5. `wav_i16` (268.0% of `ffmpeg`) vs `wav_f32` (28.6% of `ffmpeg`): `wav_i16` runs directly over the in-memory byte slice without `ffmpeg`'s demuxer/packet framing overhead. `wav_f32` is 10x slower than `wav_i16` because `wav_decode_float32` manually reconstructs IEEE-754 binary32 values via bitfields and power-of-two scaling rather than a `u32 -> f32` bitcast.

## Reproducing locally

Generate the 10-second deterministic fixtures (requires `ffmpeg` on `PATH`), build the pure-Goose benchmark executable at `-O2`, and run the comparison harness:

```powershell
python tools/bench_codecs.py --fixtures-only
goose build benches/codec_bench.goose -O2 -o benches/codec_bench.exe
python tools/bench_codecs.py --bench-bin benches/codec_bench.exe --loops 100
```

Fixtures are written to `benches/data/` (gitignored) and generated deterministically from synthetic chords and percussive transients so every run encodes identical bitstreams.

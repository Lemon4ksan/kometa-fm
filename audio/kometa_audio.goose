// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Thin OS audio sink boundary for kometa-fm and downstream consumers (anser).
// Supports `AudioBackend.Null` (deterministic headless sink backed by a
// pure-Goose SPSC ring buffer) and `AudioBackend.OsNative` (C11 dynamic OS
// audio loading via `shim/audio_bridge.c` with zero link-time SDK deps).
namespace kometa_audio;

import std;
import slice_pool;
import .ring_buffer;
import .mixer_bus;

const KOMETA_AUDIO_VERSION: const u8[:] = "0.1.0";

// Selectable audio output backend.
// `Auto` attempts `OsNative` first and falls back cleanly to `Null` if no OS audio device exists.
enum AudioBackend {
    Auto,
    OsNative,
    Null,
}

// Output stream configuration for `AudioSink.open` and `audio_open`.
struct AudioOutputConfig {
    sample_rate:   u32          = AUDIO_DEFAULT_SAMPLE_RATE,
    channels:      u8           = AUDIO_DEFAULT_CHANNELS,
    buffer_frames: u32          = AUDIO_DEFAULT_BUFFER_FRAMES,
    backend:       AudioBackend = AudioBackend.Auto,
}

// Active audio playback sink handle (`Null` ring-backed or `OsNative` C11 hardware thread).
struct AudioSink {
    config:          AudioOutputConfig = AudioOutputConfig { .. },
    active_backend:  AudioBackend      = AudioBackend.Null,
    capacity_frames: u32               = 0,
    native_handle:   u64               = 0,
    null_slot:       i32               = -1,
    null_gen:        u32               = 0,
    is_open:         bool              = false,
    paused:          bool              = false,
}

type AudioDevice = AudioSink;

struct NullSinkSlot {
    active:        bool           = false,
    generation:    u32            = 1,
    buf_offset:    i64            = 0,
    buf_len:       i64            = 0,
    played_frames: u64            = 0,
    ring:          AudioRingState = AudioRingState { .. },
}

// Pooled backing storage for `AudioBackend.Null` sinks (`2` global stacks total).
var g_null_slots:      NullSinkSlot[>..] = [];
var g_null_samples:    slice_pool<f32>   = slice_pool<f32> {};
var g_null_active_cnt: i64               = 0;

// ---- C11 OS audio bridge externs (audio/shim/audio_bridge.c) ---------------

extern fn native_audio_probe() -> i32 = "kometa_audio_native_probe";
extern fn native_audio_open(
    sample_rate:   u32,
    channels:      i32,
    buffer_frames: u32,
) -> u64 = "kometa_audio_native_open";
extern fn native_audio_close(handle: u64) = "kometa_audio_native_close";
extern fn native_audio_write_f32(handle: u64, pcm: const f32[:]) -> i64 = "kometa_audio_native_write_f32";
extern fn native_audio_queued_frames(handle: u64) -> i64 = "kometa_audio_native_queued_frames";
extern fn native_audio_pause(handle: u64) -> i32 = "kometa_audio_native_pause";
extern fn native_audio_resume(handle: u64) -> i32 = "kometa_audio_native_resume";
extern fn native_audio_overflow_frames(handle: u64) -> u64 = "kometa_audio_native_overflow_frames";
extern fn native_audio_underrun_frames(handle: u64) -> u64 = "kometa_audio_native_underrun_frames";
extern fn native_audio_played_frames(handle: u64) -> u64 = "kometa_audio_native_played_frames";
extern fn native_audio_available_write(handle: u64) -> i64 = "kometa_audio_native_available_write";
extern fn native_audio_flush(handle: u64) = "kometa_audio_native_flush";
extern fn native_audio_drain(handle: u64, timeout_ms: u32) -> i32 = "kometa_audio_native_drain";
extern fn native_audio_backend_kind(handle: u64) -> i32 = "kometa_audio_native_backend_kind";

// Returns the current semantic version string of kometa_audio.
fn audio_version() -> const u8[:] {
    return KOMETA_AUDIO_VERSION;
}

// Probes whether an OS native audio output device is currently available.
fn audio_os_available() -> bool {
    return native_audio_probe() != 0;
}

// Returns true when `cfg` specifies a supported sample rate, channel count, and ring size.
fn audio_config_valid(cfg: AudioOutputConfig) -> bool {
    guard cfg.sample_rate >= AUDIO_MIN_SAMPLE_RATE && cfg.sample_rate <= AUDIO_MAX_SAMPLE_RATE else {
        return false;
    }
    guard cfg.channels >= AUDIO_MIN_CHANNELS && cfg.channels <= AUDIO_MAX_CHANNELS else {
        return false;
    }
    let _, pow_ok = ring_calc_pow2_frames(cfg.buffer_frames);
    return pow_ok;
}

fn null_slot_alloc(cap_frames: u32, channels: u8) -> i32, u32, bool {
    let total_samples = (cap_frames as i64) * channels;
    guard total_samples > 0 else { return -1, 0, false; }

    var found_idx: i64 = -1;
    for &slot, i in g_null_slots {
        if !slot.active {
            found_idx = i;
            break;
        }
    }

    let sample_slice = g_null_samples.alloc_slice(total_samples);
    let buf_off = g_null_samples.items.range_index(sample_slice, "kometa_audio null slice");
    fill(g_null_samples.items[buf_off..(buf_off + total_samples)], 0.0);

    let ring = AudioRingState {
        capacity_frames: cap_frames,
        mask:            cap_frames - 1,
        channels:        channels,
        read_cursor:     0,
        write_cursor:    0,
        overflow_frames: 0,
        underrun_frames: 0,
        initialized:     true,
    };

    if found_idx >= 0 {
        let slot .= g_null_slots[found_idx];
        var next_gen = slot.generation + 1;
        if next_gen == 0 { next_gen = 1; }
        slot.active = true;
        slot.generation = next_gen;
        slot.buf_offset = buf_off;
        slot.buf_len = total_samples;
        slot.played_frames = 0;
        slot.ring = ring;
        g_null_active_cnt += 1;
        return found_idx as! i32, next_gen, true;
    }

    let new_idx = g_null_slots.len;
    g_null_slots.push(NullSinkSlot {
        active:        true,
        generation:    1,
        buf_offset:    buf_off,
        buf_len:       total_samples,
        played_frames: 0,
        ring:          ring,
    });
    g_null_active_cnt += 1;
    return new_idx as! i32, 1, true;
}

fn null_slot_lookup(slot_idx: i32, gen: u32) -> NullSinkSlot? {
    let idx: i64 = slot_idx;
    guard idx >= 0 && idx < g_null_slots.len && gen != 0 else { return null; }
    let slot .= g_null_slots[idx];
    guard slot.active && slot.generation == gen else { return null; }
    return slot;
}

fn null_slot_free(slot_idx: i32, gen: u32) {
    let slot = null_slot_lookup(slot_idx, gen);
    guard slot else { return; }

    let off = slot.buf_offset;
    let len = slot.buf_len;
    var next_gen = slot.generation + 1;
    if next_gen == 0 { next_gen = 1; }
    slot.active = false;
    slot.generation = next_gen;
    slot.buf_offset = 0;
    slot.buf_len = 0;
    slot.played_frames = 0;
    slot.ring = AudioRingState { .. };

    if g_null_active_cnt > 0 {
        g_null_active_cnt -= 1;
    }
    if g_null_active_cnt == 0 {
        g_null_samples.recycle_all();
    } else if len > 0 && off >= 0 && off + len <= g_null_samples.items.len {
        g_null_samples.free_slice(g_null_samples.items[off..(off + len)]);
    }
}

fn open_null_sink(sink: AudioSink&, cfg: AudioOutputConfig, cap_frames: u32) -> bool {
    let slot_idx, gen, ok = null_slot_alloc(cap_frames, cfg.channels);
    guard ok else { return false; }

    sink.config = cfg;
    sink.active_backend = AudioBackend.Null;
    sink.capacity_frames = cap_frames;
    sink.native_handle = 0;
    sink.null_slot = slot_idx;
    sink.null_gen = gen;
    sink.is_open = true;
    sink.paused = false;
    return true;
}

fn open_native_sink(sink: AudioSink&, cfg: AudioOutputConfig, cap_frames: u32) -> bool {
    let handle = native_audio_open(cfg.sample_rate, cfg.channels, cap_frames);
    guard handle != 0 else { return false; }

    sink.config = cfg;
    sink.active_backend = AudioBackend.OsNative;
    sink.capacity_frames = cap_frames;
    sink.native_handle = handle;
    sink.null_slot = -1;
    sink.null_gen = 0;
    sink.is_open = true;
    sink.paused = false;
    return true;
}

// Opens an audio output sink with `cfg`, closing any previously open handle on `sink`.
// For `AudioBackend.Auto`, tries `OsNative` and falls back to `Null` if unavailable.
// For `AudioBackend.OsNative`, returns `false` cleanly if no OS audio device exists.
//
// Example:
//   var sink = kometa_audio::AudioSink { .. };
//   assert(sink.open(kometa_audio::AudioOutputConfig { backend: kometa_audio::AudioBackend.Null, .. }));
fn open(sink: AudioSink&, cfg: AudioOutputConfig = AudioOutputConfig { .. }) -> bool {
    if sink.is_open {
        sink.close();
    }
    guard audio_config_valid(cfg) else { return false; }
    let cap_frames, pow_ok = ring_calc_pow2_frames(cfg.buffer_frames);
    guard pow_ok else { return false; }

    match cfg.backend {
        Null => {
            return open_null_sink(sink, cfg, cap_frames);
        },
        OsNative => {
            return open_native_sink(sink, cfg, cap_frames);
        },
        Auto => {
            if open_native_sink(sink, cfg, cap_frames) {
                return true;
            }
            return open_null_sink(sink, cfg, cap_frames);
        },
    }
}

// Allocates and opens an `AudioSink` with `cfg`, returning `(sink, ok)`.
//
// Example:
//   var sink, ok = kometa_audio::audio_open(kometa_audio::AudioOutputConfig { .. });
fn audio_open(cfg: AudioOutputConfig = AudioOutputConfig { .. }) -> AudioSink, bool {
    var sink = AudioSink { .. };
    let ok = sink.open(cfg);
    return sink, ok;
}

// Closes `sink` and releases its OS audio stream or backing ring-buffer slot.
fn close(sink: AudioSink&) {
    if !sink.is_open {
        return;
    }
    if sink.active_backend == AudioBackend.Null {
        null_slot_free(sink.null_slot, sink.null_gen);
    } else if sink.native_handle != 0 {
        native_audio_close(sink.native_handle);
    }
    sink = AudioSink { .. };
}

// Writes interleaved `f32` PCM frames into `sink`, returning the number of frames queued.
// Excess frames beyond free ring capacity are dropped and counted in `overflow_frames()`.
//
// Example:
//   let wrote = sink.write_f32(interleaved_pcm);
fn write_f32(sink: AudioSink&, interleaved_pcm: const f32[:]) -> i64 {
    guard sink.is_open else { return 0; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return 0; }
        let off = slot.buf_offset;
        let end = off + slot.buf_len;
        guard off >= 0 && end <= g_null_samples.items.len else { return 0; }
        return ring_state_push_frames(slot.ring, g_null_samples.items[off..end], interleaved_pcm);
    }
    return native_audio_write_f32(sink.native_handle, interleaved_pcm);
}

// Pops queued interleaved `f32` PCM frames from an `AudioBackend.Null` sink into `out_pcm`.
// Advances `played_frames()` for `Null` sinks; returns `0` for `AudioBackend.OsNative`.
fn read_f32(sink: AudioSink&, out_pcm: f32[:]) -> i64 {
    guard sink.is_open && sink.active_backend == AudioBackend.Null else { return 0; }
    let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
    guard slot else { return 0; }
    let off = slot.buf_offset;
    let end = off + slot.buf_len;
    guard off >= 0 && end <= g_null_samples.items.len else { return 0; }
    let popped = ring_state_pop_frames(slot.ring, g_null_samples.items[off..end], out_pcm);
    if popped > 0 {
        slot.played_frames += popped as! u64;
    }
    return popped;
}

// Returns the number of frames currently queued in `sink` waiting to be drained or played.
fn queued_frames(sink: const AudioSink&) -> i64 {
    guard sink.is_open else { return 0; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return 0; }
        return ring_state_available_read(slot.ring);
    }
    return native_audio_queued_frames(sink.native_handle);
}

// Returns free capacity (in frames) currently writable into `sink`.
fn available_write(sink: const AudioSink&) -> i64 {
    guard sink.is_open else { return 0; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return 0; }
        return ring_state_available_write(slot.ring);
    }
    return native_audio_available_write(sink.native_handle);
}

// Returns cumulative frames that have actually finished playing (or been read/drained on `Null`).
fn played_frames(sink: const AudioSink&) -> u64 {
    guard sink.is_open else { return 0; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return 0; }
        return slot.played_frames;
    }
    return native_audio_played_frames(sink.native_handle);
}

// Discards all queued unplayed frames in `sink` without advancing `played_frames()`.
fn flush(sink: AudioSink&) {
    guard sink.is_open else { return; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return; }
        let _ = ring_state_flush(slot.ring);
        return;
    }
    native_audio_flush(sink.native_handle);
}

// Waits for queued frames to finish playing on `OsNative`, or consumes and credits `played_frames()` on `Null`.
// Returns `false` if `sink` is closed, paused with pending audio, or times out.
fn drain_pending(sink: AudioSink&, timeout_ms: u32 = 5000) -> bool {
    guard sink.is_open else { return false; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return false; }
        let avail = ring_state_available_read(slot.ring);
        if avail == 0 {
            return true;
        }
        guard !sink.paused else { return false; }
        let drained = ring_state_flush(slot.ring);
        if drained > 0 {
            slot.played_frames += drained as! u64;
        }
        return true;
    }
    if sink.paused {
        return native_audio_queued_frames(sink.native_handle) <= 0;
    }
    return native_audio_drain(sink.native_handle, timeout_ms) != 0;
}

// Pauses playback on `sink`, retaining any queued frames in the ring buffer.
fn pause(sink: AudioSink&) -> bool {
    guard sink.is_open else { return false; }
    if sink.paused {
        return true;
    }
    if sink.active_backend == AudioBackend.Null {
        sink.paused = true;
        return true;
    }
    if native_audio_pause(sink.native_handle) != 0 {
        sink.paused = true;
        return true;
    }
    return false;
}

// Resumes playback on a paused `sink`.
fn resume(sink: AudioSink&) -> bool {
    guard sink.is_open else { return false; }
    if !sink.paused {
        return true;
    }
    if sink.active_backend == AudioBackend.Null {
        sink.paused = false;
        return true;
    }
    if native_audio_resume(sink.native_handle) != 0 {
        sink.paused = false;
        return true;
    }
    return false;
}

// Returns cumulative dropped input frames due to ring buffer overflow.
fn overflow_frames(sink: const AudioSink&) -> u64 {
    guard sink.is_open else { return 0; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return 0; }
        return slot.ring.overflow_frames;
    }
    return native_audio_overflow_frames(sink.native_handle);
}

// Returns cumulative underrun shortfall frames recorded by `sink`.
fn underrun_frames(sink: const AudioSink&) -> u64 {
    guard sink.is_open else { return 0; }
    if sink.active_backend == AudioBackend.Null {
        let slot = null_slot_lookup(sink.null_slot, sink.null_gen);
        guard slot else { return 0; }
        return slot.ring.underrun_frames;
    }
    return native_audio_underrun_frames(sink.native_handle);
}

// Returns the active backend selected for `sink` (or `AudioBackend.Null` when closed).
inline fn backend(sink: const AudioSink&) -> AudioBackend {
    return sink.active_backend;
}

// Returns true while `sink` is open and paused.
inline fn is_paused(sink: const AudioSink&) -> bool {
    return sink.is_open && sink.paused;
}

// Returns the active driver name (`"wasapi"`, `"winmm"`, `"audioqueue"`, `"pulse"`, `"alsa"`, `"null"`, or `"closed"`).
fn native_driver_name(sink: const AudioSink&) -> const u8[:] {
    if !sink.is_open {
        return "closed";
    }
    if sink.active_backend == AudioBackend.Null {
        return "null";
    }
    return match native_audio_backend_kind(sink.native_handle) {
        1 => "wasapi",
        2 => "winmm",
        3 => "audioqueue",
        4 => "pulse",
        5 => "alsa",
        _ => "unknown",
    };
}

// Mixes up to `max_frames` stereo frames from `bus` into `sink` without overflowing `sink`.
// Returns total stereo frames pushed to `sink`.
//
// Example:
//   let pumped = bus.pump_to_sink(sink, 1024);
fn pump_to_sink(
    bus:        MixerBus&,
    sink:       AudioSink&,
    max_frames: i64 = MIXER_BUS_PUMP_CHUNK_FRAMES,
) -> i64 {
    guard bus.initialized && sink.is_open && !sink.paused && max_frames > 0 else {
        return 0;
    }
    guard sink.config.sample_rate == bus.config.sample_rate && sink.config.channels == 2 else {
        return 0;
    }
    let avail = sink.available_write();
    guard avail > 0 else { return 0; }

    var remaining = min(max_frames, avail);
    var total_pumped: i64       = 0;
    var chunk:        f32[2048] = [0.0; 2048];
    while remaining > 0 {
        let req = min(remaining, MIXER_BUS_PUMP_CHUNK_FRAMES);
        let rendered = bus.render_mix(chunk[0..(req * 2)]);
        if rendered <= 0 {
            break;
        }
        let wrote = sink.write_f32(chunk[0..(rendered * 2)]);
        if wrote <= 0 {
            break;
        }
        total_pumped += wrote;
        remaining -= wrote;
        if wrote < rendered || rendered < req {
            break;
        }
    }
    return total_pumped;
}

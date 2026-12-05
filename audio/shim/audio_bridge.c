// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// audio/shim/audio_bridge.c - Thin C11 OS audio sink bridge for kometa_audio.
//
// Compiles cleanly with `-std=c11 -Wall -Wextra -Werror` and `/std:c11` with
// zero link-time audio SDK dependencies:
// - Windows: dynamic `winmm.dll` (`LoadLibraryW` / `GetProcAddress`) waveOut
//   float32 (with automatic int16 PCM fallback) and event-driven feed thread.
// - Linux: dynamic `libpulse-simple.so.0` or `libasound.so.2` (`dlopen`/`dlsym`)
//   with POSIX pthread feed thread.
// - macOS: dynamic `AudioToolbox.framework` AudioQueue (`dlopen`/`dlsym`).
//
// In headless CI / server environments without audio hardware or daemons,
// `kometa_audio_native_open` fails closed and returns `0` without crashing.

#ifndef _WIN32
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#else
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif
#endif

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#elif _WIN32_WINNT < 0x0600
#undef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#include <windows.h>
#if defined(_MSC_VER) && !defined(__clang__)
#include <intrin.h>
#endif
#else
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <unistd.h>
#endif

// ============================================================================
// Goose <-> C ABI slice structs & configuration constants
// ============================================================================

typedef struct {
    const float *data;
    int64_t      len;
} KometaAudioF32Ro;

_Static_assert(sizeof(KometaAudioF32Ro) == 16, "KometaAudioF32Ro must match Goose slice ABI");

#define KOMETA_AUDIO_MAX_SLOTS       32u
#define KOMETA_AUDIO_MIN_RATE        8000u
#define KOMETA_AUDIO_MAX_RATE        192000u
#define KOMETA_AUDIO_MIN_CH          1u
#define KOMETA_AUDIO_MAX_CH          8u
#define KOMETA_AUDIO_RING_MIN_FRAMES 2u
#define KOMETA_AUDIO_RING_MAX_FRAMES (1u << 20)
#define KOMETA_AUDIO_CACHE_LINE      128u

#if defined(_MSC_VER) && !defined(__clang__)
#define KOMETA_ALIGN_CACHE __declspec(align(128))
#else
#define KOMETA_ALIGN_CACHE __attribute__((aligned(128)))
#endif

// ============================================================================
// Portable atomic helpers (MSVC intrinsics / GCC-Clang __atomic builtins)
// ============================================================================

static inline uint32_t k_load_u32_acq(const volatile uint32_t *p) {
#if defined(_MSC_VER) && !defined(__clang__)
    return (uint32_t)_InterlockedOr((volatile LONG *)p, 0);
#else
    return __atomic_load_n(p, __ATOMIC_ACQUIRE);
#endif
}

static inline void k_store_u32_rel(volatile uint32_t *p, uint32_t v) {
#if defined(_MSC_VER) && !defined(__clang__)
    (void)_InterlockedExchange((volatile LONG *)p, (LONG)v);
#else
    __atomic_store_n(p, v, __ATOMIC_RELEASE);
#endif
}

static inline uint64_t k_load_u64_rel(const volatile uint64_t *p) {
#if defined(_MSC_VER) && !defined(__clang__)
#if defined(_M_X64) || defined(_M_ARM64)
    return (uint64_t)ReadNoFence64((const volatile LONG64 *)p);
#else
    return (uint64_t)_InterlockedOr64((volatile LONG64 *)p, 0);
#endif
#else
    return __atomic_load_n(p, __ATOMIC_RELAXED);
#endif
}

static inline uint64_t k_load_u64_acq(const volatile uint64_t *p) {
#if defined(_MSC_VER) && !defined(__clang__)
#if defined(_M_ARM64)
    return (uint64_t)__ldar64((const volatile unsigned __int64 *)p);
#elif defined(_M_X64)
    return (uint64_t)ReadAcquire64((const volatile LONG64 *)p);
#else
    return (uint64_t)_InterlockedOr64((volatile LONG64 *)p, 0);
#endif
#else
    return __atomic_load_n(p, __ATOMIC_ACQUIRE);
#endif
}

static inline void k_store_u64_rel(volatile uint64_t *p, uint64_t v) {
#if defined(_MSC_VER) && !defined(__clang__)
#if defined(_M_ARM64)
    __stlr64((volatile unsigned __int64 *)p, v);
#elif defined(_M_X64)
    WriteRelease64((volatile LONG64 *)p, (LONG64)v);
#else
    (void)_InterlockedExchange64((volatile LONG64 *)p, (LONG64)v);
#endif
#else
    __atomic_store_n(p, v, __ATOMIC_RELEASE);
#endif
}

static inline void k_add_u64_rel(volatile uint64_t *p, uint64_t delta) {
    if (delta == 0u) {
        return;
    }
#if defined(_MSC_VER) && !defined(__clang__)
    (void)_InterlockedExchangeAdd64((volatile LONG64 *)p, (LONG64)delta);
#else
    (void)__atomic_fetch_add(p, delta, __ATOMIC_RELEASE);
#endif
}

// ============================================================================
// Sample sanitization and power-of-two helpers
// ============================================================================

static inline float k_sanitize_f32(float x) {
    uint32_t bits = 0;
    memcpy(&bits, &x, sizeof(bits));
    if ((bits & 0x7F800000u) == 0x7F800000u) {
        return 0.0f;
    }
    if (x > 1.0f) {
        return 1.0f;
    }
    if (x < -1.0f) {
        return -1.0f;
    }
    return x;
}

static inline int16_t k_f32_to_i16(float x) {
    float s = k_sanitize_f32(x);
    if (s >= 1.0f) {
        return 32767;
    }
    if (s <= -1.0f) {
        return -32768;
    }
    float scaled = s * 32767.0f;
    return (int16_t)(scaled >= 0.0f ? (scaled + 0.5f) : (scaled - 0.5f));
}

static uint32_t k_round_pow2_frames(uint32_t min_frames) {
    if (min_frames == 0u || min_frames > KOMETA_AUDIO_RING_MAX_FRAMES) {
        return 0u;
    }
    uint32_t cap = KOMETA_AUDIO_RING_MIN_FRAMES;
    while (cap < min_frames) {
        cap <<= 1;
    }
    return cap;
}

// ============================================================================
// Platform ABI definitions (loaded dynamically, zero SDK headers required)
// ============================================================================

#ifdef _WIN32

#define KOMETA_WIN_WAVE_MAPPER       ((UINT)-1)
#define KOMETA_WIN_WAVE_FORMAT_PCM   1u
#define KOMETA_WIN_WAVE_FORMAT_FLOAT 3u
#define KOMETA_WIN_CALLBACK_EVENT    0x00050000u
#define KOMETA_WIN_WHDR_DONE         0x00000001u
#define KOMETA_WIN_WHDR_PREPARED     0x00000002u
#define KOMETA_WIN_NUM_BUFS          4u

#pragma pack(push, 1)
typedef struct {
    uint16_t wFormatTag;
    uint16_t nChannels;
    uint32_t nSamplesPerSec;
    uint32_t nAvgBytesPerSec;
    uint16_t nBlockAlign;
    uint16_t wBitsPerSample;
    uint16_t cbSize;
} KometaWaveFormatEx;
#pragma pack(pop)

_Static_assert(sizeof(KometaWaveFormatEx) == 18, "WAVEFORMATEX ABI must be 18 bytes");

typedef struct KometaWaveHdr {
    char                 *lpData;
    uint32_t              dwBufferLength;
    uint32_t              dwBytesRecorded;
    uintptr_t             dwUser;
    uint32_t              dwFlags;
    uint32_t              dwLoops;
    struct KometaWaveHdr *lpNext;
    uintptr_t             reserved;
} KometaWaveHdr;

#if defined(_WIN64)
_Static_assert(sizeof(KometaWaveHdr) == 48, "WAVEHDR x64 ABI must be 48 bytes");
#else
_Static_assert(sizeof(KometaWaveHdr) == 32, "WAVEHDR x86 ABI must be 32 bytes");
#endif

typedef struct {
    HMODULE lib;
    UINT (WINAPI *waveOutGetNumDevs)(void);
    UINT (WINAPI *waveOutOpen)(
        void                   **phwo,
        UINT                     uDeviceID,
        const KometaWaveFormatEx *pwfx,
        uintptr_t                dwCallback,
        uintptr_t                dwInstance,
        uint32_t                 fdwOpen
    );
    UINT (WINAPI *waveOutClose)(void *hwo);
    UINT (WINAPI *waveOutPrepareHeader)(void *hwo, KometaWaveHdr *pwh, UINT cbwh);
    UINT (WINAPI *waveOutUnprepareHeader)(void *hwo, KometaWaveHdr *pwh, UINT cbwh);
    UINT (WINAPI *waveOutWrite)(void *hwo, KometaWaveHdr *pwh, UINT cbwh);
    UINT (WINAPI *waveOutPause)(void *hwo);
    UINT (WINAPI *waveOutRestart)(void *hwo);
    UINT (WINAPI *waveOutReset)(void *hwo);
} KometaWinmmApi;

typedef struct {
    KometaWinmmApi api;
    void          *hwo;
    HANDLE         done_event;
    HANDLE         wake_event;
    HANDLE         thread;
    int            is_float;
    uint32_t       chunk_frames;
    KometaWaveHdr  hdrs[KOMETA_WIN_NUM_BUFS];
    uint8_t       *bufs[KOMETA_WIN_NUM_BUFS];
    uint32_t       buf_frames_sent[KOMETA_WIN_NUM_BUFS];
    int            in_flight[KOMETA_WIN_NUM_BUFS];
} KometaWinAudio;

#elif defined(__APPLE__)

#define KOMETA_MAC_AUDIO_FMT_LPCM    0x6C70636Du
#define KOMETA_MAC_AUDIO_FLAG_FLOAT  1u
#define KOMETA_MAC_AUDIO_FLAG_PACKED 8u
#define KOMETA_MAC_NUM_BUFS          4u

typedef struct {
    double   mSampleRate;
    uint32_t mFormatID;
    uint32_t mFormatFlags;
    uint32_t mBytesPerPacket;
    uint32_t mFramesPerPacket;
    uint32_t mBytesPerFrame;
    uint32_t mChannelsPerFrame;
    uint32_t mBitsPerChannel;
    uint32_t mReserved;
} KometaAudioStreamBasicDesc;

_Static_assert(sizeof(KometaAudioStreamBasicDesc) == 40, "AudioStreamBasicDescription must be 40 bytes");

typedef struct {
    uint32_t    mAudioDataBytesCapacity;
    void       *mAudioData;
    uint32_t    mAudioDataByteSize;
    void       *mUserData;
    uint32_t    mPacketDescriptionCapacity;
    void       *mPacketDescriptions;
    uint32_t    mPacketDescriptionCount;
} KometaAudioQueueBuffer;

typedef void (*KometaAqOutputCb)(
    void                   *inUserData,
    void                   *inAQ,
    KometaAudioQueueBuffer *inBuffer
);

typedef struct {
    void     *lib;
    void     *queue;
    uint32_t  chunk_frames;
    KometaAudioQueueBuffer *bufs[KOMETA_MAC_NUM_BUFS];
    int32_t (*AudioQueueNewOutput)(
        const KometaAudioStreamBasicDesc *inFormat,
        KometaAqOutputCb                  inCallbackProc,
        void                             *inUserData,
        void                             *inCallbackRunLoop,
        void                             *inCallbackRunLoopMode,
        uint32_t                          inFlags,
        void                            **outAQ
    );
    int32_t (*AudioQueueDispose)(void *inAQ, uint8_t inImmediate);
    int32_t (*AudioQueueAllocateBuffer)(void *inAQ, uint32_t inBufferByteSize, KometaAudioQueueBuffer **outBuffer);
    int32_t (*AudioQueueFreeBuffer)(void *inAQ, KometaAudioQueueBuffer *inBuffer);
    int32_t (*AudioQueueEnqueueBuffer)(
        void                   *inAQ,
        KometaAudioQueueBuffer *inBuffer,
        uint32_t                inNumPacketDescs,
        const void             *inPacketDescs
    );
    int32_t (*AudioQueueStart)(void *inAQ, const void *inStartTime);
    int32_t (*AudioQueuePause)(void *inAQ);
    int32_t (*AudioQueueStop)(void *inAQ, uint8_t inImmediate);
} KometaMacAudio;

#else

// PulseAudio Simple ABI
enum {
    KOMETA_PA_STREAM_PLAYBACK  = 1,
    KOMETA_PA_SAMPLE_FLOAT32LE = 5
};

typedef struct {
    int32_t  format;
    uint32_t rate;
    uint8_t  channels;
} KometaPaSampleSpec;

typedef struct {
    uint32_t maxlength;
    uint32_t tlength;
    uint32_t prebuf;
    uint32_t minreq;
    uint32_t fragsize;
} KometaPaBufferAttr;

// ALSA PCM ABI
enum {
    KOMETA_SND_PCM_STREAM_PLAYBACK        = 0,
    KOMETA_SND_PCM_FORMAT_S16_LE          = 2,
    KOMETA_SND_PCM_FORMAT_FLOAT_LE        = 14,
    KOMETA_SND_PCM_ACCESS_RW_INTERLEAVED  = 3
};

enum {
    KOMETA_LINUX_NONE  = 0,
    KOMETA_LINUX_PULSE = 1,
    KOMETA_LINUX_ALSA  = 2
};

typedef struct {
    int             backend;
    void           *lib;
    pthread_t       thread;
    int             thread_started;
    pthread_mutex_t mu;
    pthread_cond_t  cv;
    int             mu_init;
    int             cv_init;
    uint32_t        chunk_frames;
    void           *scratch;

    // PulseAudio Simple
    void *pa;
    void *(*pa_simple_new)(
        const char               *server,
        const char               *name,
        int32_t                   dir,
        const char               *dev,
        const char               *stream_name,
        const KometaPaSampleSpec *ss,
        const void               *map,
        const KometaPaBufferAttr *attr,
        int                      *error
    );
    void (*pa_simple_free)(void *s);
    int  (*pa_simple_write)(void *s, const void *data, size_t bytes, int *error);
    int  (*pa_simple_flush)(void *s, int *error);

    // ALSA
    void *alsa;
    int   alsa_is_float;
    int  (*snd_pcm_open)(void **pcmp, const char *name, int stream, int mode);
    int  (*snd_pcm_close)(void *pcm);
    int  (*snd_pcm_set_params)(
        void         *pcm,
        int           format,
        int           access,
        unsigned int  channels,
        unsigned int  rate,
        int           soft_resample,
        unsigned int  latency
    );
    long (*snd_pcm_writei)(void *pcm, const void *buffer, unsigned long size);
    int  (*snd_pcm_prepare)(void *pcm);
    int  (*snd_pcm_drop)(void *pcm);
    int  (*snd_pcm_pause)(void *pcm, int enable);
    int  (*snd_pcm_resume)(void *pcm);
} KometaLinuxAudio;

#endif

// ============================================================================
// Sink slot table & lock-free C11 SPSC ring buffer
// ============================================================================

typedef struct {
    int      active;
    uint32_t generation;
    uint32_t sample_rate;
    uint32_t channels;
    uint32_t capacity_frames;
    uint32_t mask;
    float   *samples;

    KOMETA_ALIGN_CACHE volatile uint64_t write_cursor;
    uint8_t pad_w[KOMETA_AUDIO_CACHE_LINE - sizeof(uint64_t)];

    KOMETA_ALIGN_CACHE volatile uint64_t read_cursor;
    volatile uint64_t                    completed_frames;
    uint8_t pad_r[KOMETA_AUDIO_CACHE_LINE - 2u * sizeof(uint64_t)];

    volatile uint64_t overflow_frames;
    volatile uint64_t underrun_frames;
    volatile uint32_t paused;
    volatile uint32_t stop_flag;

#ifdef _WIN32
    KometaWinAudio win;
#elif defined(__APPLE__)
    KometaMacAudio mac;
#else
    KometaLinuxAudio lin;
#endif
} KometaAudioSlot;

static KometaAudioSlot g_slots[KOMETA_AUDIO_MAX_SLOTS];
static uint32_t        g_slot_gen[KOMETA_AUDIO_MAX_SLOTS];

#ifdef _WIN32
static INIT_ONCE        g_mu_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_table_mu;

static BOOL CALLBACK k_init_table_mu(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)param;
    (void)ctx;
    InitializeCriticalSection(&g_table_mu);
    return TRUE;
}

static void k_lock_table(void) {
    InitOnceExecuteOnce(&g_mu_once, k_init_table_mu, NULL, NULL);
    EnterCriticalSection(&g_table_mu);
}

static void k_unlock_table(void) {
    LeaveCriticalSection(&g_table_mu);
}
#else
static pthread_mutex_t g_table_mu = PTHREAD_MUTEX_INITIALIZER;

static void k_lock_table(void) {
    pthread_mutex_lock(&g_table_mu);
}

static void k_unlock_table(void) {
    pthread_mutex_unlock(&g_table_mu);
}
#endif

static uint64_t k_make_handle(uint32_t idx, uint32_t gen) {
    return (((uint64_t)gen) << 32) | (uint64_t)(idx + 1u);
}

static KometaAudioSlot *k_lookup_slot_locked(uint64_t handle) {
    if (handle == 0u) {
        return NULL;
    }
    uint32_t low = (uint32_t)(handle & 0xFFFFFFFFu);
    uint32_t gen = (uint32_t)(handle >> 32);
    if (low == 0u || low > KOMETA_AUDIO_MAX_SLOTS || gen == 0u) {
        return NULL;
    }
    KometaAudioSlot *slot = &g_slots[low - 1u];
    if (!slot->active || slot->generation != gen) {
        return NULL;
    }
    return slot;
}

static uint64_t k_ring_available_read(const KometaAudioSlot *slot) {
    uint64_t w = k_load_u64_acq(&slot->write_cursor);
    uint64_t r = k_load_u64_acq(&slot->read_cursor);
    if (w <= r) {
        return 0u;
    }
    uint64_t diff = w - r;
    return (diff > (uint64_t)slot->capacity_frames) ? (uint64_t)slot->capacity_frames : diff;
}

static uint32_t k_ring_pop_converted(
    KometaAudioSlot *slot,
    void            *dst,
    uint32_t         want_frames,
    int              as_float
) {
    if (!slot || !slot->samples || !dst || want_frames == 0u) {
        return 0u;
    }
    uint64_t r = k_load_u64_rel(&slot->read_cursor);
    uint64_t w = k_load_u64_acq(&slot->write_cursor);
    if (w <= r) {
        return 0u;
    }
    uint64_t avail = w - r;
    if (avail > (uint64_t)slot->capacity_frames) {
        avail = (uint64_t)slot->capacity_frames;
    }
    uint32_t take = (avail < (uint64_t)want_frames) ? (uint32_t)avail : want_frames;
    if (take == 0u) {
        return 0u;
    }

    uint32_t ch = slot->channels;
    uint32_t cap = slot->capacity_frames;
    uint32_t start_slot = (uint32_t)(r & (uint64_t)slot->mask);
    uint32_t first_frames = (take <= (cap - start_slot)) ? take : (cap - start_slot);
    uint32_t second_frames = take - first_frames;

    if (as_float) {
        float *out = (float *)dst;
        size_t n1 = (size_t)first_frames * (size_t)ch;
        size_t off1 = (size_t)start_slot * (size_t)ch;
        for (size_t i = 0; i < n1; i++) {
            out[i] = k_sanitize_f32(slot->samples[off1 + i]);
        }
        size_t n2 = (size_t)second_frames * (size_t)ch;
        for (size_t i = 0; i < n2; i++) {
            out[n1 + i] = k_sanitize_f32(slot->samples[i]);
        }
    } else {
        int16_t *out = (int16_t *)dst;
        size_t n1 = (size_t)first_frames * (size_t)ch;
        size_t off1 = (size_t)start_slot * (size_t)ch;
        for (size_t i = 0; i < n1; i++) {
            out[i] = k_f32_to_i16(slot->samples[off1 + i]);
        }
        size_t n2 = (size_t)second_frames * (size_t)ch;
        for (size_t i = 0; i < n2; i++) {
            out[n1 + i] = k_f32_to_i16(slot->samples[i]);
        }
    }

    k_store_u64_rel(&slot->read_cursor, r + (uint64_t)take);
    return take;
}

static uint32_t k_choose_chunk_frames(uint32_t cap_frames) {
    uint32_t chunk = cap_frames / 4u;
    if (chunk < 256u) {
        chunk = (cap_frames < 256u) ? cap_frames : 256u;
    }
    if (chunk > 2048u) {
        chunk = 2048u;
    }
    if (chunk == 0u) {
        chunk = 1u;
    }
    return chunk;
}

static int k_load_sym(void *lib, void *fn_ptr_out, const char *name) {
#ifdef _WIN32
    FARPROC raw = GetProcAddress((HMODULE)lib, name);
    if (!raw) {
        return 0;
    }
    _Static_assert(sizeof(FARPROC) == sizeof(void *), "FARPROC size mismatch");
    memcpy(fn_ptr_out, &raw, sizeof(raw));
    return 1;
#else
    void *raw = dlsym(lib, name);
    if (!raw) {
        return 0;
    }
    memcpy(fn_ptr_out, &raw, sizeof(raw));
    return 1;
#endif
}

// ============================================================================
// Windows dynamic winmm.dll backend
// ============================================================================

#ifdef _WIN32

static int k_win_load_api(KometaWinmmApi *api) {
    memset(api, 0, sizeof(*api));
    HMODULE lib = LoadLibraryW(L"winmm.dll");
    if (!lib) {
        return 0;
    }
    api->lib = lib;
    if (!k_load_sym(lib, &api->waveOutGetNumDevs, "waveOutGetNumDevs") ||
        !k_load_sym(lib, &api->waveOutOpen, "waveOutOpen") ||
        !k_load_sym(lib, &api->waveOutClose, "waveOutClose") ||
        !k_load_sym(lib, &api->waveOutPrepareHeader, "waveOutPrepareHeader") ||
        !k_load_sym(lib, &api->waveOutUnprepareHeader, "waveOutUnprepareHeader") ||
        !k_load_sym(lib, &api->waveOutWrite, "waveOutWrite") ||
        !k_load_sym(lib, &api->waveOutPause, "waveOutPause") ||
        !k_load_sym(lib, &api->waveOutRestart, "waveOutRestart") ||
        !k_load_sym(lib, &api->waveOutReset, "waveOutReset")) {
        FreeLibrary(lib);
        memset(api, 0, sizeof(*api));
        return 0;
    }
    return 1;
}

static DWORD WINAPI k_win_feed_thread(LPVOID param) {
    KometaAudioSlot *slot = (KometaAudioSlot *)param;
    HANDLE handles[2] = { slot->win.done_event, slot->win.wake_event };

    while (k_load_u32_acq(&slot->stop_flag) == 0u) {
        for (uint32_t i = 0; i < KOMETA_WIN_NUM_BUFS; i++) {
            if (slot->win.in_flight[i] &&
                (slot->win.hdrs[i].dwFlags & KOMETA_WIN_WHDR_DONE) != 0u) {
                slot->win.in_flight[i] = 0;
                uint32_t done_f = slot->win.buf_frames_sent[i];
                slot->win.buf_frames_sent[i] = 0;
                k_add_u64_rel(&slot->completed_frames, (uint64_t)done_f);
            }
        }

        if (k_load_u32_acq(&slot->paused) == 0u) {
            for (uint32_t i = 0; i < KOMETA_WIN_NUM_BUFS; i++) {
                if (slot->win.in_flight[i]) {
                    continue;
                }
                uint64_t avail = k_ring_available_read(slot);
                if (avail == 0u) {
                    break;
                }
                uint32_t want = slot->win.chunk_frames;
                uint32_t take = (avail < (uint64_t)want) ? (uint32_t)avail : want;
                uint32_t got = k_ring_pop_converted(
                    slot,
                    slot->win.bufs[i],
                    take,
                    slot->win.is_float
                );
                if (got == 0u) {
                    break;
                }
                uint32_t frame_bytes = slot->channels * (slot->win.is_float ? 4u : 2u);
                slot->win.hdrs[i].dwBufferLength = got * frame_bytes;
                slot->win.buf_frames_sent[i] = got;
                slot->win.in_flight[i] = 1;
                if (slot->win.api.waveOutWrite(
                        slot->win.hwo,
                        &slot->win.hdrs[i],
                        (UINT)sizeof(KometaWaveHdr)) != 0u) {
                    slot->win.in_flight[i] = 0;
                    slot->win.buf_frames_sent[i] = 0;
                    k_add_u64_rel(&slot->completed_frames, (uint64_t)got);
                    break;
                }
            }
        }

        if (k_load_u32_acq(&slot->stop_flag) != 0u) {
            break;
        }
        WaitForMultipleObjects(2u, handles, FALSE, 50u);
    }
    return 0;
}

static void k_win_cleanup(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->stop_flag, 1u);
    if (slot->win.wake_event) {
        SetEvent(slot->win.wake_event);
    }
    if (slot->win.thread) {
        WaitForSingleObject(slot->win.thread, 3000u);
        CloseHandle(slot->win.thread);
        slot->win.thread = NULL;
    }
    if (slot->win.hwo && slot->win.api.waveOutReset) {
        slot->win.api.waveOutReset(slot->win.hwo);
    }
    for (uint32_t i = 0; i < KOMETA_WIN_NUM_BUFS; i++) {
        if (slot->win.hwo &&
            (slot->win.hdrs[i].dwFlags & KOMETA_WIN_WHDR_PREPARED) != 0u &&
            slot->win.api.waveOutUnprepareHeader) {
            slot->win.api.waveOutUnprepareHeader(
                slot->win.hwo,
                &slot->win.hdrs[i],
                (UINT)sizeof(KometaWaveHdr)
            );
        }
        if (slot->win.bufs[i]) {
            free(slot->win.bufs[i]);
            slot->win.bufs[i] = NULL;
        }
        memset(&slot->win.hdrs[i], 0, sizeof(slot->win.hdrs[i]));
        slot->win.buf_frames_sent[i] = 0;
        slot->win.in_flight[i] = 0;
    }
    if (slot->win.hwo && slot->win.api.waveOutClose) {
        slot->win.api.waveOutClose(slot->win.hwo);
        slot->win.hwo = NULL;
    }
    if (slot->win.done_event) {
        CloseHandle(slot->win.done_event);
        slot->win.done_event = NULL;
    }
    if (slot->win.wake_event) {
        CloseHandle(slot->win.wake_event);
        slot->win.wake_event = NULL;
    }
    if (slot->win.api.lib) {
        FreeLibrary(slot->win.api.lib);
        memset(&slot->win.api, 0, sizeof(slot->win.api));
    }
}

static int k_platform_probe(void) {
    KometaWinmmApi api;
    if (!k_win_load_api(&api)) {
        return 0;
    }
    UINT devs = api.waveOutGetNumDevs();
    FreeLibrary(api.lib);
    return devs > 0u ? 1 : 0;
}

static int k_platform_open(KometaAudioSlot *slot) {
    if (!k_win_load_api(&slot->win.api)) {
        return 0;
    }
    if (slot->win.api.waveOutGetNumDevs() == 0u) {
        k_win_cleanup(slot);
        return 0;
    }

    slot->win.done_event = CreateEventW(NULL, FALSE, FALSE, NULL);
    slot->win.wake_event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!slot->win.done_event || !slot->win.wake_event) {
        k_win_cleanup(slot);
        return 0;
    }

    KometaWaveFormatEx wfx;
    memset(&wfx, 0, sizeof(wfx));
    wfx.wFormatTag = (uint16_t)KOMETA_WIN_WAVE_FORMAT_FLOAT;
    wfx.nChannels = (uint16_t)slot->channels;
    wfx.nSamplesPerSec = slot->sample_rate;
    wfx.wBitsPerSample = 32u;
    wfx.nBlockAlign = (uint16_t)(slot->channels * 4u);
    wfx.nAvgBytesPerSec = slot->sample_rate * (uint32_t)wfx.nBlockAlign;
    wfx.cbSize = 0u;

    slot->win.is_float = 1;
    UINT rc = slot->win.api.waveOutOpen(
        &slot->win.hwo,
        KOMETA_WIN_WAVE_MAPPER,
        &wfx,
        (uintptr_t)slot->win.done_event,
        0u,
        KOMETA_WIN_CALLBACK_EVENT
    );
    if (rc != 0u) {
        wfx.wFormatTag = (uint16_t)KOMETA_WIN_WAVE_FORMAT_PCM;
        wfx.wBitsPerSample = 16u;
        wfx.nBlockAlign = (uint16_t)(slot->channels * 2u);
        wfx.nAvgBytesPerSec = slot->sample_rate * (uint32_t)wfx.nBlockAlign;
        slot->win.is_float = 0;
        rc = slot->win.api.waveOutOpen(
            &slot->win.hwo,
            KOMETA_WIN_WAVE_MAPPER,
            &wfx,
            (uintptr_t)slot->win.done_event,
            0u,
            KOMETA_WIN_CALLBACK_EVENT
        );
    }
    if (rc != 0u || !slot->win.hwo) {
        k_win_cleanup(slot);
        return 0;
    }

    uint32_t chunk_frames = k_choose_chunk_frames(slot->capacity_frames);
    slot->win.chunk_frames = chunk_frames;
    size_t buf_bytes = (size_t)chunk_frames * (size_t)slot->channels * (slot->win.is_float ? 4u : 2u);

    for (uint32_t i = 0; i < KOMETA_WIN_NUM_BUFS; i++) {
        slot->win.bufs[i] = (uint8_t *)calloc(1u, buf_bytes);
        if (!slot->win.bufs[i]) {
            k_win_cleanup(slot);
            return 0;
        }
        slot->win.hdrs[i].lpData = (char *)slot->win.bufs[i];
        slot->win.hdrs[i].dwBufferLength = (uint32_t)buf_bytes;
        if (slot->win.api.waveOutPrepareHeader(
                slot->win.hwo,
                &slot->win.hdrs[i],
                (UINT)sizeof(KometaWaveHdr)) != 0u) {
            k_win_cleanup(slot);
            return 0;
        }
    }

    slot->win.thread = CreateThread(NULL, 0u, k_win_feed_thread, slot, 0u, NULL);
    if (!slot->win.thread) {
        k_win_cleanup(slot);
        return 0;
    }
    return 1;
}

static void k_platform_notify_write(KometaAudioSlot *slot) {
    if (slot->win.wake_event) {
        SetEvent(slot->win.wake_event);
    }
}

static int k_platform_pause(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->paused, 1u);
    if (slot->win.hwo && slot->win.api.waveOutPause) {
        (void)slot->win.api.waveOutPause(slot->win.hwo);
    }
    if (slot->win.wake_event) {
        SetEvent(slot->win.wake_event);
    }
    return 1;
}

static int k_platform_resume(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->paused, 0u);
    if (slot->win.hwo && slot->win.api.waveOutRestart) {
        (void)slot->win.api.waveOutRestart(slot->win.hwo);
    }
    if (slot->win.wake_event) {
        SetEvent(slot->win.wake_event);
    }
    return 1;
}

static void k_platform_close(KometaAudioSlot *slot) {
    k_win_cleanup(slot);
}

// ============================================================================
// macOS dynamic AudioToolbox (AudioQueue) backend
// ============================================================================

#elif defined(__APPLE__)

static void k_mac_aq_callback(
    void                   *inUserData,
    void                   *inAQ,
    KometaAudioQueueBuffer *inBuffer
) {
    KometaAudioSlot *slot = (KometaAudioSlot *)inUserData;
    if (!slot || !inBuffer) {
        return;
    }
    uint32_t prev_frames = (uint32_t)(uintptr_t)inBuffer->mUserData;
    if (prev_frames > 0u) {
        k_add_u64_rel(&slot->completed_frames, (uint64_t)prev_frames);
        inBuffer->mUserData = NULL;
    }
    if (k_load_u32_acq(&slot->stop_flag) != 0u) {
        return;
    }

    uint32_t want = slot->mac.chunk_frames;
    uint32_t ch = slot->channels;
    uint32_t got = 0u;
    if (k_load_u32_acq(&slot->paused) == 0u) {
        got = k_ring_pop_converted(slot, inBuffer->mAudioData, want, 1);
    }
    if (got > 0u) {
        inBuffer->mAudioDataByteSize = got * ch * 4u;
        inBuffer->mUserData = (void *)(uintptr_t)got;
    } else {
        uint32_t idle_frames = want < 256u ? want : 256u;
        memset(inBuffer->mAudioData, 0, (size_t)idle_frames * (size_t)ch * 4u);
        inBuffer->mAudioDataByteSize = idle_frames * ch * 4u;
        inBuffer->mUserData = NULL;
    }
    (void)slot->mac.AudioQueueEnqueueBuffer(inAQ, inBuffer, 0u, NULL);
}

static void k_mac_cleanup(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->stop_flag, 1u);
    if (slot->mac.queue) {
        if (slot->mac.AudioQueueStop) {
            (void)slot->mac.AudioQueueStop(slot->mac.queue, 1u);
        }
        for (uint32_t i = 0; i < KOMETA_MAC_NUM_BUFS; i++) {
            if (slot->mac.bufs[i] && slot->mac.AudioQueueFreeBuffer) {
                (void)slot->mac.AudioQueueFreeBuffer(slot->mac.queue, slot->mac.bufs[i]);
                slot->mac.bufs[i] = NULL;
            }
        }
        if (slot->mac.AudioQueueDispose) {
            (void)slot->mac.AudioQueueDispose(slot->mac.queue, 1u);
        }
        slot->mac.queue = NULL;
    }
    if (slot->mac.lib) {
        dlclose(slot->mac.lib);
        memset(&slot->mac, 0, sizeof(slot->mac));
    }
}

static int k_mac_load_api(KometaMacAudio *mac) {
    memset(mac, 0, sizeof(*mac));
    void *lib = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        return 0;
    }
    mac->lib = lib;
    if (!k_load_sym(lib, &mac->AudioQueueNewOutput, "AudioQueueNewOutput") ||
        !k_load_sym(lib, &mac->AudioQueueDispose, "AudioQueueDispose") ||
        !k_load_sym(lib, &mac->AudioQueueAllocateBuffer, "AudioQueueAllocateBuffer") ||
        !k_load_sym(lib, &mac->AudioQueueFreeBuffer, "AudioQueueFreeBuffer") ||
        !k_load_sym(lib, &mac->AudioQueueEnqueueBuffer, "AudioQueueEnqueueBuffer") ||
        !k_load_sym(lib, &mac->AudioQueueStart, "AudioQueueStart") ||
        !k_load_sym(lib, &mac->AudioQueuePause, "AudioQueuePause") ||
        !k_load_sym(lib, &mac->AudioQueueStop, "AudioQueueStop")) {
        dlclose(lib);
        memset(mac, 0, sizeof(*mac));
        return 0;
    }
    return 1;
}

static int k_platform_probe(void) {
    KometaMacAudio mac;
    if (!k_mac_load_api(&mac)) {
        return 0;
    }
    dlclose(mac.lib);
    return 1;
}

static int k_platform_open(KometaAudioSlot *slot) {
    if (!k_mac_load_api(&slot->mac)) {
        return 0;
    }
    KometaAudioStreamBasicDesc asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = (double)slot->sample_rate;
    asbd.mFormatID = KOMETA_MAC_AUDIO_FMT_LPCM;
    asbd.mFormatFlags = KOMETA_MAC_AUDIO_FLAG_FLOAT | KOMETA_MAC_AUDIO_FLAG_PACKED;
    asbd.mChannelsPerFrame = slot->channels;
    asbd.mBitsPerChannel = 32u;
    asbd.mFramesPerPacket = 1u;
    asbd.mBytesPerFrame = slot->channels * 4u;
    asbd.mBytesPerPacket = asbd.mBytesPerFrame;

    if (slot->mac.AudioQueueNewOutput(
            &asbd,
            k_mac_aq_callback,
            slot,
            NULL,
            NULL,
            0u,
            &slot->mac.queue) != 0 ||
        !slot->mac.queue) {
        k_mac_cleanup(slot);
        return 0;
    }

    uint32_t chunk_frames = k_choose_chunk_frames(slot->capacity_frames);
    slot->mac.chunk_frames = chunk_frames;
    uint32_t buf_bytes = chunk_frames * slot->channels * 4u;
    uint32_t prime_frames = chunk_frames < 256u ? chunk_frames : 256u;

    for (uint32_t i = 0; i < KOMETA_MAC_NUM_BUFS; i++) {
        if (slot->mac.AudioQueueAllocateBuffer(
                slot->mac.queue,
                buf_bytes,
                &slot->mac.bufs[i]) != 0 ||
            !slot->mac.bufs[i]) {
            k_mac_cleanup(slot);
            return 0;
        }
        memset(slot->mac.bufs[i]->mAudioData, 0, (size_t)prime_frames * (size_t)slot->channels * 4u);
        slot->mac.bufs[i]->mAudioDataByteSize = prime_frames * slot->channels * 4u;
        slot->mac.bufs[i]->mUserData = NULL;
        if (slot->mac.AudioQueueEnqueueBuffer(slot->mac.queue, slot->mac.bufs[i], 0u, NULL) != 0) {
            k_mac_cleanup(slot);
            return 0;
        }
    }

    if (slot->mac.AudioQueueStart(slot->mac.queue, NULL) != 0) {
        k_mac_cleanup(slot);
        return 0;
    }
    return 1;
}

static void k_platform_notify_write(KometaAudioSlot *slot) {
    (void)slot;
}

static int k_platform_pause(KometaAudioSlot *slot) {
    if (slot->mac.queue && slot->mac.AudioQueuePause) {
        if (slot->mac.AudioQueuePause(slot->mac.queue) != 0) {
            return 0;
        }
    }
    k_store_u32_rel(&slot->paused, 1u);
    return 1;
}

static int k_platform_resume(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->paused, 0u);
    if (slot->mac.queue && slot->mac.AudioQueueStart) {
        if (slot->mac.AudioQueueStart(slot->mac.queue, NULL) != 0) {
            k_store_u32_rel(&slot->paused, 1u);
            return 0;
        }
    }
    return 1;
}

static void k_platform_close(KometaAudioSlot *slot) {
    k_mac_cleanup(slot);
}

// ============================================================================
// Linux dynamic PulseAudio Simple / ALSA backend
// ============================================================================

#else

static void *k_linux_feed_thread(void *param) {
    KometaAudioSlot *slot = (KometaAudioSlot *)param;
    uint32_t chunk_frames = slot->lin.chunk_frames;

    while (k_load_u32_acq(&slot->stop_flag) == 0u) {
        if (k_load_u32_acq(&slot->paused) != 0u || k_ring_available_read(slot) == 0u) {
            pthread_mutex_lock(&slot->lin.mu);
            while (k_load_u32_acq(&slot->stop_flag) == 0u &&
                   (k_load_u32_acq(&slot->paused) != 0u || k_ring_available_read(slot) == 0u)) {
                pthread_cond_wait(&slot->lin.cv, &slot->lin.mu);
            }
            pthread_mutex_unlock(&slot->lin.mu);
            continue;
        }

        uint64_t avail = k_ring_available_read(slot);
        uint32_t want = (avail < (uint64_t)chunk_frames) ? (uint32_t)avail : chunk_frames;
        if (want == 0u) {
            continue;
        }

        if (slot->lin.backend == KOMETA_LINUX_PULSE) {
            uint32_t got = k_ring_pop_converted(slot, slot->lin.scratch, want, 1);
            if (got > 0u) {
                int pa_err = 0;
                size_t bytes = (size_t)got * (size_t)slot->channels * sizeof(float);
                (void)slot->lin.pa_simple_write(slot->lin.pa, slot->lin.scratch, bytes, &pa_err);
                k_add_u64_rel(&slot->completed_frames, (uint64_t)got);
            }
        } else if (slot->lin.backend == KOMETA_LINUX_ALSA) {
            uint32_t got = k_ring_pop_converted(slot, slot->lin.scratch, want, slot->lin.alsa_is_float);
            if (got > 0u) {
                size_t stride = (size_t)slot->channels * (slot->lin.alsa_is_float ? 4u : 2u);
                const uint8_t *ptr = (const uint8_t *)slot->lin.scratch;
                uint32_t remaining = got;
                while (remaining > 0u && k_load_u32_acq(&slot->stop_flag) == 0u) {
                    long rc = slot->lin.snd_pcm_writei(slot->lin.alsa, ptr, (unsigned long)remaining);
                    if (rc < 0) {
                        if (rc == (long)(-EPIPE) && slot->lin.snd_pcm_prepare) {
                            (void)slot->lin.snd_pcm_prepare(slot->lin.alsa);
                            continue;
                        }
#ifdef ESTRPIPE
                        if (rc == (long)(-ESTRPIPE) && slot->lin.snd_pcm_resume) {
                            if (slot->lin.snd_pcm_resume(slot->lin.alsa) < 0 && slot->lin.snd_pcm_prepare) {
                                (void)slot->lin.snd_pcm_prepare(slot->lin.alsa);
                            }
                            continue;
                        }
#endif
                        break;
                    }
                    uint32_t wrote = (uint32_t)rc;
                    if (wrote == 0u) {
                        break;
                    }
                    ptr += (size_t)wrote * stride;
                    remaining -= wrote;
                    k_add_u64_rel(&slot->completed_frames, (uint64_t)wrote);
                }
                if (remaining > 0u) {
                    k_add_u64_rel(&slot->completed_frames, (uint64_t)remaining);
                }
            }
        }
    }
    return NULL;
}

static void k_linux_cleanup(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->stop_flag, 1u);
    if (slot->lin.mu_init && slot->lin.cv_init) {
        pthread_mutex_lock(&slot->lin.mu);
        pthread_cond_signal(&slot->lin.cv);
        pthread_mutex_unlock(&slot->lin.mu);
    }
    if (slot->lin.thread_started) {
        pthread_join(slot->lin.thread, NULL);
        slot->lin.thread_started = 0;
    }
    if (slot->lin.pa) {
        int err = 0;
        if (slot->lin.pa_simple_flush) {
            (void)slot->lin.pa_simple_flush(slot->lin.pa, &err);
        }
        if (slot->lin.pa_simple_free) {
            slot->lin.pa_simple_free(slot->lin.pa);
        }
        slot->lin.pa = NULL;
    }
    if (slot->lin.alsa) {
        if (slot->lin.snd_pcm_drop) {
            (void)slot->lin.snd_pcm_drop(slot->lin.alsa);
        }
        if (slot->lin.snd_pcm_close) {
            (void)slot->lin.snd_pcm_close(slot->lin.alsa);
        }
        slot->lin.alsa = NULL;
    }
    if (slot->lin.scratch) {
        free(slot->lin.scratch);
        slot->lin.scratch = NULL;
    }
    if (slot->lin.cv_init) {
        pthread_cond_destroy(&slot->lin.cv);
        slot->lin.cv_init = 0;
    }
    if (slot->lin.mu_init) {
        pthread_mutex_destroy(&slot->lin.mu);
        slot->lin.mu_init = 0;
    }
    if (slot->lin.lib) {
        dlclose(slot->lin.lib);
        slot->lin.lib = NULL;
    }
    slot->lin.backend = KOMETA_LINUX_NONE;
}

static int k_linux_try_open_pulse(KometaAudioSlot *slot) {
    void *lib = dlopen("libpulse-simple.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        return 0;
    }
    slot->lin.lib = lib;
    if (!k_load_sym(lib, &slot->lin.pa_simple_new, "pa_simple_new") ||
        !k_load_sym(lib, &slot->lin.pa_simple_free, "pa_simple_free") ||
        !k_load_sym(lib, &slot->lin.pa_simple_write, "pa_simple_write") ||
        !k_load_sym(lib, &slot->lin.pa_simple_flush, "pa_simple_flush")) {
        dlclose(lib);
        slot->lin.lib = NULL;
        return 0;
    }

    KometaPaSampleSpec ss;
    ss.format = KOMETA_PA_SAMPLE_FLOAT32LE;
    ss.rate = slot->sample_rate;
    ss.channels = (uint8_t)slot->channels;

    uint32_t frame_bytes = slot->channels * 4u;
    uint32_t tlen = slot->lin.chunk_frames * 2u * frame_bytes;
    KometaPaBufferAttr attr;
    attr.maxlength = (uint32_t)-1;
    attr.tlength = tlen;
    attr.prebuf = (uint32_t)-1;
    attr.minreq = (uint32_t)-1;
    attr.fragsize = (uint32_t)-1;

    int err = 0;
    slot->lin.pa = slot->lin.pa_simple_new(
        NULL,
        "kometa-fm",
        KOMETA_PA_STREAM_PLAYBACK,
        NULL,
        "audio",
        &ss,
        NULL,
        &attr,
        &err
    );
    if (!slot->lin.pa) {
        dlclose(lib);
        slot->lin.lib = NULL;
        return 0;
    }
    slot->lin.backend = KOMETA_LINUX_PULSE;
    return 1;
}

static int k_linux_try_open_alsa(KometaAudioSlot *slot) {
    void *lib = dlopen("libasound.so.2", RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        return 0;
    }
    slot->lin.lib = lib;
    if (!k_load_sym(lib, &slot->lin.snd_pcm_open, "snd_pcm_open") ||
        !k_load_sym(lib, &slot->lin.snd_pcm_close, "snd_pcm_close") ||
        !k_load_sym(lib, &slot->lin.snd_pcm_set_params, "snd_pcm_set_params") ||
        !k_load_sym(lib, &slot->lin.snd_pcm_writei, "snd_pcm_writei") ||
        !k_load_sym(lib, &slot->lin.snd_pcm_prepare, "snd_pcm_prepare") ||
        !k_load_sym(lib, &slot->lin.snd_pcm_drop, "snd_pcm_drop")) {
        dlclose(lib);
        slot->lin.lib = NULL;
        return 0;
    }
    (void)k_load_sym(lib, &slot->lin.snd_pcm_pause, "snd_pcm_pause");
    (void)k_load_sym(lib, &slot->lin.snd_pcm_resume, "snd_pcm_resume");

    if (slot->lin.snd_pcm_open(&slot->lin.alsa, "default", KOMETA_SND_PCM_STREAM_PLAYBACK, 0) < 0 ||
        !slot->lin.alsa) {
        slot->lin.alsa = NULL;
        dlclose(lib);
        slot->lin.lib = NULL;
        return 0;
    }

    unsigned int latency_us = (unsigned int)(((uint64_t)slot->capacity_frames * 1000000ULL) / slot->sample_rate);
    if (latency_us < 20000u) {
        latency_us = 20000u;
    }

    slot->lin.alsa_is_float = 1;
    if (slot->lin.snd_pcm_set_params(
            slot->lin.alsa,
            KOMETA_SND_PCM_FORMAT_FLOAT_LE,
            KOMETA_SND_PCM_ACCESS_RW_INTERLEAVED,
            slot->channels,
            slot->sample_rate,
            1,
            latency_us) < 0) {
        slot->lin.alsa_is_float = 0;
        if (slot->lin.snd_pcm_set_params(
                slot->lin.alsa,
                KOMETA_SND_PCM_FORMAT_S16_LE,
                KOMETA_SND_PCM_ACCESS_RW_INTERLEAVED,
                slot->channels,
                slot->sample_rate,
                1,
                latency_us) < 0) {
            slot->lin.snd_pcm_close(slot->lin.alsa);
            slot->lin.alsa = NULL;
            dlclose(lib);
            slot->lin.lib = NULL;
            return 0;
        }
    }

    slot->lin.backend = KOMETA_LINUX_ALSA;
    return 1;
}

static int k_platform_probe(void) {
    KometaAudioSlot probe_slot;
    memset(&probe_slot, 0, sizeof(probe_slot));
    probe_slot.sample_rate = 48000u;
    probe_slot.channels = 2u;
    probe_slot.capacity_frames = 2048u;
    probe_slot.lin.chunk_frames = 512u;
    if (k_linux_try_open_pulse(&probe_slot)) {
        k_linux_cleanup(&probe_slot);
        return 1;
    }
    if (k_linux_try_open_alsa(&probe_slot)) {
        k_linux_cleanup(&probe_slot);
        return 1;
    }
    return 0;
}

static int k_platform_open(KometaAudioSlot *slot) {
    uint32_t chunk_frames = k_choose_chunk_frames(slot->capacity_frames);
    slot->lin.chunk_frames = chunk_frames;
    slot->lin.scratch = calloc((size_t)chunk_frames * (size_t)slot->channels, sizeof(float));
    if (!slot->lin.scratch) {
        return 0;
    }
    if (pthread_mutex_init(&slot->lin.mu, NULL) != 0) {
        k_linux_cleanup(slot);
        return 0;
    }
    slot->lin.mu_init = 1;
    if (pthread_cond_init(&slot->lin.cv, NULL) != 0) {
        k_linux_cleanup(slot);
        return 0;
    }
    slot->lin.cv_init = 1;

    if (!k_linux_try_open_pulse(slot) && !k_linux_try_open_alsa(slot)) {
        k_linux_cleanup(slot);
        return 0;
    }

    if (pthread_create(&slot->lin.thread, NULL, k_linux_feed_thread, slot) != 0) {
        k_linux_cleanup(slot);
        return 0;
    }
    slot->lin.thread_started = 1;
    return 1;
}

static void k_platform_notify_write(KometaAudioSlot *slot) {
    pthread_mutex_lock(&slot->lin.mu);
    pthread_cond_signal(&slot->lin.cv);
    pthread_mutex_unlock(&slot->lin.mu);
}

static int k_platform_pause(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->paused, 1u);
    if (slot->lin.backend == KOMETA_LINUX_ALSA && slot->lin.alsa && slot->lin.snd_pcm_pause) {
        (void)slot->lin.snd_pcm_pause(slot->lin.alsa, 1);
    }
    k_platform_notify_write(slot);
    return 1;
}

static int k_platform_resume(KometaAudioSlot *slot) {
    k_store_u32_rel(&slot->paused, 0u);
    if (slot->lin.backend == KOMETA_LINUX_ALSA && slot->lin.alsa && slot->lin.snd_pcm_pause) {
        (void)slot->lin.snd_pcm_pause(slot->lin.alsa, 0);
    }
    k_platform_notify_write(slot);
    return 1;
}

static void k_platform_close(KometaAudioSlot *slot) {
    k_linux_cleanup(slot);
}

#endif

// ============================================================================
// Exported C11 bridge API called by audio/kometa_audio.goose
// ============================================================================

int32_t kometa_audio_native_probe(void) {
    return k_platform_probe();
}

uint64_t kometa_audio_native_open(uint32_t sample_rate, int32_t channels, uint32_t buffer_frames) {
    if (sample_rate < KOMETA_AUDIO_MIN_RATE || sample_rate > KOMETA_AUDIO_MAX_RATE) {
        return 0u;
    }
    if (channels < (int32_t)KOMETA_AUDIO_MIN_CH || channels > (int32_t)KOMETA_AUDIO_MAX_CH) {
        return 0u;
    }
    uint32_t cap = k_round_pow2_frames(buffer_frames);
    if (cap == 0u) {
        return 0u;
    }

    float *samples = (float *)calloc((size_t)cap * (size_t)(uint32_t)channels, sizeof(float));
    if (!samples) {
        return 0u;
    }

    k_lock_table();
    int32_t found = -1;
    for (uint32_t i = 0; i < KOMETA_AUDIO_MAX_SLOTS; i++) {
        if (!g_slots[i].active) {
            found = (int32_t)i;
            break;
        }
    }
    if (found < 0) {
        k_unlock_table();
        free(samples);
        return 0u;
    }

    uint32_t idx = (uint32_t)found;
    uint32_t gen = g_slot_gen[idx] + 1u;
    if (gen == 0u) {
        gen = 1u;
    }
    g_slot_gen[idx] = gen;

    KometaAudioSlot *slot = &g_slots[idx];
    memset(slot, 0, sizeof(*slot));
    slot->active = 1;
    slot->generation = gen;
    slot->sample_rate = sample_rate;
    slot->channels = (uint32_t)channels;
    slot->capacity_frames = cap;
    slot->mask = cap - 1u;
    slot->samples = samples;

    if (!k_platform_open(slot)) {
        slot->active = 0;
        slot->generation = 0;
        free(slot->samples);
        slot->samples = NULL;
        k_unlock_table();
        return 0u;
    }

    uint64_t handle = k_make_handle(idx, gen);
    k_unlock_table();
    return handle;
}

void kometa_audio_native_close(uint64_t handle) {
    k_lock_table();
    KometaAudioSlot *slot = k_lookup_slot_locked(handle);
    if (!slot) {
        k_unlock_table();
        return;
    }
    // Keep active=1 while draining/joining so concurrent callers won't reuse slot yet,
    // or close under table lock since open/close are control-plane operations.
    k_platform_close(slot);
    if (slot->samples) {
        free(slot->samples);
        slot->samples = NULL;
    }
    slot->active = 0;
    slot->generation = 0;
    k_unlock_table();
}

int64_t kometa_audio_native_write_f32(uint64_t handle, KometaAudioF32Ro pcm) {
    if (pcm.len <= 0 || !pcm.data) {
        return 0;
    }

    k_lock_table();
    KometaAudioSlot *slot = k_lookup_slot_locked(handle);
    if (!slot || !slot->samples) {
        k_unlock_table();
        return 0;
    }

    int64_t ch = (int64_t)slot->channels;
    int64_t in_frames = pcm.len / ch;
    if (in_frames <= 0) {
        k_unlock_table();
        return 0;
    }

    uint64_t w = k_load_u64_rel(&slot->write_cursor);
    uint64_t r = k_load_u64_acq(&slot->read_cursor);
    uint64_t cap = (uint64_t)slot->capacity_frames;
    uint64_t used = (w >= r) ? (w - r) : cap;
    uint64_t avail = (used < cap) ? (cap - used) : 0u;

    int64_t to_write = ((uint64_t)in_frames < avail) ? in_frames : (int64_t)avail;
    if (in_frames > to_write) {
        k_add_u64_rel(&slot->overflow_frames, (uint64_t)(in_frames - to_write));
    }
    if (to_write <= 0) {
        k_unlock_table();
        return 0;
    }

    uint32_t start_slot = (uint32_t)(w & (uint64_t)slot->mask);
    uint32_t first_frames = ((uint32_t)to_write <= (slot->capacity_frames - start_slot))
                                ? (uint32_t)to_write
                                : (slot->capacity_frames - start_slot);
    uint32_t second_frames = (uint32_t)to_write - first_frames;

    size_t n1 = (size_t)first_frames * (size_t)ch;
    size_t off1 = (size_t)start_slot * (size_t)ch;
    if (n1 > 0u) {
        memcpy(slot->samples + off1, pcm.data, n1 * sizeof(float));
    }
    size_t n2 = (size_t)second_frames * (size_t)ch;
    if (n2 > 0u) {
        memcpy(slot->samples, pcm.data + n1, n2 * sizeof(float));
    }

    k_store_u64_rel(&slot->write_cursor, w + (uint64_t)to_write);
    k_platform_notify_write(slot);
    k_unlock_table();
    return to_write;
}

int64_t kometa_audio_native_queued_frames(uint64_t handle) {
    k_lock_table();
    KometaAudioSlot *slot = k_lookup_slot_locked(handle);
    if (!slot) {
        k_unlock_table();
        return 0;
    }
    uint64_t w = k_load_u64_acq(&slot->write_cursor);
    uint64_t c = k_load_u64_acq(&slot->completed_frames);
    int64_t queued = (w >= c) ? (int64_t)(w - c) : 0;
    k_unlock_table();
    return queued;
}

int32_t kometa_audio_native_pause(uint64_t handle) {
    k_lock_table();
    KometaAudioSlot *slot = k_lookup_slot_locked(handle);
    if (!slot) {
        k_unlock_table();
        return 0;
    }
    int32_t ok = k_platform_pause(slot);
    k_unlock_table();
    return ok;
}

int32_t kometa_audio_native_resume(uint64_t handle) {
    k_lock_table();
    KometaAudioSlot *slot = k_lookup_slot_locked(handle);
    if (!slot) {
        k_unlock_table();
        return 0;
    }
    int32_t ok = k_platform_resume(slot);
    k_unlock_table();
    return ok;
}

uint64_t kometa_audio_native_overflow_frames(uint64_t handle) {
    k_lock_table();
    KometaAudioSlot *slot = k_lookup_slot_locked(handle);
    uint64_t v = slot ? k_load_u64_acq(&slot->overflow_frames) : 0u;
    k_unlock_table();
    return v;
}

uint64_t kometa_audio_native_underrun_frames(uint64_t handle) {
    k_lock_table();
    KometaAudioSlot *slot = k_lookup_slot_locked(handle);
    uint64_t v = slot ? k_load_u64_acq(&slot->underrun_frames) : 0u;
    k_unlock_table();
    return v;
}

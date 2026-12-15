// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// tui/shim/cover_bridge.c - Optional dynamic album cover image decoder.
//
// Compiles cleanly with `-std=c11 -Wall -Wextra -Werror` and `/std:c11` with
// zero link-time OS library dependencies:
// - Windows: dynamic `LoadLibraryA("ole32.dll")` + `LoadLibraryA("gdiplus.dll")`
//   via `CreateStreamOnHGlobal`, `GdipCreateBitmapFromStream`, aspect-preserving
//   box-average downsampling, and BGRA -> straight RGBA conversion.
// - macOS: dynamic `dlopen` of `CoreFoundation`, `ImageIO`, and `CoreGraphics`
//   (`CGImageSourceCreateWithData`, `CGBitmapContextCreate`, straight RGBA).
// - Linux: dynamic `dlopen("libgdk_pixbuf-2.0.so.0")` (`GdkPixbufLoader` decode
//   and bilinear resize into straight RGBA).
// - Other platforms: clean fail-closed stubs returning `0`.

#ifndef _WIN32
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const uint8_t *data;
    int64_t        len;
} KometaCoverSliceU8Ro;

typedef struct {
    uint8_t *data;
    int64_t  len;
} KometaCoverSliceU8Rw;

_Static_assert(sizeof(KometaCoverSliceU8Ro) == 16, "KometaCoverSliceU8Ro ABI mismatch");
_Static_assert(sizeof(KometaCoverSliceU8Rw) == 16, "KometaCoverSliceU8Rw ABI mismatch");

#define KCOVER_MAX_INPUT_BYTES (64u * 1024u * 1024u)
#define KCOVER_MAX_SRC_DIM     32768u
#define KCOVER_MAX_OUT_DIM     16384

#define KCOVER_LOAD_SYM(dst, ptr)                               \
    do {                                                        \
        void *kcover_tmp_ptr_ = (void *)(uintptr_t)(ptr);       \
        memcpy(&(dst), &kcover_tmp_ptr_, sizeof(dst));          \
    } while (0)

static void kcover_fit_dimensions(
    uint32_t src_w, uint32_t src_h, int32_t max_w, int32_t max_h, int32_t *dst_w, int32_t *dst_h) {
    if (src_w <= (uint32_t)max_w && src_h <= (uint32_t)max_h) {
        *dst_w = (int32_t)src_w;
        *dst_h = (int32_t)src_h;
        return;
    }
    int32_t w = 1;
    int32_t h = 1;
    if ((uint64_t)src_w * (uint64_t)max_h >= (uint64_t)src_h * (uint64_t)max_w) {
        w = max_w;
        uint64_t scaled_h = ((uint64_t)src_h * (uint64_t)max_w + (uint64_t)(src_w / 2u)) / (uint64_t)src_w;
        h = (int32_t)scaled_h;
    } else {
        h = max_h;
        uint64_t scaled_w = ((uint64_t)src_w * (uint64_t)max_h + (uint64_t)(src_h / 2u)) / (uint64_t)src_h;
        w = (int32_t)scaled_w;
    }
    if (w < 1) { w = 1; }
    if (h < 1) { h = 1; }
    if (w > max_w) { w = max_w; }
    if (h > max_h) { h = max_h; }
    *dst_w = w;
    *dst_h = h;
}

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

#define KCOVER_IMAGE_LOCK_READ         0x0001u
#define KCOVER_PIXEL_FORMAT_32BPP_ARGB ((int32_t)0x0026200Au)

typedef struct {
    HRESULT (WINAPI *QueryInterface)(void *This, const void *riid, void **ppvObject);
    ULONG   (WINAPI *AddRef)(void *This);
    ULONG   (WINAPI *Release)(void *This);
} KCoverUnknownVtbl;

typedef struct {
    const KCoverUnknownVtbl *lpVtbl;
} KCoverUnknown;

typedef struct {
    uint32_t GdiplusVersion;
    void    *DebugEventCallback;
    BOOL     SuppressBackgroundThread;
    BOOL     SuppressExternalCodecs;
} KCoverGdiplusStartupInput;

typedef struct {
    int32_t X;
    int32_t Y;
    int32_t Width;
    int32_t Height;
} KCoverGpRect;

typedef struct {
    uint32_t  Width;
    uint32_t  Height;
    int32_t   Stride;
    int32_t   PixelFormat;
    void     *Scan0;
    uintptr_t Reserved;
} KCoverBitmapData;

typedef HRESULT (WINAPI *kcover_create_stream_fn)(HGLOBAL hGlobal, BOOL fDeleteOnRelease, void **ppstm);
typedef int32_t (WINAPI *kcover_gdip_startup_fn)(uintptr_t *token, const KCoverGdiplusStartupInput *input, void *output);
typedef void    (WINAPI *kcover_gdip_shutdown_fn)(uintptr_t token);
typedef int32_t (WINAPI *kcover_gdip_from_stream_fn)(void *stream, void **bitmap);
typedef int32_t (WINAPI *kcover_gdip_dispose_fn)(void *image);
typedef int32_t (WINAPI *kcover_gdip_get_dim_fn)(void *image, uint32_t *dim);
typedef int32_t (WINAPI *kcover_gdip_lock_bits_fn)(
    void *bitmap, const KCoverGpRect *rect, uint32_t flags, int32_t format, KCoverBitmapData *locked);
typedef int32_t (WINAPI *kcover_gdip_unlock_bits_fn)(void *bitmap, KCoverBitmapData *locked);

typedef struct {
    bool                       init_attempted;
    bool                       ready;
    HMODULE                    ole32_lib;
    HMODULE                    gdiplus_lib;
    uintptr_t                  gdip_token;
    kcover_create_stream_fn    create_stream_on_hglobal;
    kcover_gdip_startup_fn     gdip_startup;
    kcover_gdip_shutdown_fn    gdip_shutdown;
    kcover_gdip_from_stream_fn gdip_create_bitmap_from_stream;
    kcover_gdip_dispose_fn     gdip_dispose_image;
    kcover_gdip_get_dim_fn     gdip_get_image_width;
    kcover_gdip_get_dim_fn     gdip_get_image_height;
    kcover_gdip_lock_bits_fn   gdip_bitmap_lock_bits;
    kcover_gdip_unlock_bits_fn gdip_bitmap_unlock_bits;
} KCoverRuntime;

static KCoverRuntime g_kcover;
static INIT_ONCE g_kcover_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_kcover_cs;

static BOOL CALLBACK kcover_cs_init_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)param;
    (void)ctx;
    InitializeCriticalSection(&g_kcover_cs);
    return TRUE;
}

static void kcover_lock(void) {
    InitOnceExecuteOnce(&g_kcover_once, kcover_cs_init_cb, NULL, NULL);
    EnterCriticalSection(&g_kcover_cs);
}

static void kcover_unlock(void) {
    LeaveCriticalSection(&g_kcover_cs);
}

static void kcover_stream_release(void *stream) {
    if (!stream) {
        return;
    }
    KCoverUnknown *unk = (KCoverUnknown *)stream;
    if (unk->lpVtbl && unk->lpVtbl->Release) {
        (void)unk->lpVtbl->Release(stream);
    }
}

static bool kcover_ensure_ready_locked(void) {
    if (g_kcover.ready) {
        return true;
    }
    if (g_kcover.init_attempted) {
        return false;
    }
    g_kcover.init_attempted = true;

    HMODULE ole32 = LoadLibraryA("ole32.dll");
    HMODULE gdip = LoadLibraryA("gdiplus.dll");
    if (!ole32 || !gdip) {
        if (gdip) { FreeLibrary(gdip); }
        if (ole32) { FreeLibrary(ole32); }
        return false;
    }

    FARPROC p_stream  = GetProcAddress(ole32, "CreateStreamOnHGlobal");
    FARPROC p_start   = GetProcAddress(gdip, "GdiplusStartup");
    FARPROC p_stop    = GetProcAddress(gdip, "GdiplusShutdown");
    FARPROC p_from    = GetProcAddress(gdip, "GdipCreateBitmapFromStream");
    FARPROC p_dispose = GetProcAddress(gdip, "GdipDisposeImage");
    FARPROC p_width   = GetProcAddress(gdip, "GdipGetImageWidth");
    FARPROC p_height  = GetProcAddress(gdip, "GdipGetImageHeight");
    FARPROC p_lock    = GetProcAddress(gdip, "GdipBitmapLockBits");
    FARPROC p_unlock  = GetProcAddress(gdip, "GdipBitmapUnlockBits");

    if (!p_stream || !p_start || !p_dispose || !p_from || !p_width || !p_height || !p_lock || !p_unlock) {
        FreeLibrary(gdip);
        FreeLibrary(ole32);
        return false;
    }

    KCOVER_LOAD_SYM(g_kcover.create_stream_on_hglobal, p_stream);
    KCOVER_LOAD_SYM(g_kcover.gdip_startup, p_start);
    KCOVER_LOAD_SYM(g_kcover.gdip_shutdown, p_stop);
    KCOVER_LOAD_SYM(g_kcover.gdip_create_bitmap_from_stream, p_from);
    KCOVER_LOAD_SYM(g_kcover.gdip_dispose_image, p_dispose);
    KCOVER_LOAD_SYM(g_kcover.gdip_get_image_width, p_width);
    KCOVER_LOAD_SYM(g_kcover.gdip_get_image_height, p_height);
    KCOVER_LOAD_SYM(g_kcover.gdip_bitmap_lock_bits, p_lock);
    KCOVER_LOAD_SYM(g_kcover.gdip_bitmap_unlock_bits, p_unlock);

    KCoverGdiplusStartupInput input;
    memset(&input, 0, sizeof(input));
    input.GdiplusVersion = 1u;

    uintptr_t token = 0u;
    if (g_kcover.gdip_startup(&token, &input, NULL) != 0) {
        memset(&g_kcover, 0, sizeof(g_kcover));
        g_kcover.init_attempted = true;
        FreeLibrary(gdip);
        FreeLibrary(ole32);
        return false;
    }

    g_kcover.ole32_lib = ole32;
    g_kcover.gdiplus_lib = gdip;
    g_kcover.gdip_token = token;
    g_kcover.ready = true;
    return true;
}

static void kcover_convert_copy_rgba(
    const KCoverBitmapData *bd, int32_t dst_w, int32_t dst_h, uint8_t *out_rgba) {
    const uint8_t *base = (const uint8_t *)bd->Scan0;
    const ptrdiff_t stride = (ptrdiff_t)bd->Stride;
    const uint32_t src_w = bd->Width;
    const uint32_t src_h = bd->Height;

    if (dst_w == (int32_t)src_w && dst_h == (int32_t)src_h) {
        for (int32_t y = 0; y < dst_h; y++) {
            const uint8_t *src_row = base + (ptrdiff_t)y * stride;
            uint8_t *dst_row = out_rgba + (size_t)y * (size_t)dst_w * 4u;
            for (int32_t x = 0; x < dst_w; x++) {
                const uint8_t *px = src_row + (size_t)x * 4u;
                uint8_t *out_px = dst_row + (size_t)x * 4u;
                out_px[0] = px[2];
                out_px[1] = px[1];
                out_px[2] = px[0];
                out_px[3] = px[3];
            }
        }
        return;
    }

    for (int32_t dy = 0; dy < dst_h; dy++) {
        uint32_t sy0 = (uint32_t)(((uint64_t)dy * (uint64_t)src_h) / (uint64_t)dst_h);
        uint32_t sy1 = (uint32_t)(((uint64_t)(dy + 1) * (uint64_t)src_h) / (uint64_t)dst_h);
        if (sy1 <= sy0) { sy1 = sy0 + 1u; }
        if (sy1 > src_h) { sy1 = src_h; }

        uint8_t *dst_row = out_rgba + (size_t)dy * (size_t)dst_w * 4u;
        for (int32_t dx = 0; dx < dst_w; dx++) {
            uint32_t sx0 = (uint32_t)(((uint64_t)dx * (uint64_t)src_w) / (uint64_t)dst_w);
            uint32_t sx1 = (uint32_t)(((uint64_t)(dx + 1) * (uint64_t)src_w) / (uint64_t)dst_w);
            if (sx1 <= sx0) { sx1 = sx0 + 1u; }
            if (sx1 > src_w) { sx1 = src_w; }

            uint64_t sum_r = 0u;
            uint64_t sum_g = 0u;
            uint64_t sum_b = 0u;
            uint64_t sum_a = 0u;
            uint64_t count = 0u;

            for (uint32_t sy = sy0; sy < sy1; sy++) {
                const uint8_t *src_row = base + (ptrdiff_t)sy * stride;
                for (uint32_t sx = sx0; sx < sx1; sx++) {
                    const uint8_t *px = src_row + (size_t)sx * 4u;
                    uint64_t b = (uint64_t)px[0];
                    uint64_t g = (uint64_t)px[1];
                    uint64_t r = (uint64_t)px[2];
                    uint64_t a = (uint64_t)px[3];
                    sum_r += r * a;
                    sum_g += g * a;
                    sum_b += b * a;
                    sum_a += a;
                    count += 1u;
                }
            }

            uint8_t *out_px = dst_row + (size_t)dx * 4u;
            if (count == 0u || sum_a == 0u) {
                out_px[0] = 0u;
                out_px[1] = 0u;
                out_px[2] = 0u;
                out_px[3] = 0u;
            } else {
                uint64_t half_a = sum_a / 2u;
                out_px[0] = (uint8_t)((sum_r + half_a) / sum_a);
                out_px[1] = (uint8_t)((sum_g + half_a) / sum_a);
                out_px[2] = (uint8_t)((sum_b + half_a) / sum_a);
                out_px[3] = (uint8_t)((sum_a + (count / 2u)) / count);
            }
        }
    }
}

int32_t kometa_cover_probe_available(void) {
    kcover_lock();
    bool ok = kcover_ensure_ready_locked();
    kcover_unlock();
    return ok ? 1 : 0;
}

int32_t kometa_cover_decode_rgba_raw(
    const uint8_t *data,
    size_t data_len,
    int32_t max_w,
    int32_t max_h,
    uint8_t *out_rgba,
    int32_t out_cap,
    int32_t *out_w,
    int32_t *out_h) {
    if (out_w) { *out_w = 0; }
    if (out_h) { *out_h = 0; }
    if (!data || data_len == 0u || data_len > KCOVER_MAX_INPUT_BYTES) {
        return 0;
    }
    if (max_w <= 0 || max_h <= 0 || max_w > KCOVER_MAX_OUT_DIM || max_h > KCOVER_MAX_OUT_DIM) {
        return 0;
    }
    if (!out_rgba || out_cap <= 0 || !out_w || !out_h) {
        return 0;
    }

    kcover_lock();
    if (!kcover_ensure_ready_locked()) {
        kcover_unlock();
        return 0;
    }

    HGLOBAL hglobal = GlobalAlloc(GMEM_MOVEABLE, (SIZE_T)data_len);
    if (!hglobal) {
        kcover_unlock();
        return 0;
    }
    void *locked_mem = GlobalLock(hglobal);
    if (!locked_mem) {
        GlobalFree(hglobal);
        kcover_unlock();
        return 0;
    }
    memcpy(locked_mem, data, data_len);
    (void)GlobalUnlock(hglobal);

    void *stream = NULL;
    HRESULT hr = g_kcover.create_stream_on_hglobal(hglobal, TRUE, &stream);
    if (hr < 0 || !stream) {
        GlobalFree(hglobal);
        kcover_unlock();
        return 0;
    }

    void *bitmap = NULL;
    int32_t st = g_kcover.gdip_create_bitmap_from_stream(stream, &bitmap);
    if (st != 0 || !bitmap) {
        kcover_stream_release(stream);
        kcover_unlock();
        return 0;
    }

    uint32_t src_w = 0u;
    uint32_t src_h = 0u;
    if (g_kcover.gdip_get_image_width(bitmap, &src_w) != 0 ||
        g_kcover.gdip_get_image_height(bitmap, &src_h) != 0 ||
        src_w == 0u || src_h == 0u ||
        src_w > KCOVER_MAX_SRC_DIM || src_h > KCOVER_MAX_SRC_DIM) {
        (void)g_kcover.gdip_dispose_image(bitmap);
        kcover_stream_release(stream);
        kcover_unlock();
        return 0;
    }

    int32_t dst_w = 0;
    int32_t dst_h = 0;
    kcover_fit_dimensions(src_w, src_h, max_w, max_h, &dst_w, &dst_h);
    int64_t need_bytes = (int64_t)dst_w * (int64_t)dst_h * 4;
    if (need_bytes <= 0 || need_bytes > (int64_t)out_cap) {
        (void)g_kcover.gdip_dispose_image(bitmap);
        kcover_stream_release(stream);
        kcover_unlock();
        return 0;
    }

    KCoverGpRect lock_rect;
    lock_rect.X = 0;
    lock_rect.Y = 0;
    lock_rect.Width = (int32_t)src_w;
    lock_rect.Height = (int32_t)src_h;

    KCoverBitmapData bd;
    memset(&bd, 0, sizeof(bd));
    st = g_kcover.gdip_bitmap_lock_bits(
        bitmap, &lock_rect, KCOVER_IMAGE_LOCK_READ, KCOVER_PIXEL_FORMAT_32BPP_ARGB, &bd);
    if (st != 0 || !bd.Scan0 || bd.Width != src_w || bd.Height != src_h) {
        if (st == 0) {
            (void)g_kcover.gdip_bitmap_unlock_bits(bitmap, &bd);
        }
        (void)g_kcover.gdip_dispose_image(bitmap);
        kcover_stream_release(stream);
        kcover_unlock();
        return 0;
    }

    int64_t abs_stride = bd.Stride >= 0 ? (int64_t)bd.Stride : -(int64_t)bd.Stride;
    if (abs_stride < (int64_t)bd.Width * 4) {
        (void)g_kcover.gdip_bitmap_unlock_bits(bitmap, &bd);
        (void)g_kcover.gdip_dispose_image(bitmap);
        kcover_stream_release(stream);
        kcover_unlock();
        return 0;
    }

    kcover_convert_copy_rgba(&bd, dst_w, dst_h, out_rgba);

    (void)g_kcover.gdip_bitmap_unlock_bits(bitmap, &bd);
    (void)g_kcover.gdip_dispose_image(bitmap);
    kcover_stream_release(stream);
    kcover_unlock();

    *out_w = dst_w;
    *out_h = dst_h;
    return 1;
}

#elif defined(__APPLE__)

#include <dlfcn.h>
#include <pthread.h>

typedef struct {
    double x;
    double y;
} KCoverCGPoint;

typedef struct {
    double width;
    double height;
} KCoverCGSize;

typedef struct {
    KCoverCGPoint origin;
    KCoverCGSize  size;
} KCoverCGRect;

typedef const void *(*kcover_cf_data_create_fn)(const void *alloc, const uint8_t *bytes, long len);
typedef void (*kcover_cf_release_fn)(const void *cf);
typedef void *(*kcover_cgis_with_data_fn)(const void *data, const void *opts);
typedef void *(*kcover_cgis_image_at_fn)(const void *isrc, size_t idx, const void *opts);
typedef size_t (*kcover_cgimg_dim_fn)(const void *img);
typedef void *(*kcover_cg_colorspace_fn)(void);
typedef void *(*kcover_cg_bctx_create_fn)(
    void *data, size_t w, size_t h, size_t bpc, size_t row_bytes, const void *cs, uint32_t info);
typedef void (*kcover_cg_draw_image_fn)(void *ctx, KCoverCGRect rect, const void *img);

typedef struct {
    bool                    init_attempted;
    bool                    ready;
    void                   *cf_lib;
    void                   *imageio_lib;
    void                   *cg_lib;
    kcover_cf_data_create_fn cf_data_create;
    kcover_cf_release_fn     cf_release;
    kcover_cgis_with_data_fn cgis_with_data;
    kcover_cgis_image_at_fn  cgis_image_at;
    kcover_cgimg_dim_fn      cgimg_width;
    kcover_cgimg_dim_fn      cgimg_height;
    kcover_cg_colorspace_fn  cg_rgb_space;
    kcover_cg_bctx_create_fn cg_bctx_create;
    kcover_cg_draw_image_fn  cg_draw_image;
} KCoverMacRuntime;

static KCoverMacRuntime g_kcover_mac;
static pthread_mutex_t g_kcover_mac_mu = PTHREAD_MUTEX_INITIALIZER;

static bool kcover_mac_ensure_ready_locked(void) {
    if (g_kcover_mac.init_attempted) {
        return g_kcover_mac.ready;
    }
    g_kcover_mac.init_attempted = true;

    void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY | RTLD_LOCAL);
    void *iio = dlopen("/System/Library/Frameworks/ImageIO.framework/ImageIO", RTLD_LAZY | RTLD_LOCAL);
    void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL);
    if (!cf || !iio || !cg) {
        if (cg) { dlclose(cg); }
        if (iio) { dlclose(iio); }
        if (cf) { dlclose(cf); }
        return false;
    }
    KCOVER_LOAD_SYM(g_kcover_mac.cf_data_create, dlsym(cf, "CFDataCreate"));
    KCOVER_LOAD_SYM(g_kcover_mac.cf_release, dlsym(cf, "CFRelease"));
    KCOVER_LOAD_SYM(g_kcover_mac.cgis_with_data, dlsym(iio, "CGImageSourceCreateWithData"));
    KCOVER_LOAD_SYM(g_kcover_mac.cgis_image_at, dlsym(iio, "CGImageSourceCreateImageAtIndex"));
    KCOVER_LOAD_SYM(g_kcover_mac.cgimg_width, dlsym(cg, "CGImageGetWidth"));
    KCOVER_LOAD_SYM(g_kcover_mac.cgimg_height, dlsym(cg, "CGImageGetHeight"));
    KCOVER_LOAD_SYM(g_kcover_mac.cg_rgb_space, dlsym(cg, "CGColorSpaceCreateDeviceRGB"));
    KCOVER_LOAD_SYM(g_kcover_mac.cg_bctx_create, dlsym(cg, "CGBitmapContextCreate"));
    KCOVER_LOAD_SYM(g_kcover_mac.cg_draw_image, dlsym(cg, "CGContextDrawImage"));
    if (!g_kcover_mac.cf_data_create || !g_kcover_mac.cf_release ||
        !g_kcover_mac.cgis_with_data || !g_kcover_mac.cgis_image_at ||
        !g_kcover_mac.cgimg_width || !g_kcover_mac.cgimg_height ||
        !g_kcover_mac.cg_rgb_space || !g_kcover_mac.cg_bctx_create ||
        !g_kcover_mac.cg_draw_image) {
        dlclose(cg);
        dlclose(iio);
        dlclose(cf);
        memset(&g_kcover_mac, 0, sizeof(g_kcover_mac));
        g_kcover_mac.init_attempted = true;
        return false;
    }
    g_kcover_mac.cf_lib = cf;
    g_kcover_mac.imageio_lib = iio;
    g_kcover_mac.cg_lib = cg;
    g_kcover_mac.ready = true;
    return true;
}

int32_t kometa_cover_probe_available(void) {
    pthread_mutex_lock(&g_kcover_mac_mu);
    bool ok = kcover_mac_ensure_ready_locked();
    pthread_mutex_unlock(&g_kcover_mac_mu);
    return ok ? 1 : 0;
}

int32_t kometa_cover_decode_rgba_raw(
    const uint8_t *data,
    size_t data_len,
    int32_t max_w,
    int32_t max_h,
    uint8_t *out_rgba,
    int32_t out_cap,
    int32_t *out_w,
    int32_t *out_h) {
    if (out_w) { *out_w = 0; }
    if (out_h) { *out_h = 0; }
    if (!data || data_len == 0u || data_len > KCOVER_MAX_INPUT_BYTES ||
        max_w <= 0 || max_h <= 0 || max_w > KCOVER_MAX_OUT_DIM || max_h > KCOVER_MAX_OUT_DIM ||
        !out_rgba || out_cap <= 0 || !out_w || !out_h) {
        return 0;
    }

    pthread_mutex_lock(&g_kcover_mac_mu);
    if (!kcover_mac_ensure_ready_locked()) {
        pthread_mutex_unlock(&g_kcover_mac_mu);
        return 0;
    }

    const void *cf_data = g_kcover_mac.cf_data_create(NULL, data, (long)data_len);
    if (!cf_data) {
        pthread_mutex_unlock(&g_kcover_mac_mu);
        return 0;
    }
    void *isrc = g_kcover_mac.cgis_with_data(cf_data, NULL);
    g_kcover_mac.cf_release(cf_data);
    if (!isrc) {
        pthread_mutex_unlock(&g_kcover_mac_mu);
        return 0;
    }
    void *img = g_kcover_mac.cgis_image_at(isrc, 0u, NULL);
    g_kcover_mac.cf_release(isrc);
    if (!img) {
        pthread_mutex_unlock(&g_kcover_mac_mu);
        return 0;
    }

    size_t sw_z = g_kcover_mac.cgimg_width(img);
    size_t sh_z = g_kcover_mac.cgimg_height(img);
    if (sw_z == 0u || sh_z == 0u || sw_z > KCOVER_MAX_SRC_DIM || sh_z > KCOVER_MAX_SRC_DIM) {
        g_kcover_mac.cf_release(img);
        pthread_mutex_unlock(&g_kcover_mac_mu);
        return 0;
    }

    int32_t dst_w = 0;
    int32_t dst_h = 0;
    kcover_fit_dimensions((uint32_t)sw_z, (uint32_t)sh_z, max_w, max_h, &dst_w, &dst_h);
    int64_t need_bytes = (int64_t)dst_w * (int64_t)dst_h * 4;
    if (need_bytes <= 0 || need_bytes > (int64_t)out_cap) {
        g_kcover_mac.cf_release(img);
        pthread_mutex_unlock(&g_kcover_mac_mu);
        return 0;
    }

    memset(out_rgba, 0, (size_t)need_bytes);
    void *cs = g_kcover_mac.cg_rgb_space();
    void *ctx = cs ? g_kcover_mac.cg_bctx_create(
        out_rgba, (size_t)dst_w, (size_t)dst_h, 8u, (size_t)dst_w * 4u, cs, 0x4001u) : NULL;
    if (cs) { g_kcover_mac.cf_release(cs); }
    if (!ctx) {
        g_kcover_mac.cf_release(img);
        pthread_mutex_unlock(&g_kcover_mac_mu);
        return 0;
    }

    KCoverCGRect rect;
    rect.origin.x = 0.0;
    rect.origin.y = 0.0;
    rect.size.width = (double)dst_w;
    rect.size.height = (double)dst_h;
    g_kcover_mac.cg_draw_image(ctx, rect, img);
    g_kcover_mac.cf_release(ctx);
    g_kcover_mac.cf_release(img);
    pthread_mutex_unlock(&g_kcover_mac_mu);

    // Unpremultiply alpha into straight RGBA.
    size_t npx = (size_t)dst_w * (size_t)dst_h;
    for (size_t i = 0; i < npx; i++) {
        uint8_t *px = out_rgba + i * 4u;
        uint32_t a = px[3];
        if (a > 0u && a < 255u) {
            uint32_t r = ((uint32_t)px[0] * 255u + (a / 2u)) / a;
            uint32_t g = ((uint32_t)px[1] * 255u + (a / 2u)) / a;
            uint32_t b = ((uint32_t)px[2] * 255u + (a / 2u)) / a;
            px[0] = (uint8_t)(r > 255u ? 255u : r);
            px[1] = (uint8_t)(g > 255u ? 255u : g);
            px[2] = (uint8_t)(b > 255u ? 255u : b);
        }
    }

    *out_w = dst_w;
    *out_h = dst_h;
    return 1;
}

#elif defined(__linux__)

#include <dlfcn.h>
#include <pthread.h>

typedef void *(*kcover_pb_loader_new_fn)(void);
typedef int (*kcover_pb_loader_write_fn)(void *loader, const uint8_t *buf, size_t count, void **err);
typedef int (*kcover_pb_loader_close_fn)(void *loader, void **err);
typedef void *(*kcover_pb_loader_get_fn)(void *loader);
typedef int (*kcover_pb_get_int_fn)(const void *pixbuf);
typedef const uint8_t *(*kcover_pb_get_pixels_fn)(const void *pixbuf);
typedef void *(*kcover_pb_scale_fn)(const void *src, int dst_w, int dst_h, int interp);
typedef void (*kcover_g_unref_fn)(void *obj);

typedef struct {
    bool                      init_attempted;
    bool                      ready;
    void                     *pb_lib;
    kcover_pb_loader_new_fn   loader_new;
    kcover_pb_loader_write_fn loader_write;
    kcover_pb_loader_close_fn loader_close;
    kcover_pb_loader_get_fn   loader_get;
    kcover_pb_get_int_fn      get_w;
    kcover_pb_get_int_fn      get_h;
    kcover_pb_get_int_fn      get_stride;
    kcover_pb_get_int_fn      get_nch;
    kcover_pb_get_pixels_fn   get_pixels;
    kcover_pb_scale_fn        scale_simple;
    kcover_g_unref_fn         g_unref;
} KCoverLinuxRuntime;

static KCoverLinuxRuntime g_kcover_lin;
static pthread_mutex_t g_kcover_lin_mu = PTHREAD_MUTEX_INITIALIZER;

static bool kcover_lin_ensure_ready_locked(void) {
    if (g_kcover_lin.init_attempted) {
        return g_kcover_lin.ready;
    }
    g_kcover_lin.init_attempted = true;

    void *lib = dlopen("libgdk_pixbuf-2.0.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!lib) {
        return false;
    }
    KCOVER_LOAD_SYM(g_kcover_lin.loader_new, dlsym(lib, "gdk_pixbuf_loader_new"));
    KCOVER_LOAD_SYM(g_kcover_lin.loader_write, dlsym(lib, "gdk_pixbuf_loader_write"));
    KCOVER_LOAD_SYM(g_kcover_lin.loader_close, dlsym(lib, "gdk_pixbuf_loader_close"));
    KCOVER_LOAD_SYM(g_kcover_lin.loader_get, dlsym(lib, "gdk_pixbuf_loader_get_pixbuf"));
    KCOVER_LOAD_SYM(g_kcover_lin.get_w, dlsym(lib, "gdk_pixbuf_get_width"));
    KCOVER_LOAD_SYM(g_kcover_lin.get_h, dlsym(lib, "gdk_pixbuf_get_height"));
    KCOVER_LOAD_SYM(g_kcover_lin.get_stride, dlsym(lib, "gdk_pixbuf_get_rowstride"));
    KCOVER_LOAD_SYM(g_kcover_lin.get_nch, dlsym(lib, "gdk_pixbuf_get_n_channels"));
    KCOVER_LOAD_SYM(g_kcover_lin.get_pixels, dlsym(lib, "gdk_pixbuf_get_pixels"));
    KCOVER_LOAD_SYM(g_kcover_lin.scale_simple, dlsym(lib, "gdk_pixbuf_scale_simple"));
    KCOVER_LOAD_SYM(g_kcover_lin.g_unref, dlsym(lib, "g_object_unref"));

    if (!g_kcover_lin.loader_new || !g_kcover_lin.loader_write || !g_kcover_lin.loader_close ||
        !g_kcover_lin.loader_get || !g_kcover_lin.get_w || !g_kcover_lin.get_h ||
        !g_kcover_lin.get_stride || !g_kcover_lin.get_nch || !g_kcover_lin.get_pixels ||
        !g_kcover_lin.scale_simple || !g_kcover_lin.g_unref) {
        dlclose(lib);
        memset(&g_kcover_lin, 0, sizeof(g_kcover_lin));
        g_kcover_lin.init_attempted = true;
        return false;
    }
    g_kcover_lin.pb_lib = lib;
    g_kcover_lin.ready = true;
    return true;
}

int32_t kometa_cover_probe_available(void) {
    pthread_mutex_lock(&g_kcover_lin_mu);
    bool ok = kcover_lin_ensure_ready_locked();
    pthread_mutex_unlock(&g_kcover_lin_mu);
    return ok ? 1 : 0;
}

int32_t kometa_cover_decode_rgba_raw(
    const uint8_t *data,
    size_t data_len,
    int32_t max_w,
    int32_t max_h,
    uint8_t *out_rgba,
    int32_t out_cap,
    int32_t *out_w,
    int32_t *out_h) {
    if (out_w) { *out_w = 0; }
    if (out_h) { *out_h = 0; }
    if (!data || data_len == 0u || data_len > KCOVER_MAX_INPUT_BYTES ||
        max_w <= 0 || max_h <= 0 || max_w > KCOVER_MAX_OUT_DIM || max_h > KCOVER_MAX_OUT_DIM ||
        !out_rgba || out_cap <= 0 || !out_w || !out_h) {
        return 0;
    }

    pthread_mutex_lock(&g_kcover_lin_mu);
    if (!kcover_lin_ensure_ready_locked()) {
        pthread_mutex_unlock(&g_kcover_lin_mu);
        return 0;
    }

    void *loader = g_kcover_lin.loader_new();
    if (!loader) {
        pthread_mutex_unlock(&g_kcover_lin_mu);
        return 0;
    }
    if (!g_kcover_lin.loader_write(loader, data, data_len, NULL) ||
        !g_kcover_lin.loader_close(loader, NULL)) {
        g_kcover_lin.g_unref(loader);
        pthread_mutex_unlock(&g_kcover_lin_mu);
        return 0;
    }
    void *pb = g_kcover_lin.loader_get(loader);
    if (!pb) {
        g_kcover_lin.g_unref(loader);
        pthread_mutex_unlock(&g_kcover_lin_mu);
        return 0;
    }

    int sw = g_kcover_lin.get_w(pb);
    int sh = g_kcover_lin.get_h(pb);
    if (sw <= 0 || sh <= 0 || (uint32_t)sw > KCOVER_MAX_SRC_DIM || (uint32_t)sh > KCOVER_MAX_SRC_DIM) {
        g_kcover_lin.g_unref(loader);
        pthread_mutex_unlock(&g_kcover_lin_mu);
        return 0;
    }

    int32_t dst_w = 0;
    int32_t dst_h = 0;
    kcover_fit_dimensions((uint32_t)sw, (uint32_t)sh, max_w, max_h, &dst_w, &dst_h);
    int64_t need_bytes = (int64_t)dst_w * (int64_t)dst_h * 4;
    if (need_bytes <= 0 || need_bytes > (int64_t)out_cap) {
        g_kcover_lin.g_unref(loader);
        pthread_mutex_unlock(&g_kcover_lin_mu);
        return 0;
    }

    void *scaled = NULL;
    const void *use_pb = pb;
    if (dst_w != sw || dst_h != sh) {
        scaled = g_kcover_lin.scale_simple(pb, (int)dst_w, (int)dst_h, 2);
        if (!scaled) {
            g_kcover_lin.g_unref(loader);
            pthread_mutex_unlock(&g_kcover_lin_mu);
            return 0;
        }
        use_pb = scaled;
    }

    int nch = g_kcover_lin.get_nch(use_pb);
    int stride = g_kcover_lin.get_stride(use_pb);
    const uint8_t *pixels = g_kcover_lin.get_pixels(use_pb);
    if (!pixels || (nch != 3 && nch != 4) || stride < (int)dst_w * nch) {
        if (scaled) { g_kcover_lin.g_unref(scaled); }
        g_kcover_lin.g_unref(loader);
        pthread_mutex_unlock(&g_kcover_lin_mu);
        return 0;
    }

    for (int32_t y = 0; y < dst_h; y++) {
        const uint8_t *srow = pixels + (size_t)y * (size_t)stride;
        uint8_t *drow = out_rgba + (size_t)y * (size_t)dst_w * 4u;
        for (int32_t x = 0; x < dst_w; x++) {
            const uint8_t *sp = srow + (size_t)x * (size_t)nch;
            uint8_t *dp = drow + (size_t)x * 4u;
            dp[0] = sp[0];
            dp[1] = sp[1];
            dp[2] = sp[2];
            dp[3] = (nch == 4) ? sp[3] : 255u;
        }
    }

    if (scaled) { g_kcover_lin.g_unref(scaled); }
    g_kcover_lin.g_unref(loader);
    pthread_mutex_unlock(&g_kcover_lin_mu);

    *out_w = dst_w;
    *out_h = dst_h;
    return 1;
}

#else

int32_t kometa_cover_probe_available(void) {
    return 0;
}

int32_t kometa_cover_decode_rgba_raw(
    const uint8_t *data,
    size_t data_len,
    int32_t max_w,
    int32_t max_h,
    uint8_t *out_rgba,
    int32_t out_cap,
    int32_t *out_w,
    int32_t *out_h) {
    (void)data;
    (void)data_len;
    (void)max_w;
    (void)max_h;
    (void)out_rgba;
    (void)out_cap;
    if (out_w) { *out_w = 0; }
    if (out_h) { *out_h = 0; }
    return 0;
}

#endif

int32_t kometa_cover_decode_rgba(
    const KometaCoverSliceU8Ro src,
    int32_t max_w,
    int32_t max_h,
    KometaCoverSliceU8Rw out_rgba,
    int32_t *out_w,
    int32_t *out_h) {
    if (out_w) { *out_w = 0; }
    if (out_h) { *out_h = 0; }
    if (src.len <= 0 || !src.data || out_rgba.len <= 0 || !out_rgba.data) {
        return 0;
    }
    int32_t cap = out_rgba.len > (int64_t)INT32_MAX ? INT32_MAX : (int32_t)out_rgba.len;
    return kometa_cover_decode_rgba_raw(
        src.data, (size_t)src.len, max_w, max_h, out_rgba.data, cap, out_w, out_h);
}

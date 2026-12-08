// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// tui/shim/projectm_bridge.c - Optional dynamic libprojectM-4 offscreen GL bridge.
//
// Compiles cleanly with `-std=c11 -Wall -Wextra` and `/std:c11` with zero
// link-time OpenGL or projectM dependencies (dynamic LoadLibraryA / dlopen).
// Fails closed (returns 0) whenever libprojectM-4 or an offscreen OpenGL 3.x
// context is unavailable (e.g. headless CI without GPU/Mesa/libprojectM-4).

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

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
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
#define KPM_GLAPI WINAPI
#else
#include <dlfcn.h>
#include <pthread.h>
#include <unistd.h>
#define KPM_GLAPI
#endif

typedef struct {
    const uint8_t *data;
    int64_t        len;
} KometaPmSliceU8Ro;

typedef struct {
    uint8_t *data;
    int64_t  len;
} KometaPmSliceU8Rw;

typedef struct {
    const int16_t *data;
    int64_t        len;
} KometaPmSliceI16Ro;

_Static_assert(sizeof(KometaPmSliceU8Ro) == 16, "KometaPmSliceU8Ro ABI mismatch");
_Static_assert(sizeof(KometaPmSliceU8Rw) == 16, "KometaPmSliceU8Rw ABI mismatch");
_Static_assert(sizeof(KometaPmSliceI16Ro) == 16, "KometaPmSliceI16Ro ABI mismatch");

#define KPM_MAX_SLOTS 8u
#define KPM_MAX_DIM   16384
#define KPM_PATH_CAP  1024u

#define KPM_LOAD_SYM(dst, ptr)                                  \
    do {                                                        \
        void *kpm_tmp_ptr_ = (void *)(uintptr_t)(ptr);          \
        memcpy(&(dst), &kpm_tmp_ptr_, sizeof(dst));             \
    } while (0)

enum {
    KPM_GL_RGBA                   = 0x1908u,
    KPM_GL_RGBA8                  = 0x8058u,
    KPM_GL_UNSIGNED_BYTE          = 0x1401u,
    KPM_GL_TEXTURE_2D             = 0x0DE1u,
    KPM_GL_TEXTURE_MAG_FILTER     = 0x2800u,
    KPM_GL_TEXTURE_MIN_FILTER     = 0x2801u,
    KPM_GL_TEXTURE_WRAP_S         = 0x2802u,
    KPM_GL_TEXTURE_WRAP_T         = 0x2803u,
    KPM_GL_LINEAR                 = 0x2601u,
    KPM_GL_CLAMP_TO_EDGE          = 0x812Fu,
    KPM_GL_PACK_ALIGNMENT         = 0x0D05u,
    KPM_GL_COLOR_BUFFER_BIT       = 0x4000u,
    KPM_GL_FRAMEBUFFER            = 0x8D40u,
    KPM_GL_RENDERBUFFER           = 0x8D41u,
    KPM_GL_COLOR_ATTACHMENT0      = 0x8CE0u,
    KPM_GL_DEPTH24_STENCIL8       = 0x88F0u,
    KPM_GL_DEPTH_STENCIL_ATTACH   = 0x821Au,
    KPM_GL_FRAMEBUFFER_COMPLETE   = 0x8CD5u,
    KPM_PROJECTM_STEREO           = 2,
};

typedef uint32_t kpm_gluint;
typedef int32_t  kpm_glint;
typedef int32_t  kpm_glsizei;
typedef uint32_t kpm_glenum;
typedef uint32_t kpm_glbitfield;

typedef void (KPM_GLAPI *kpm_gl_viewport_fn)(kpm_glint, kpm_glint, kpm_glsizei, kpm_glsizei);
typedef void (KPM_GLAPI *kpm_gl_read_pixels_fn)(kpm_glint, kpm_glint, kpm_glsizei, kpm_glsizei, kpm_glenum, kpm_glenum, void *);
typedef void (KPM_GLAPI *kpm_gl_pixel_storei_fn)(kpm_glenum, kpm_glint);
typedef void (KPM_GLAPI *kpm_gl_clear_color_fn)(float, float, float, float);
typedef void (KPM_GLAPI *kpm_gl_clear_fn)(kpm_glbitfield);
typedef void (KPM_GLAPI *kpm_gl_finish_fn)(void);
typedef void (KPM_GLAPI *kpm_gl_gen_objs_fn)(kpm_glsizei, kpm_gluint *);
typedef void (KPM_GLAPI *kpm_gl_del_objs_fn)(kpm_glsizei, const kpm_gluint *);
typedef void (KPM_GLAPI *kpm_gl_bind_obj_fn)(kpm_glenum, kpm_gluint);
typedef void (KPM_GLAPI *kpm_gl_tex_image2d_fn)(kpm_glenum, kpm_glint, kpm_glint, kpm_glsizei, kpm_glsizei, kpm_glint, kpm_glenum, kpm_glenum, const void *);
typedef void (KPM_GLAPI *kpm_gl_tex_parami_fn)(kpm_glenum, kpm_glenum, kpm_glint);
typedef kpm_glenum (KPM_GLAPI *kpm_gl_check_fb_fn)(kpm_glenum);
typedef void (KPM_GLAPI *kpm_gl_fb_tex2d_fn)(kpm_glenum, kpm_glenum, kpm_glenum, kpm_gluint, kpm_glint);
typedef void (KPM_GLAPI *kpm_gl_rb_storage_fn)(kpm_glenum, kpm_glenum, kpm_glsizei, kpm_glsizei);
typedef void (KPM_GLAPI *kpm_gl_fb_rb_fn)(kpm_glenum, kpm_glenum, kpm_glenum, kpm_gluint);

typedef struct kpm_projectm *kpm_pm_handle;
typedef void (*kpm_pm_switch_failed_cb)(const char *preset_filename, const char *message, void *user_data);

typedef kpm_pm_handle (*kpm_pm_create_fn)(void);
typedef void (*kpm_pm_destroy_fn)(kpm_pm_handle);
typedef void (*kpm_pm_load_preset_fn)(kpm_pm_handle, const char *, bool);
typedef void (*kpm_pm_pcm_int16_fn)(kpm_pm_handle, const int16_t *, unsigned int, int);
typedef unsigned int (*kpm_pm_pcm_max_fn)(void);
typedef void (*kpm_pm_set_win_fn)(kpm_pm_handle, size_t, size_t);
typedef void (*kpm_pm_render_fbo_fn)(kpm_pm_handle, uint32_t);
typedef void (*kpm_pm_set_fail_cb_fn)(kpm_pm_handle, kpm_pm_switch_failed_cb, void *);

typedef struct {
    bool          in_use;
    uint32_t      gen;
    kpm_pm_handle pm;
    kpm_gluint    fbo;
    kpm_gluint    tex;
    kpm_gluint    rbo;
    int32_t       fbo_w;
    int32_t       fbo_h;
    int32_t       switch_failed;
    uint8_t      *scratch;
    size_t        scratch_cap;
} KpmSlot;

enum {
    KPM_GL_NONE = 0,
    KPM_GL_WGL  = 1,
    KPM_GL_EGL  = 2,
    KPM_GL_GLX  = 3,
    KPM_GL_CGL  = 4,
};

typedef struct {
    bool                    ready;
    int                     gl_kind;
#ifdef _WIN32
    HMODULE                 pm_lib;
    HMODULE                 user32_lib;
    HMODULE                 gdi32_lib;
    HMODULE                 opengl32_lib;
    HWND                    hwnd;
    HDC                     hdc;
    HGLRC                   hglrc;
    PROC (WINAPI *wgl_get_proc)(const char *);
    BOOL (WINAPI *wgl_make_cur)(HDC, HGLRC);
    BOOL (WINAPI *wgl_del_ctx)(HGLRC);
#else
    void                   *pm_lib;
    void                   *gl_lib;
    void                   *egl_lib;
    void                   *x11_lib;
    void                   *display;
    void                   *surface;
    void                   *context;
    void                   *(*egl_get_proc)(const char *);
    unsigned int            (*egl_make_cur)(void *, void *, void *, void *);
    unsigned int            (*egl_destroy_surf)(void *, void *);
    unsigned int            (*egl_destroy_ctx)(void *, void *);
    unsigned int            (*egl_terminate)(void *);
    void                   *(*glx_get_proc)(const uint8_t *);
    int                     (*glx_make_cur)(void *, uintptr_t, uintptr_t, void *);
    void                    (*glx_destroy_pbuf)(void *, uintptr_t);
    void                    (*glx_destroy_ctx)(void *, void *);
    int                     (*x_close_disp)(void *);
    uintptr_t               glx_pbuf;
    int32_t                 (*cgl_set_cur)(void *);
    int32_t                 (*cgl_destroy_ctx)(void *);
#endif
    kpm_gl_viewport_fn      glViewport;
    kpm_gl_read_pixels_fn   glReadPixels;
    kpm_gl_pixel_storei_fn  glPixelStorei;
    kpm_gl_clear_color_fn   glClearColor;
    kpm_gl_clear_fn         glClear;
    kpm_gl_finish_fn        glFinish;
    kpm_gl_gen_objs_fn      glGenTextures;
    kpm_gl_del_objs_fn      glDeleteTextures;
    kpm_gl_bind_obj_fn      glBindTexture;
    kpm_gl_tex_image2d_fn   glTexImage2D;
    kpm_gl_tex_parami_fn    glTexParameteri;
    kpm_gl_gen_objs_fn      glGenFramebuffers;
    kpm_gl_del_objs_fn      glDeleteFramebuffers;
    kpm_gl_bind_obj_fn      glBindFramebuffer;
    kpm_gl_check_fb_fn      glCheckFramebufferStatus;
    kpm_gl_fb_tex2d_fn      glFramebufferTexture2D;
    kpm_gl_gen_objs_fn      glGenRenderbuffers;
    kpm_gl_del_objs_fn      glDeleteRenderbuffers;
    kpm_gl_bind_obj_fn      glBindRenderbuffer;
    kpm_gl_rb_storage_fn    glRenderbufferStorage;
    kpm_gl_fb_rb_fn         glFramebufferRenderbuffer;
    kpm_pm_create_fn        pm_create;
    kpm_pm_destroy_fn       pm_destroy;
    kpm_pm_load_preset_fn   pm_load_preset_file;
    kpm_pm_pcm_int16_fn     pm_pcm_add_int16;
    kpm_pm_pcm_max_fn       pm_pcm_get_max_samples;
    kpm_pm_set_win_fn       pm_set_window_size;
    kpm_pm_render_fbo_fn    pm_opengl_render_frame_fbo;
    kpm_pm_set_fail_cb_fn   pm_set_preset_fail_cb;
    uint32_t                next_gen;
    KpmSlot                 slots[KPM_MAX_SLOTS];
} KpmRuntime;

static KpmRuntime g_kpm;

#ifdef _WIN32
static INIT_ONCE g_kpm_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_kpm_cs;

static BOOL CALLBACK kpm_cs_init_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)param;
    (void)ctx;
    InitializeCriticalSection(&g_kpm_cs);
    return TRUE;
}

static void kpm_lock(void) {
    InitOnceExecuteOnce(&g_kpm_once, kpm_cs_init_cb, NULL, NULL);
    EnterCriticalSection(&g_kpm_cs);
}

static void kpm_unlock(void) {
    LeaveCriticalSection(&g_kpm_cs);
}
#else
static pthread_mutex_t g_kpm_mu = PTHREAD_MUTEX_INITIALIZER;

static void kpm_lock(void) {
    (void)pthread_mutex_lock(&g_kpm_mu);
}

static void kpm_unlock(void) {
    (void)pthread_mutex_unlock(&g_kpm_mu);
}
#endif

static int kpm_copy_cstr(KometaPmSliceU8Ro s, char *dst, size_t cap) {
    if (s.len < 0 || (size_t)s.len >= cap) {
        return 0;
    }
    if (s.len > 0) {
        if (!s.data) {
            return 0;
        }
        if (memchr(s.data, 0, (size_t)s.len) != NULL) {
            return 0;
        }
        memcpy(dst, s.data, (size_t)s.len);
    }
    dst[s.len] = '\0';
    return 1;
}

static int kpm_join_path(const char *dir, const char *leaf, char *dst, size_t cap) {
    size_t dlen = strlen(dir);
    size_t llen = strlen(leaf);
    if (dlen == 0) {
        if (llen + 1 > cap) {
            return 0;
        }
        memcpy(dst, leaf, llen + 1);
        return 1;
    }
    bool has_sep = (dir[dlen - 1] == '/' || dir[dlen - 1] == '\\');
    size_t need = dlen + (has_sep ? 0u : 1u) + llen + 1u;
    if (need > cap) {
        return 0;
    }
    memcpy(dst, dir, dlen);
    size_t pos = dlen;
    if (!has_sep) {
#ifdef _WIN32
        dst[pos++] = '\\';
#else
        dst[pos++] = '/';
#endif
    }
    memcpy(dst + pos, leaf, llen + 1u);
#ifdef _WIN32
    for (size_t i = 0; dst[i] != '\0'; i++) {
        if (dst[i] == '/') {
            dst[i] = '\\';
        }
    }
#endif
    return 1;
}

static uint64_t kpm_pack_handle(uint32_t idx, uint32_t gen) {
    return ((uint64_t)gen << 32) | (uint64_t)(idx + 1u);
}

static KpmSlot *kpm_lookup_slot(uint64_t handle) {
    if (handle == 0u || !g_kpm.ready) {
        return NULL;
    }
    uint32_t raw_idx = (uint32_t)(handle & 0xFFFFFFFFu);
    uint32_t gen = (uint32_t)(handle >> 32);
    if (raw_idx == 0u || raw_idx > KPM_MAX_SLOTS) {
        return NULL;
    }
    KpmSlot *s = &g_kpm.slots[raw_idx - 1u];
    if (!s->in_use || s->gen != gen || !s->pm) {
        return NULL;
    }
    return s;
}

static void *kpm_gl_proc(const char *name) {
#ifdef _WIN32
    if (g_kpm.wgl_get_proc) {
        PROC p = g_kpm.wgl_get_proc(name);
        uintptr_t u = (uintptr_t)p;
        if (u != 0u && u > 3u && u != (uintptr_t)-1) {
            return (void *)u;
        }
    }
    if (g_kpm.opengl32_lib) {
        FARPROC p = GetProcAddress(g_kpm.opengl32_lib, name);
        if (p) {
            return (void *)(uintptr_t)p;
        }
    }
    return NULL;
#else
    if (g_kpm.gl_kind == KPM_GL_EGL && g_kpm.egl_get_proc) {
        void *p = g_kpm.egl_get_proc(name);
        if (p) {
            return p;
        }
    }
    if (g_kpm.gl_kind == KPM_GL_GLX && g_kpm.glx_get_proc) {
        void *p = g_kpm.glx_get_proc((const uint8_t *)name);
        if (p) {
            return p;
        }
    }
    if (g_kpm.gl_lib) {
        void *p = dlsym(g_kpm.gl_lib, name);
        if (p) {
            return p;
        }
    }
    return NULL;
#endif
}

static bool kpm_gl_make_current(void) {
    if (g_kpm.gl_kind == KPM_GL_NONE) {
        return false;
    }
#ifdef _WIN32
    if (!g_kpm.wgl_make_cur || !g_kpm.hdc || !g_kpm.hglrc) {
        return false;
    }
    return g_kpm.wgl_make_cur(g_kpm.hdc, g_kpm.hglrc) != FALSE;
#else
    if (g_kpm.gl_kind == KPM_GL_EGL && g_kpm.egl_make_cur) {
        return g_kpm.egl_make_cur(g_kpm.display, g_kpm.surface, g_kpm.surface, g_kpm.context) != 0u;
    }
    if (g_kpm.gl_kind == KPM_GL_GLX && g_kpm.glx_make_cur) {
        return g_kpm.glx_make_cur(g_kpm.display, g_kpm.glx_pbuf, g_kpm.glx_pbuf, g_kpm.context) != 0;
    }
    if (g_kpm.gl_kind == KPM_GL_CGL && g_kpm.cgl_set_cur) {
        return g_kpm.cgl_set_cur(g_kpm.context) == 0;
    }
    return false;
#endif
}

static bool kpm_resolve_gl_funcs(void) {
    KPM_LOAD_SYM(g_kpm.glViewport, kpm_gl_proc("glViewport"));
    KPM_LOAD_SYM(g_kpm.glReadPixels, kpm_gl_proc("glReadPixels"));
    KPM_LOAD_SYM(g_kpm.glPixelStorei, kpm_gl_proc("glPixelStorei"));
    KPM_LOAD_SYM(g_kpm.glClearColor, kpm_gl_proc("glClearColor"));
    KPM_LOAD_SYM(g_kpm.glClear, kpm_gl_proc("glClear"));
    KPM_LOAD_SYM(g_kpm.glFinish, kpm_gl_proc("glFinish"));
    KPM_LOAD_SYM(g_kpm.glGenTextures, kpm_gl_proc("glGenTextures"));
    KPM_LOAD_SYM(g_kpm.glDeleteTextures, kpm_gl_proc("glDeleteTextures"));
    KPM_LOAD_SYM(g_kpm.glBindTexture, kpm_gl_proc("glBindTexture"));
    KPM_LOAD_SYM(g_kpm.glTexImage2D, kpm_gl_proc("glTexImage2D"));
    KPM_LOAD_SYM(g_kpm.glTexParameteri, kpm_gl_proc("glTexParameteri"));
    KPM_LOAD_SYM(g_kpm.glGenFramebuffers, kpm_gl_proc("glGenFramebuffers"));
    KPM_LOAD_SYM(g_kpm.glDeleteFramebuffers, kpm_gl_proc("glDeleteFramebuffers"));
    KPM_LOAD_SYM(g_kpm.glBindFramebuffer, kpm_gl_proc("glBindFramebuffer"));
    KPM_LOAD_SYM(g_kpm.glCheckFramebufferStatus, kpm_gl_proc("glCheckFramebufferStatus"));
    KPM_LOAD_SYM(g_kpm.glFramebufferTexture2D, kpm_gl_proc("glFramebufferTexture2D"));
    KPM_LOAD_SYM(g_kpm.glGenRenderbuffers, kpm_gl_proc("glGenRenderbuffers"));
    KPM_LOAD_SYM(g_kpm.glDeleteRenderbuffers, kpm_gl_proc("glDeleteRenderbuffers"));
    KPM_LOAD_SYM(g_kpm.glBindRenderbuffer, kpm_gl_proc("glBindRenderbuffer"));
    KPM_LOAD_SYM(g_kpm.glRenderbufferStorage, kpm_gl_proc("glRenderbufferStorage"));
    KPM_LOAD_SYM(g_kpm.glFramebufferRenderbuffer, kpm_gl_proc("glFramebufferRenderbuffer"));
    return g_kpm.glViewport && g_kpm.glReadPixels && g_kpm.glPixelStorei &&
           g_kpm.glGenTextures && g_kpm.glDeleteTextures && g_kpm.glBindTexture &&
           g_kpm.glTexImage2D && g_kpm.glTexParameteri &&
           g_kpm.glGenFramebuffers && g_kpm.glDeleteFramebuffers &&
           g_kpm.glBindFramebuffer && g_kpm.glCheckFramebufferStatus &&
           g_kpm.glFramebufferTexture2D;
}

static void kpm_gl_teardown(void) {
#ifdef _WIN32
    if (g_kpm.wgl_make_cur) {
        (void)g_kpm.wgl_make_cur(NULL, NULL);
    }
    if (g_kpm.wgl_del_ctx && g_kpm.hglrc) {
        (void)g_kpm.wgl_del_ctx(g_kpm.hglrc);
    }
    if (g_kpm.user32_lib && g_kpm.hwnd) {
        typedef BOOL (WINAPI *dst_win_fn)(HWND);
        typedef BOOL (WINAPI *unreg_cls_fn)(LPCSTR, HINSTANCE);
        dst_win_fn dst_win = NULL;
        unreg_cls_fn unreg_cls = NULL;
        KPM_LOAD_SYM(dst_win, GetProcAddress(g_kpm.user32_lib, "DestroyWindow"));
        KPM_LOAD_SYM(unreg_cls, GetProcAddress(g_kpm.user32_lib, "UnregisterClassA"));
        if (dst_win) {
            (void)dst_win(g_kpm.hwnd);
        }
        if (unreg_cls) {
            (void)unreg_cls("KometaPmOffscreenWnd", GetModuleHandleA(NULL));
        }
    }
    if (g_kpm.opengl32_lib) { FreeLibrary(g_kpm.opengl32_lib); }
    if (g_kpm.gdi32_lib) { FreeLibrary(g_kpm.gdi32_lib); }
    if (g_kpm.user32_lib) { FreeLibrary(g_kpm.user32_lib); }
    g_kpm.hwnd = NULL;
    g_kpm.hdc = NULL;
    g_kpm.hglrc = NULL;
    g_kpm.opengl32_lib = NULL;
    g_kpm.gdi32_lib = NULL;
    g_kpm.user32_lib = NULL;
#else
    if (g_kpm.gl_kind == KPM_GL_EGL && g_kpm.display) {
        if (g_kpm.egl_make_cur) { (void)g_kpm.egl_make_cur(g_kpm.display, NULL, NULL, NULL); }
        if (g_kpm.egl_destroy_ctx && g_kpm.context) { (void)g_kpm.egl_destroy_ctx(g_kpm.display, g_kpm.context); }
        if (g_kpm.egl_destroy_surf && g_kpm.surface) { (void)g_kpm.egl_destroy_surf(g_kpm.display, g_kpm.surface); }
        if (g_kpm.egl_terminate) { (void)g_kpm.egl_terminate(g_kpm.display); }
    } else if (g_kpm.gl_kind == KPM_GL_GLX && g_kpm.display) {
        if (g_kpm.glx_make_cur) { (void)g_kpm.glx_make_cur(g_kpm.display, 0u, 0u, NULL); }
        if (g_kpm.glx_destroy_ctx && g_kpm.context) { g_kpm.glx_destroy_ctx(g_kpm.display, g_kpm.context); }
        if (g_kpm.glx_destroy_pbuf && g_kpm.glx_pbuf) { g_kpm.glx_destroy_pbuf(g_kpm.display, g_kpm.glx_pbuf); }
        if (g_kpm.x_close_disp) { (void)g_kpm.x_close_disp(g_kpm.display); }
    } else if (g_kpm.gl_kind == KPM_GL_CGL) {
        if (g_kpm.cgl_set_cur) { (void)g_kpm.cgl_set_cur(NULL); }
        if (g_kpm.cgl_destroy_ctx && g_kpm.context) { (void)g_kpm.cgl_destroy_ctx(g_kpm.context); }
    }
    if (g_kpm.egl_lib) { dlclose(g_kpm.egl_lib); }
    if (g_kpm.x11_lib) { dlclose(g_kpm.x11_lib); }
    if (g_kpm.gl_lib) { dlclose(g_kpm.gl_lib); }
    g_kpm.egl_lib = NULL;
    g_kpm.x11_lib = NULL;
    g_kpm.gl_lib = NULL;
    g_kpm.display = NULL;
    g_kpm.surface = NULL;
    g_kpm.context = NULL;
    g_kpm.glx_pbuf = 0u;
#endif
    g_kpm.gl_kind = KPM_GL_NONE;
}

#ifdef _WIN32
static bool kpm_wgl_create_ctx(HDC hdc) {
    typedef HGLRC (WINAPI *wgl_create_fn)(HDC);
    typedef HGLRC (WINAPI *wgl_attribs_fn)(HDC, HGLRC, const int *);

    wgl_create_fn wcreate = NULL;
    KPM_LOAD_SYM(wcreate, GetProcAddress(g_kpm.opengl32_lib, "wglCreateContext"));
    KPM_LOAD_SYM(g_kpm.wgl_del_ctx, GetProcAddress(g_kpm.opengl32_lib, "wglDeleteContext"));
    KPM_LOAD_SYM(g_kpm.wgl_make_cur, GetProcAddress(g_kpm.opengl32_lib, "wglMakeCurrent"));
    KPM_LOAD_SYM(g_kpm.wgl_get_proc, GetProcAddress(g_kpm.opengl32_lib, "wglGetProcAddress"));
    if (!wcreate || !g_kpm.wgl_del_ctx || !g_kpm.wgl_make_cur || !g_kpm.wgl_get_proc) {
        return false;
    }

    HGLRC temp = wcreate(hdc);
    if (!temp || !g_kpm.wgl_make_cur(hdc, temp)) {
        if (temp) { (void)g_kpm.wgl_del_ctx(temp); }
        return false;
    }
    g_kpm.hglrc = temp;
    g_kpm.gl_kind = KPM_GL_WGL;

    wgl_attribs_fn create_attribs = NULL;
    KPM_LOAD_SYM(create_attribs, g_kpm.wgl_get_proc("wglCreateContextAttribsARB"));
    if (create_attribs) {
        const int attribs[] = { 0x2091, 3, 0x2092, 3, 0x9126, 1, 0 };
        HGLRC core = create_attribs(hdc, NULL, attribs);
        if (core && g_kpm.wgl_make_cur(hdc, core)) {
            (void)g_kpm.wgl_del_ctx(temp);
            g_kpm.hglrc = core;
        } else if (core) {
            (void)g_kpm.wgl_del_ctx(core);
        }
    }
    return true;
}

static bool kpm_gl_init(void) {
    typedef ATOM (WINAPI *reg_cls_fn)(const WNDCLASSEXA *);
    typedef HWND (WINAPI *create_win_fn)(DWORD, LPCSTR, LPCSTR, DWORD, int, int, int, int, HWND, HMENU, HINSTANCE, LPVOID);
    typedef HDC (WINAPI *get_dc_fn)(HWND);
    typedef int (WINAPI *choose_pf_fn)(HDC, const PIXELFORMATDESCRIPTOR *);
    typedef BOOL (WINAPI *set_pf_fn)(HDC, int, const PIXELFORMATDESCRIPTOR *);

    g_kpm.user32_lib = LoadLibraryA("user32.dll");
    g_kpm.gdi32_lib = LoadLibraryA("gdi32.dll");
    g_kpm.opengl32_lib = LoadLibraryA("opengl32.dll");
    if (!g_kpm.user32_lib || !g_kpm.gdi32_lib || !g_kpm.opengl32_lib) {
        kpm_gl_teardown();
        return false;
    }

    reg_cls_fn rc = NULL;
    WNDPROC def_wp = NULL;
    create_win_fn cw = NULL;
    get_dc_fn gdc = NULL;
    choose_pf_fn cpf = NULL;
    set_pf_fn spf = NULL;
    KPM_LOAD_SYM(rc, GetProcAddress(g_kpm.user32_lib, "RegisterClassExA"));
    KPM_LOAD_SYM(def_wp, GetProcAddress(g_kpm.user32_lib, "DefWindowProcA"));
    KPM_LOAD_SYM(cw, GetProcAddress(g_kpm.user32_lib, "CreateWindowExA"));
    KPM_LOAD_SYM(gdc, GetProcAddress(g_kpm.user32_lib, "GetDC"));
    KPM_LOAD_SYM(cpf, GetProcAddress(g_kpm.gdi32_lib, "ChoosePixelFormat"));
    KPM_LOAD_SYM(spf, GetProcAddress(g_kpm.gdi32_lib, "SetPixelFormat"));
    if (!rc || !def_wp || !cw || !gdc || !cpf || !spf) {
        kpm_gl_teardown();
        return false;
    }

    HINSTANCE hinst = GetModuleHandleA(NULL);
    WNDCLASSEXA wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    wc.style = CS_OWNDC;
    wc.lpfnWndProc = def_wp;
    wc.hInstance = hinst;
    wc.lpszClassName = "KometaPmOffscreenWnd";
    (void)rc(&wc);

    g_kpm.hwnd = cw(0, "KometaPmOffscreenWnd", "kometa_pm",
                    WS_POPUP | WS_CLIPCHILDREN | WS_CLIPSIBLINGS,
                    0, 0, 64, 64, NULL, NULL, hinst, NULL);
    g_kpm.hdc = g_kpm.hwnd ? gdc(g_kpm.hwnd) : NULL;
    if (!g_kpm.hdc) {
        kpm_gl_teardown();
        return false;
    }

    PIXELFORMATDESCRIPTOR pfd;
    memset(&pfd, 0, sizeof(pfd));
    pfd.nSize = sizeof(pfd);
    pfd.nVersion = 1;
    pfd.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
    pfd.iPixelType = PFD_TYPE_RGBA;
    pfd.cColorBits = 32;
    pfd.cDepthBits = 24;
    pfd.cStencilBits = 8;
    pfd.iLayerType = PFD_MAIN_PLANE;

    int pf = cpf(g_kpm.hdc, &pfd);
    if (pf == 0 || !spf(g_kpm.hdc, pf, &pfd) || !kpm_wgl_create_ctx(g_kpm.hdc) || !kpm_resolve_gl_funcs()) {
        kpm_gl_teardown();
        return false;
    }
    return true;
}
#elif defined(__APPLE__)
static bool kpm_gl_init(void) {
    typedef int32_t (*cgl_choose_fn)(const int32_t *, void **, int32_t *);
    typedef int32_t (*cgl_create_fn)(void *, void *, void **);
    typedef int32_t (*cgl_destroy_pf_fn)(void *);

    g_kpm.gl_lib = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL);
    if (!g_kpm.gl_lib) {
        return false;
    }
    cgl_choose_fn choose_pf = NULL;
    cgl_create_fn create_ctx = NULL;
    cgl_destroy_pf_fn destroy_pf = NULL;
    KPM_LOAD_SYM(choose_pf, dlsym(g_kpm.gl_lib, "CGLChoosePixelFormat"));
    KPM_LOAD_SYM(create_ctx, dlsym(g_kpm.gl_lib, "CGLCreateContext"));
    KPM_LOAD_SYM(destroy_pf, dlsym(g_kpm.gl_lib, "CGLDestroyPixelFormat"));
    KPM_LOAD_SYM(g_kpm.cgl_set_cur, dlsym(g_kpm.gl_lib, "CGLSetCurrentContext"));
    KPM_LOAD_SYM(g_kpm.cgl_destroy_ctx, dlsym(g_kpm.gl_lib, "CGLDestroyContext"));
    if (!choose_pf || !create_ctx || !destroy_pf || !g_kpm.cgl_set_cur || !g_kpm.cgl_destroy_ctx) {
        kpm_gl_teardown();
        return false;
    }
    const int32_t attrs[] = { 99 /* kCGLPFAOpenGLProfile */, 0x3200 /* 3.2 Core */, 8 /* ColorSize */, 24, 11 /* AlphaSize */, 8, 0 };
    void *pix = NULL;
    int32_t npix = 0;
    if (choose_pf(attrs, &pix, &npix) != 0 || !pix) {
        kpm_gl_teardown();
        return false;
    }
    void *ctx = NULL;
    int32_t err = create_ctx(pix, NULL, &ctx);
    (void)destroy_pf(pix);
    if (err != 0 || !ctx || g_kpm.cgl_set_cur(ctx) != 0) {
        if (ctx) { (void)g_kpm.cgl_destroy_ctx(ctx); }
        kpm_gl_teardown();
        return false;
    }
    g_kpm.context = ctx;
    g_kpm.gl_kind = KPM_GL_CGL;
    if (!kpm_resolve_gl_funcs()) {
        kpm_gl_teardown();
        return false;
    }
    return true;
}
#else
static bool kpm_gl_init_egl(void) {
    typedef void *(*egl_get_disp_fn)(void *);
    typedef void *(*egl_plat_disp_fn)(unsigned int, void *, const int *);
    typedef unsigned int (*egl_init_fn)(void *, int *, int *);
    typedef unsigned int (*egl_bind_api_fn)(unsigned int);
    typedef unsigned int (*egl_choose_cfg_fn)(void *, const int *, void **, int, int *);
    typedef void *(*egl_create_pbuf_fn)(void *, void *, const int *);
    typedef void *(*egl_create_ctx_fn)(void *, void *, void *, const int *);

    g_kpm.egl_lib = dlopen("libEGL.so.1", RTLD_LAZY | RTLD_LOCAL);
    if (!g_kpm.egl_lib) { g_kpm.egl_lib = dlopen("libEGL.so", RTLD_LAZY | RTLD_LOCAL); }
    if (!g_kpm.egl_lib) { return false; }

    g_kpm.gl_lib = dlopen("libOpenGL.so.0", RTLD_LAZY | RTLD_LOCAL);
    if (!g_kpm.gl_lib) { g_kpm.gl_lib = dlopen("libGL.so.1", RTLD_LAZY | RTLD_LOCAL); }

    egl_get_disp_fn get_disp = NULL;
    egl_plat_disp_fn get_plat = NULL;
    egl_init_fn init_fn = NULL;
    egl_bind_api_fn bind_api = NULL;
    egl_choose_cfg_fn choose_cfg = NULL;
    egl_create_pbuf_fn create_pbuf = NULL;
    egl_create_ctx_fn create_ctx = NULL;
    KPM_LOAD_SYM(g_kpm.egl_get_proc, dlsym(g_kpm.egl_lib, "eglGetProcAddress"));
    KPM_LOAD_SYM(get_disp, dlsym(g_kpm.egl_lib, "eglGetDisplay"));
    KPM_LOAD_SYM(init_fn, dlsym(g_kpm.egl_lib, "eglInitialize"));
    KPM_LOAD_SYM(g_kpm.egl_terminate, dlsym(g_kpm.egl_lib, "eglTerminate"));
    KPM_LOAD_SYM(bind_api, dlsym(g_kpm.egl_lib, "eglBindAPI"));
    KPM_LOAD_SYM(choose_cfg, dlsym(g_kpm.egl_lib, "eglChooseConfig"));
    KPM_LOAD_SYM(create_pbuf, dlsym(g_kpm.egl_lib, "eglCreatePbufferSurface"));
    KPM_LOAD_SYM(g_kpm.egl_destroy_surf, dlsym(g_kpm.egl_lib, "eglDestroySurface"));
    KPM_LOAD_SYM(create_ctx, dlsym(g_kpm.egl_lib, "eglCreateContext"));
    KPM_LOAD_SYM(g_kpm.egl_destroy_ctx, dlsym(g_kpm.egl_lib, "eglDestroyContext"));
    KPM_LOAD_SYM(g_kpm.egl_make_cur, dlsym(g_kpm.egl_lib, "eglMakeCurrent"));
    if (!g_kpm.egl_get_proc || !get_disp || !init_fn || !bind_api || !choose_cfg || !create_ctx || !g_kpm.egl_make_cur) {
        kpm_gl_teardown();
        return false;
    }

    void *dpy = get_disp(NULL);
    if (!dpy) {
        KPM_LOAD_SYM(get_plat, g_kpm.egl_get_proc("eglGetPlatformDisplayEXT"));
        if (get_plat) { dpy = get_plat(0x31DDu, NULL, NULL); }
    }
    if (!dpy || !init_fn(dpy, NULL, NULL)) {
        kpm_gl_teardown();
        return false;
    }
    g_kpm.display = dpy;
    g_kpm.gl_kind = KPM_GL_EGL;
    if (!bind_api(0x30A2u)) {
        kpm_gl_teardown();
        return false;
    }

    const int cfg_attrs[] = {
        0x3033, 0x0001, /* SURFACE_TYPE, PBUFFER_BIT */
        0x3040, 0x0008, /* RENDERABLE_TYPE, OPENGL_BIT */
        0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8,
        0x3038 /* EGL_NONE */
    };
    void *cfg = NULL;
    int ncfg = 0;
    if (!choose_cfg(dpy, cfg_attrs, &cfg, 1, &ncfg) || ncfg <= 0 || !cfg) {
        kpm_gl_teardown();
        return false;
    }
    const int pbuf_attrs[] = { 0x3057, 64, 0x3056, 64, 0x3038 };
    if (create_pbuf) {
        g_kpm.surface = create_pbuf(dpy, cfg, pbuf_attrs);
    }
    const int ctx_attrs[] = { 0x3098, 3, 0x30FB, 3, 0x3038 };
    g_kpm.context = create_ctx(dpy, cfg, NULL, ctx_attrs);
    if (!g_kpm.context) {
        g_kpm.context = create_ctx(dpy, cfg, NULL, NULL);
    }
    if (!g_kpm.context || !g_kpm.egl_make_cur(dpy, g_kpm.surface, g_kpm.surface, g_kpm.context)) {
        kpm_gl_teardown();
        return false;
    }
    if (!kpm_resolve_gl_funcs()) {
        kpm_gl_teardown();
        return false;
    }
    return true;
}

static volatile int g_kpm_x11_err = 0;

static int kpm_x11_trap_handler(void *dpy, void *ev) {
    (void)dpy;
    (void)ev;
    g_kpm_x11_err = 1;
    return 0;
}

static bool kpm_gl_init_glx(void) {
    typedef void *(*x_open_fn)(const char *);
    typedef int (*x_def_scr_fn)(void *);
    typedef void **(*glx_fb_fn)(void *, int, const int *, int *);
    typedef uintptr_t (*glx_pbuf_fn)(void *, void *, const int *);
    typedef void *(*glx_ctx_arb_fn)(void *, void *, void *, int, const int *);
    typedef void *(*glx_new_ctx_fn)(void *, void *, int, void *, int);
    typedef void (*x_free_fn)(void *);
    typedef int (*kpm_x_err_handler_fn)(void *, void *);
    typedef kpm_x_err_handler_fn (*kpm_x_set_err_fn)(kpm_x_err_handler_fn);
    typedef int (*kpm_x_sync_fn)(void *, int);

    g_kpm.x11_lib = dlopen("libX11.so.6", RTLD_LAZY | RTLD_LOCAL);
    g_kpm.gl_lib = dlopen("libGL.so.1", RTLD_LAZY | RTLD_LOCAL);
    if (!g_kpm.gl_lib) { g_kpm.gl_lib = dlopen("libGL.so", RTLD_LAZY | RTLD_LOCAL); }
    if (!g_kpm.x11_lib || !g_kpm.gl_lib) { kpm_gl_teardown(); return false; }

    x_open_fn xopen = NULL;
    x_def_scr_fn xscr = NULL;
    x_free_fn xfree = NULL;
    kpm_x_set_err_fn xset_err = NULL;
    kpm_x_sync_fn xsync = NULL;
    glx_fb_fn choose_fb = NULL;
    glx_pbuf_fn create_pb = NULL;
    glx_new_ctx_fn new_ctx = NULL;
    KPM_LOAD_SYM(xopen, dlsym(g_kpm.x11_lib, "XOpenDisplay"));
    KPM_LOAD_SYM(xscr, dlsym(g_kpm.x11_lib, "XDefaultScreen"));
    KPM_LOAD_SYM(xfree, dlsym(g_kpm.x11_lib, "XFree"));
    KPM_LOAD_SYM(xset_err, dlsym(g_kpm.x11_lib, "XSetErrorHandler"));
    KPM_LOAD_SYM(xsync, dlsym(g_kpm.x11_lib, "XSync"));
    KPM_LOAD_SYM(g_kpm.x_close_disp, dlsym(g_kpm.x11_lib, "XCloseDisplay"));
    KPM_LOAD_SYM(choose_fb, dlsym(g_kpm.gl_lib, "glXChooseFBConfig"));
    KPM_LOAD_SYM(create_pb, dlsym(g_kpm.gl_lib, "glXCreatePbuffer"));
    KPM_LOAD_SYM(g_kpm.glx_destroy_pbuf, dlsym(g_kpm.gl_lib, "glXDestroyPbuffer"));
    KPM_LOAD_SYM(new_ctx, dlsym(g_kpm.gl_lib, "glXCreateNewContext"));
    KPM_LOAD_SYM(g_kpm.glx_destroy_ctx, dlsym(g_kpm.gl_lib, "glXDestroyContext"));
    KPM_LOAD_SYM(g_kpm.glx_make_cur, dlsym(g_kpm.gl_lib, "glXMakeContextCurrent"));
    KPM_LOAD_SYM(g_kpm.glx_get_proc, dlsym(g_kpm.gl_lib, "glXGetProcAddressARB"));
    if (!xopen || !xscr || !choose_fb || !create_pb || !new_ctx || !g_kpm.glx_make_cur) {
        kpm_gl_teardown();
        return false;
    }

    void *dpy = xopen(NULL);
    if (!dpy) { kpm_gl_teardown(); return false; }
    g_kpm.display = dpy;
    g_kpm.gl_kind = KPM_GL_GLX;

    const int fb_attrs[] = { 0x8010 /* DRAWABLE_TYPE */, 0x0004 /* PBUFFER_BIT */, 0x8011 /* RENDER_TYPE */, 0x0001 /* RGBA_BIT */, 8, 8, 9, 8, 10, 8, 11, 8, 0 };
    int nfb = 0;
    void **fbs = choose_fb(dpy, xscr(dpy), fb_attrs, &nfb);
    if (!fbs || nfb <= 0) { kpm_gl_teardown(); return false; }
    void *fb = fbs[0];
    if (xfree) { xfree(fbs); }

    const int pb_attrs[] = { 0x8041 /* PBUFFER_WIDTH */, 64, 0x8040 /* PBUFFER_HEIGHT */, 64, 0 };
    g_kpm.glx_pbuf = create_pb(dpy, fb, pb_attrs);
    if (!g_kpm.glx_pbuf) { kpm_gl_teardown(); return false; }

    glx_ctx_arb_fn ctx_arb = NULL;
    if (g_kpm.glx_get_proc) { KPM_LOAD_SYM(ctx_arb, g_kpm.glx_get_proc((const uint8_t *)"glXCreateContextAttribsARB")); }
    if (ctx_arb) {
        const int ca[] = { 0x2091, 3, 0x2092, 3, 0x9126, 1, 0 };
        g_kpm_x11_err = 0;
        kpm_x_err_handler_fn prev_err = xset_err ? xset_err(kpm_x11_trap_handler) : NULL;
        g_kpm.context = ctx_arb(dpy, fb, NULL, 1, ca);
        if (xsync) { (void)xsync(dpy, 0); }
        if (xset_err) { (void)xset_err(prev_err); }
        if (g_kpm_x11_err != 0) { g_kpm.context = NULL; }
    }
    if (!g_kpm.context) {
        g_kpm_x11_err = 0;
        kpm_x_err_handler_fn prev_err = xset_err ? xset_err(kpm_x11_trap_handler) : NULL;
        g_kpm.context = new_ctx(dpy, fb, 0x8014 /* RGBA_TYPE */, NULL, 1);
        if (xsync) { (void)xsync(dpy, 0); }
        if (xset_err) { (void)xset_err(prev_err); }
        if (g_kpm_x11_err != 0) { g_kpm.context = NULL; }
    }
    if (!g_kpm.context || !g_kpm.glx_make_cur(dpy, g_kpm.glx_pbuf, g_kpm.glx_pbuf, g_kpm.context)) {
        kpm_gl_teardown();
        return false;
    }
    if (!kpm_resolve_gl_funcs()) { kpm_gl_teardown(); return false; }
    return true;
}

static bool kpm_gl_init(void) {
    if (kpm_gl_init_egl()) { return true; }
    return kpm_gl_init_glx();
}
#endif

static void kpm_pm_unload_lib(void) {
#ifdef _WIN32
    if (g_kpm.pm_lib) {
        FreeLibrary(g_kpm.pm_lib);
        g_kpm.pm_lib = NULL;
    }
#else
    if (g_kpm.pm_lib) {
        dlclose(g_kpm.pm_lib);
        g_kpm.pm_lib = NULL;
    }
#endif
    g_kpm.pm_create = NULL;
    g_kpm.pm_destroy = NULL;
    g_kpm.pm_load_preset_file = NULL;
    g_kpm.pm_pcm_add_int16 = NULL;
    g_kpm.pm_pcm_get_max_samples = NULL;
    g_kpm.pm_set_window_size = NULL;
    g_kpm.pm_opengl_render_frame_fbo = NULL;
    g_kpm.pm_set_preset_fail_cb = NULL;
}

static bool kpm_pm_try_open(const char *path) {
#ifdef _WIN32
    if (strchr(path, '\\') != NULL || strchr(path, '/') != NULL) {
        DWORD attr = GetFileAttributesA(path);
        if (attr == INVALID_FILE_ATTRIBUTES || (attr & FILE_ATTRIBUTE_DIRECTORY) != 0u) {
            return false;
        }
        g_kpm.pm_lib = LoadLibraryExA(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
    } else {
        g_kpm.pm_lib = LoadLibraryA(path);
    }
    return g_kpm.pm_lib != NULL;
#else
    if (strchr(path, '/') != NULL && access(path, R_OK) != 0) {
        return false;
    }
    g_kpm.pm_lib = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
    return g_kpm.pm_lib != NULL;
#endif
}

static bool kpm_pm_load_lib(const char *search_dir) {
#ifdef _WIN32
    static const char *const k_names[] = { "projectM-4.dll", "libprojectM-4.dll" };
#elif defined(__APPLE__)
    static const char *const k_names[] = { "libprojectM-4.4.dylib", "libprojectM-4.dylib" };
#else
    static const char *const k_names[] = { "libprojectM-4.so.4", "libprojectM-4.so" };
#endif
    const size_t n_names = sizeof(k_names) / sizeof(k_names[0]);
    bool opened = false;
    char full[KPM_PATH_CAP];

    if (search_dir && search_dir[0] != '\0') {
        for (size_t i = 0; i < n_names; i++) {
            if (kpm_join_path(search_dir, k_names[i], full, sizeof(full)) && kpm_pm_try_open(full)) {
                opened = true;
                break;
            }
        }
    } else {
        for (size_t i = 0; i < n_names; i++) {
            if (kpm_pm_try_open(k_names[i])) {
                opened = true;
                break;
            }
        }
    }
    if (!opened) {
        return false;
    }

#ifdef _WIN32
#define KPM_PM_SYM(dst, name) KPM_LOAD_SYM(dst, GetProcAddress(g_kpm.pm_lib, name))
#else
#define KPM_PM_SYM(dst, name) KPM_LOAD_SYM(dst, dlsym(g_kpm.pm_lib, name))
#endif
    KPM_PM_SYM(g_kpm.pm_create, "projectm_create");
    KPM_PM_SYM(g_kpm.pm_destroy, "projectm_destroy");
    KPM_PM_SYM(g_kpm.pm_load_preset_file, "projectm_load_preset_file");
    KPM_PM_SYM(g_kpm.pm_pcm_add_int16, "projectm_pcm_add_int16");
    KPM_PM_SYM(g_kpm.pm_pcm_get_max_samples, "projectm_pcm_get_max_samples");
    KPM_PM_SYM(g_kpm.pm_set_window_size, "projectm_set_window_size");
    KPM_PM_SYM(g_kpm.pm_opengl_render_frame_fbo, "projectm_opengl_render_frame_fbo");
    KPM_PM_SYM(g_kpm.pm_set_preset_fail_cb, "projectm_set_preset_switch_failed_event_callback");
#undef KPM_PM_SYM

    if (!g_kpm.pm_create || !g_kpm.pm_destroy || !g_kpm.pm_load_preset_file ||
        !g_kpm.pm_pcm_add_int16 || !g_kpm.pm_set_window_size || !g_kpm.pm_opengl_render_frame_fbo) {
        kpm_pm_unload_lib();
        return false;
    }
    return true;
}

static void kpm_switch_failed_cb(const char *preset_filename, const char *message, void *user_data) {
    (void)preset_filename;
    (void)message;
    if (user_data) {
        KpmSlot *s = (KpmSlot *)user_data;
        s->switch_failed = 1;
    }
}

static void kpm_slot_free_gl(KpmSlot *s) {
    if (g_kpm.gl_kind != KPM_GL_NONE && kpm_gl_make_current()) {
        if (s->fbo != 0u && g_kpm.glDeleteFramebuffers) {
            g_kpm.glDeleteFramebuffers(1, &s->fbo);
        }
        if (s->tex != 0u && g_kpm.glDeleteTextures) {
            g_kpm.glDeleteTextures(1, &s->tex);
        }
        if (s->rbo != 0u && g_kpm.glDeleteRenderbuffers) {
            g_kpm.glDeleteRenderbuffers(1, &s->rbo);
        }
    }
    s->fbo = 0u;
    s->tex = 0u;
    s->rbo = 0u;
    s->fbo_w = 0;
    s->fbo_h = 0;
}

static void kpm_slot_destroy_locked(KpmSlot *s) {
    if (!s->in_use) {
        return;
    }
    if (s->pm && g_kpm.pm_destroy) {
        if (g_kpm.gl_kind != KPM_GL_NONE) {
            (void)kpm_gl_make_current();
        }
        g_kpm.pm_destroy(s->pm);
    }
    kpm_slot_free_gl(s);
    free(s->scratch);
    s->scratch = NULL;
    s->scratch_cap = 0u;
    s->pm = NULL;
    s->in_use = false;
    s->switch_failed = 0;
}

static bool kpm_slot_ensure_fbo(KpmSlot *s, int32_t w, int32_t h) {
    if (s->fbo != 0u && s->tex != 0u && s->fbo_w == w && s->fbo_h == h) {
        return true;
    }
    kpm_slot_free_gl(s);

    g_kpm.glGenTextures(1, &s->tex);
    if (s->tex == 0u) {
        return false;
    }
    g_kpm.glBindTexture(KPM_GL_TEXTURE_2D, s->tex);
    g_kpm.glTexParameteri(KPM_GL_TEXTURE_2D, KPM_GL_TEXTURE_MIN_FILTER, (kpm_glint)KPM_GL_LINEAR);
    g_kpm.glTexParameteri(KPM_GL_TEXTURE_2D, KPM_GL_TEXTURE_MAG_FILTER, (kpm_glint)KPM_GL_LINEAR);
    g_kpm.glTexParameteri(KPM_GL_TEXTURE_2D, KPM_GL_TEXTURE_WRAP_S, (kpm_glint)KPM_GL_CLAMP_TO_EDGE);
    g_kpm.glTexParameteri(KPM_GL_TEXTURE_2D, KPM_GL_TEXTURE_WRAP_T, (kpm_glint)KPM_GL_CLAMP_TO_EDGE);
    g_kpm.glTexImage2D(KPM_GL_TEXTURE_2D, 0, (kpm_glint)KPM_GL_RGBA8, w, h, 0, KPM_GL_RGBA, KPM_GL_UNSIGNED_BYTE, NULL);

    g_kpm.glGenFramebuffers(1, &s->fbo);
    if (s->fbo == 0u) {
        kpm_slot_free_gl(s);
        return false;
    }
    g_kpm.glBindFramebuffer(KPM_GL_FRAMEBUFFER, s->fbo);
    g_kpm.glFramebufferTexture2D(KPM_GL_FRAMEBUFFER, KPM_GL_COLOR_ATTACHMENT0, KPM_GL_TEXTURE_2D, s->tex, 0);

    if (g_kpm.glGenRenderbuffers && g_kpm.glBindRenderbuffer &&
        g_kpm.glRenderbufferStorage && g_kpm.glFramebufferRenderbuffer) {
        g_kpm.glGenRenderbuffers(1, &s->rbo);
        if (s->rbo != 0u) {
            g_kpm.glBindRenderbuffer(KPM_GL_RENDERBUFFER, s->rbo);
            g_kpm.glRenderbufferStorage(KPM_GL_RENDERBUFFER, KPM_GL_DEPTH24_STENCIL8, w, h);
            g_kpm.glFramebufferRenderbuffer(KPM_GL_FRAMEBUFFER, KPM_GL_DEPTH_STENCIL_ATTACH, KPM_GL_RENDERBUFFER, s->rbo);
        }
    }

    if (g_kpm.glCheckFramebufferStatus(KPM_GL_FRAMEBUFFER) != KPM_GL_FRAMEBUFFER_COMPLETE) {
        kpm_slot_free_gl(s);
        return false;
    }
    g_kpm.glViewport(0, 0, w, h);
    if (g_kpm.glClearColor && g_kpm.glClear) {
        g_kpm.glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
        g_kpm.glClear(KPM_GL_COLOR_BUFFER_BIT);
    }
    g_kpm.pm_set_window_size(s->pm, (size_t)w, (size_t)h);
    s->fbo_w = w;
    s->fbo_h = h;
    return true;
}

static void kpm_shutdown_locked(void) {
    for (uint32_t i = 0u; i < KPM_MAX_SLOTS; i++) {
        kpm_slot_destroy_locked(&g_kpm.slots[i]);
    }
    kpm_pm_unload_lib();
    kpm_gl_teardown();
    g_kpm.ready = false;
}

int32_t kometa_pm_bridge_probe(const KometaPmSliceU8Ro search_dir) {
    char dir[KPM_PATH_CAP];
    if (!kpm_copy_cstr(search_dir, dir, sizeof(dir))) {
        return 0;
    }

    kpm_lock();
    kpm_shutdown_locked();

    if (!kpm_pm_load_lib(dir)) {
        kpm_shutdown_locked();
        kpm_unlock();
        return 0;
    }
    if (!kpm_gl_init()) {
        kpm_shutdown_locked();
        kpm_unlock();
        return 0;
    }
    kpm_pm_handle probe_pm = g_kpm.pm_create();
    if (!probe_pm) {
        kpm_shutdown_locked();
        kpm_unlock();
        return 0;
    }
    g_kpm.pm_destroy(probe_pm);
    g_kpm.ready = true;
    kpm_unlock();
    return 1;
}

uint64_t kometa_pm_bridge_create(int32_t w, int32_t h) {
    if (w <= 0 || h <= 0 || w > KPM_MAX_DIM || h > KPM_MAX_DIM) {
        return 0u;
    }

    kpm_lock();
    if (!g_kpm.ready || !kpm_gl_make_current()) {
        kpm_unlock();
        return 0u;
    }

    uint32_t idx = KPM_MAX_SLOTS;
    for (uint32_t i = 0u; i < KPM_MAX_SLOTS; i++) {
        if (!g_kpm.slots[i].in_use) {
            idx = i;
            break;
        }
    }
    if (idx >= KPM_MAX_SLOTS) {
        kpm_unlock();
        return 0u;
    }

    kpm_pm_handle pm = g_kpm.pm_create();
    if (!pm) {
        kpm_unlock();
        return 0u;
    }

    KpmSlot *s = &g_kpm.slots[idx];
    memset(s, 0, sizeof(*s));
    g_kpm.next_gen += 1u;
    if (g_kpm.next_gen == 0u) {
        g_kpm.next_gen = 1u;
    }
    s->in_use = true;
    s->gen = g_kpm.next_gen;
    s->pm = pm;
    if (g_kpm.pm_set_preset_fail_cb) {
        g_kpm.pm_set_preset_fail_cb(pm, kpm_switch_failed_cb, s);
    }
    if (!kpm_slot_ensure_fbo(s, w, h)) {
        kpm_slot_destroy_locked(s);
        kpm_unlock();
        return 0u;
    }
    uint64_t handle = kpm_pack_handle(idx, s->gen);
    kpm_unlock();
    return handle;
}

void kometa_pm_bridge_destroy(uint64_t handle) {
    if (handle == 0u) {
        return;
    }
    kpm_lock();
    KpmSlot *s = kpm_lookup_slot(handle);
    if (s) {
        kpm_slot_destroy_locked(s);
    }
    kpm_unlock();
}

int32_t kometa_pm_bridge_load_preset(uint64_t handle, const KometaPmSliceU8Ro path) {
    char cpath[KPM_PATH_CAP];
    if (path.len <= 0 || !kpm_copy_cstr(path, cpath, sizeof(cpath))) {
        return 0;
    }
    FILE *fp = fopen(cpath, "rb");
    if (!fp) {
        return 0;
    }
    fclose(fp);

    kpm_lock();
    KpmSlot *s = kpm_lookup_slot(handle);
    if (!s || !kpm_gl_make_current()) {
        kpm_unlock();
        return 0;
    }
    s->switch_failed = 0;
    g_kpm.pm_load_preset_file(s->pm, cpath, false);
    int32_t ok = (s->switch_failed == 0) ? 1 : 0;
    kpm_unlock();
    return ok;
}

int32_t kometa_pm_bridge_feed_pcm_i16(uint64_t handle, const KometaPmSliceI16Ro interleaved_lr) {
    if (interleaved_lr.len < 0) {
        return 0;
    }
    kpm_lock();
    KpmSlot *s = kpm_lookup_slot(handle);
    if (!s) {
        kpm_unlock();
        return 0;
    }
    if (interleaved_lr.len < 2) {
        kpm_unlock();
        return 1;
    }
    if (!interleaved_lr.data) {
        kpm_unlock();
        return 0;
    }
    size_t frames = (size_t)(interleaved_lr.len / 2);
    unsigned int max_samp = g_kpm.pm_pcm_get_max_samples ? g_kpm.pm_pcm_get_max_samples() : 4096u;
    if (max_samp == 0u) {
        max_samp = 512u;
    }
    if (frames > (size_t)max_samp) {
        frames = (size_t)max_samp;
    }
    g_kpm.pm_pcm_add_int16(s->pm, interleaved_lr.data, (unsigned int)frames, KPM_PROJECTM_STEREO);
    kpm_unlock();
    return 1;
}

int32_t kometa_pm_bridge_render_rgba(uint64_t handle, int32_t w, int32_t h, KometaPmSliceU8Rw out_rgba) {
    if (w <= 0 || h <= 0 || w > KPM_MAX_DIM || h > KPM_MAX_DIM || !out_rgba.data) {
        return 0;
    }
    size_t row_bytes = (size_t)w * 4u;
    size_t total_bytes = row_bytes * (size_t)h;
    if (out_rgba.len < (int64_t)total_bytes) {
        return 0;
    }

    kpm_lock();
    KpmSlot *s = kpm_lookup_slot(handle);
    if (!s || !kpm_gl_make_current() || !kpm_slot_ensure_fbo(s, w, h)) {
        kpm_unlock();
        return 0;
    }
    if (s->scratch_cap < total_bytes) {
        uint8_t *next = (uint8_t *)realloc(s->scratch, total_bytes);
        if (!next) {
            kpm_unlock();
            return 0;
        }
        s->scratch = next;
        s->scratch_cap = total_bytes;
    }

    g_kpm.pm_opengl_render_frame_fbo(s->pm, s->fbo);
    g_kpm.glBindFramebuffer(KPM_GL_FRAMEBUFFER, s->fbo);
    g_kpm.glPixelStorei(KPM_GL_PACK_ALIGNMENT, 1);
    g_kpm.glReadPixels(0, 0, w, h, KPM_GL_RGBA, KPM_GL_UNSIGNED_BYTE, s->scratch);

    for (int32_t y = 0; y < h; y++) {
        const uint8_t *src_row = s->scratch + (size_t)(h - 1 - y) * row_bytes;
        uint8_t *dst_row = out_rgba.data + (size_t)y * row_bytes;
        memcpy(dst_row, src_row, row_bytes);
        for (int32_t x = 0; x < w; x++) {
            dst_row[(size_t)x * 4u + 3u] = 255u;
        }
    }
    kpm_unlock();
    return 1;
}

void kometa_pm_bridge_shutdown(void) {
    kpm_lock();
    kpm_shutdown_locked();
    kpm_unlock();
}

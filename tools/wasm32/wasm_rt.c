// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Freestanding WebAssembly linear-memory runtime shim for Goose DSP/codec modules.
#include "wasm_prelude.h"

#ifndef GS_WASM_RT_START
#error "Define -DGS_WASM_RT_START=gs_rt_start_<version>"
#endif

extern unsigned char __heap_base;
static size_t wasm_heap_top = 0;

static void *wasm_bump(size_t align, size_t size) {
    if (wasm_heap_top == 0) {
        wasm_heap_top = (size_t)(uintptr_t)&__heap_base;
    }
    size_t mask = align - 1;
    size_t p = (wasm_heap_top + mask) & ~mask;
    size_t bytes = size ? size : 1;
    size_t next = p + bytes;
    if (next < p) {
        __builtin_trap();
    }
    size_t cur_bytes = __builtin_wasm_memory_size(0) * 65536u;
    if (next > cur_bytes) {
        size_t need_pages = ((next - cur_bytes) + 65535u) / 65536u;
        if (__builtin_wasm_memory_grow(0, (int)need_pages) == -1) {
            return NULL;
        }
    }
    wasm_heap_top = next;
    return (void *)(uintptr_t)p;
}

void *aligned_alloc(size_t alignment, size_t size) {
    void *p = wasm_bump(alignment < 16 ? 16 : alignment, size);
    if (p && size) {
        memset(p, 0, size);
    }
    return p;
}

void free(void *ptr) {
    (void)ptr;
}

void *memcpy(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    for (size_t i = 0; i < n; i++) {
        d[i] = s[i];
    }
    return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    if (d < s) {
        for (size_t i = 0; i < n; i++) {
            d[i] = s[i];
        }
    } else if (d > s) {
        for (size_t i = n; i > 0; i--) {
            d[i - 1] = s[i - 1];
        }
    }
    return dst;
}

void *memset(void *dst, int c, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    for (size_t i = 0; i < n; i++) {
        d[i] = (uint8_t)c;
    }
    return dst;
}

int memcmp(const void *a, const void *b, size_t n) {
    const uint8_t *pa = (const uint8_t *)a;
    const uint8_t *pb = (const uint8_t *)b;
    for (size_t i = 0; i < n; i++) {
        if (pa[i] != pb[i]) {
            return pa[i] < pb[i] ? -1 : 1;
        }
    }
    return 0;
}

size_t strlen(const char *s) {
    size_t n = 0;
    while (s[n]) {
        n++;
    }
    return n;
}

double trunc(double x) {
    return __builtin_trunc(x);
}

double fmod(double x, double y) {
    if (y == 0.0) {
        return 0.0 / 0.0;
    }
    return x - __builtin_trunc(x / y) * y;
}

double fabs(double x) {
    return __builtin_fabs(x);
}

float fabsf(float x) {
    return __builtin_fabsf(x);
}

double floor(double x) {
    return __builtin_floor(x);
}

double ceil(double x) {
    return __builtin_ceil(x);
}

double sqrt(double x) {
    return __builtin_sqrt(x);
}

float sqrtf(float x) {
    return __builtin_sqrtf(x);
}

unsigned __int128 __multi3(unsigned __int128 a, unsigned __int128 b) {
    uint64_t al = (uint64_t)a;
    uint64_t ah = (uint64_t)(a >> 64);
    uint64_t bl = (uint64_t)b;
    uint64_t bh = (uint64_t)(b >> 64);
    uint64_t a0 = (uint32_t)al;
    uint64_t a1 = al >> 32;
    uint64_t b0 = (uint32_t)bl;
    uint64_t b1 = bl >> 32;
    uint64_t p00 = a0 * b0;
    uint64_t p01 = a0 * b1;
    uint64_t p10 = a1 * b0;
    uint64_t p11 = a1 * b1;
    uint64_t mid = (p00 >> 32) + (uint32_t)p01 + (uint32_t)p10;
    uint64_t lo = (p00 & 0xFFFFFFFFull) | (mid << 32);
    uint64_t hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32) + al * bh + ah * bl;
    return ((unsigned __int128)hi << 64) | lo;
}

unsigned __int128 __udivti3(unsigned __int128 n, unsigned __int128 d) {
    if (d == 0) {
        __builtin_trap();
    }
    uint64_t n_lo = (uint64_t)n;
    uint64_t n_hi = (uint64_t)(n >> 64);
    uint64_t d_lo = (uint64_t)d;
    uint64_t d_hi = (uint64_t)(d >> 64);
    uint64_t q_lo = 0;
    uint64_t q_hi = 0;
    uint64_t r_lo = 0;
    uint64_t r_hi = 0;
    for (int i = 127; i >= 0; i--) {
        r_hi = (r_hi << 1) | (r_lo >> 63);
        r_lo <<= 1;
        uint64_t bit = i >= 64 ? ((n_hi >> (i - 64)) & 1u) : ((n_lo >> i) & 1u);
        r_lo |= bit;
        if (r_hi > d_hi || (r_hi == d_hi && r_lo >= d_lo)) {
            uint64_t borrow = (r_lo < d_lo) ? 1u : 0u;
            r_lo -= d_lo;
            r_hi -= d_hi + borrow;
            if (i >= 64) {
                q_hi |= (1ull << (i - 64));
            } else {
                q_lo |= (1ull << i);
            }
        }
    }
    return ((unsigned __int128)q_hi << 64) | q_lo;
}

typedef struct gs_stack gs_stack;
static uint64_t g_stack_reserve = 65536;

void GS_WASM_RT_START(
    int argc, char **argv, uint64_t reserve, uint64_t gap, uint64_t budget, int64_t mr, int64_t wr
) {
    (void)argc;
    (void)argv;
    (void)gap;
    (void)budget;
    (void)mr;
    (void)wr;
    g_stack_reserve = reserve ? reserve : 65536;
}

void gs_raise_main_stack(void) {}
void gs_rt_stop(void) {}
void gs_release_regions(void) {}
void gs_out_bytes(const uint8_t *p, int64_t len) {
    (void)p;
    (void)len;
}

uint8_t *gs_reserve_region(gs_stack *stack) {
    (void)stack;
    return (uint8_t *)wasm_bump(64, (size_t)g_stack_reserve);
}

int64_t gs_fmt_i64(uint8_t *dst, int64_t v) {
    (void)dst;
    (void)v;
    return 0;
}
int64_t gs_fmt_u64(uint8_t *dst, uint64_t v) {
    (void)dst;
    (void)v;
    return 0;
}
int64_t gs_fmt_f64(uint8_t *dst, double v) {
    (void)dst;
    (void)v;
    return 0;
}
int64_t gs_fmt_f32(uint8_t *dst, float v) {
    (void)dst;
    (void)v;
    return 0;
}
int64_t gs_fmt_bool(uint8_t *dst, int64_t v) {
    (void)dst;
    (void)v;
    return 0;
}
int64_t gs_fmt_quoted(uint8_t *dst, const uint8_t *s, int64_t n) {
    (void)dst;
    (void)s;
    (void)n;
    return 0;
}
uint8_t gs_trim_memory(void) {
    return 0;
}

void gs_panic(const char *msg) {
    (void)msg;
    __builtin_trap();
}
void gs_abort(int err, const char *file, int line) {
    (void)err;
    (void)file;
    (void)line;
    __builtin_trap();
}
void gs_abort_msg(const uint8_t *msg, int64_t len, const char *file, int line) {
    (void)msg;
    (void)len;
    (void)file;
    (void)line;
    __builtin_trap();
}
void gs_exit(int64_t code) {
    (void)code;
    __builtin_trap();
}
void gs_stack_overflow(const void *at) {
    (void)at;
    __builtin_trap();
}
void gs_idxfail(int64_t i, int64_t n, const char *file, int line) {
    (void)i;
    (void)n;
    (void)file;
    (void)line;
    __builtin_trap();
}
void gs_divfail(const char *file, int line) {
    (void)file;
    (void)line;
    __builtin_trap();
}
void gs_divovf(const char *file, int line) {
    (void)file;
    (void)line;
    __builtin_trap();
}
void gs_ovf(int64_t a, const char *op, int64_t b, const char *t, const char *f, int l) {
    (void)a;
    (void)op;
    (void)b;
    (void)t;
    (void)f;
    (void)l;
    __builtin_trap();
}
void gs_ovf_neg(int64_t a, const char *t, const char *f, int l) {
    (void)a;
    (void)t;
    (void)f;
    (void)l;
    __builtin_trap();
}
void gs_asfail_i(const char *w, int64_t v, const char *t, const char *f, int l) {
    (void)w;
    (void)v;
    (void)t;
    (void)f;
    (void)l;
    __builtin_trap();
}
void gs_asfail_u(const char *w, uint64_t v, const char *t, const char *f, int l) {
    (void)w;
    (void)v;
    (void)t;
    (void)f;
    (void)l;
    __builtin_trap();
}
void gs_asfail_f(const char *w, double d, int f32, const char *t, const char *f, int l) {
    (void)w;
    (void)d;
    (void)f32;
    (void)t;
    (void)f;
    (void)l;
    __builtin_trap();
}

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Minimal freestanding C99/Wasm32 header prelude for Goose `-DGS_EMBEDDED_JIT`.
#ifndef KOMETA_WASM_PRELUDE_H
#define KOMETA_WASM_PRELUDE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifndef INFINITY
#define INFINITY (__builtin_inff())
#endif
#ifndef NAN
#define NAN (__builtin_nanf(""))
#endif

void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
void *memset(void *dst, int c, size_t n);
int memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
double fabs(double x);
float fabsf(float x);
double floor(double x);
double ceil(double x);
double trunc(double x);
double fmod(double x, double y);
double sqrt(double x);
float sqrtf(float x);
void *aligned_alloc(size_t alignment, size_t size);
void free(void *ptr);

#endif

// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// ipc/shim/proc_bridge.c - C11 PID, canonical path, private write, CSPRNG, and supervised process bridge.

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

#include <errno.h>
#include <limits.h>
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
#ifndef MB_ERR_INVALID_CHARS
#define MB_ERR_INVALID_CHARS 0x00000008
#endif
#ifndef WC_ERR_INVALID_CHARS
#define WC_ERR_INVALID_CHARS 0x00000080
#endif
#if defined(_MSC_VER) && !defined(__clang__)
#define k_atomic_inc_u32(p) ((uint32_t)_InterlockedIncrement((volatile LONG *)(p)))
#else
#define k_atomic_inc_u32(p) __atomic_add_fetch((p), 1u, __ATOMIC_RELAXED)
#endif
#else
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/prctl.h>
#endif
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#endif

typedef struct {
    const uint8_t *data;
    int64_t        len;
} KometaIpcRo;

typedef struct {
    uint8_t *data;
    int64_t  len;
} KometaIpcMut;

_Static_assert(sizeof(KometaIpcRo) == 16, "KometaIpcRo must match Goose slice ABI");
_Static_assert(sizeof(KometaIpcMut) == 16, "KometaIpcMut must match Goose mut slice ABI");

// Defense(embedded-nul): rejects Goose slices containing NUL bytes or exceeding cap before C calls.
// Cost: embedded NUL truncates paths and command arguments passed to OS syscalls.
static int k_ipc_cstr(KometaIpcRo s, char *dst, size_t cap) {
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

uint64_t kometa_proc_pid(void) {
#ifdef _WIN32
    return (uint64_t)GetCurrentProcessId();
#else
    return (uint64_t)getpid();
#endif
}

int32_t kometa_proc_is_alive(uint64_t pid) {
    if (pid == 0) {
        return 0;
    }
#ifdef _WIN32
    if (pid > 0xFFFFFFFFULL) {
        return 0;
    }
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)pid);
    if (h == NULL) {
        return GetLastError() == ERROR_ACCESS_DENIED ? 1 : 0;
    }
    DWORD code = 0;
    BOOL ok = GetExitCodeProcess(h, &code);
    CloseHandle(h);
    return (ok && code == STILL_ACTIVE) ? 1 : 0;
#else
    if (pid > 0x7FFFFFFFULL) {
        return 0;
    }
    if (kill((pid_t)pid, 0) == 0) {
        return 1;
    }
    return errno == EPERM ? 1 : 0;
#endif
}

#ifdef _WIN32
static int k_append_utf8_quoted(wchar_t *buf, size_t cap, size_t *pos, const char *utf8) {
    if (!buf || !pos || !utf8 || *pos >= cap) {
        return 0;
    }
    int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    if (wlen <= 0) {
        return 0;
    }
    // Defense(bounds-escape): checks remaining UTF-16 space before appending separators, quotes, or escapes,
    // restores NUL at *pos, and frees tmp on every exit path.
    // Cost: long argv strings overflow cmdline or leak the temporary conversion buffer on early exit.
    size_t out_pos = *pos;
    if (out_pos > 0) {
        if (cap - out_pos < 2) {
            return 0;
        }
        buf[out_pos++] = L' ';
    }
    if (cap - out_pos < 3) {
        return 0;
    }
    buf[out_pos++] = L'"';
    wchar_t *tmp = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
    if (!tmp) {
        buf[*pos] = L'\0';
        return 0;
    }
    if (MultiByteToWideChar(CP_UTF8, 0, utf8, -1, tmp, wlen) <= 0) {
        free(tmp);
        buf[*pos] = L'\0';
        return 0;
    }
    for (int i = 0; i < wlen - 1;) {
        if (tmp[i] == L'\\') {
            size_t slashes = 0;
            while (i < wlen - 1 && tmp[i] == L'\\') {
                slashes++;
                i++;
            }
            size_t emit = slashes;
            if (i == wlen - 1 || tmp[i] == L'"') {
                if (slashes > (SIZE_MAX / 2)) {
                    free(tmp);
                    buf[*pos] = L'\0';
                    return 0;
                }
                emit = slashes * 2;
            }
            if (emit > cap - out_pos || cap - out_pos - emit < 2) {
                free(tmp);
                buf[*pos] = L'\0';
                return 0;
            }
            for (size_t k = 0; k < emit; k++) {
                buf[out_pos++] = L'\\';
            }
            if (i < wlen - 1 && tmp[i] == L'"') {
                if (cap - out_pos < 4) {
                    free(tmp);
                    buf[*pos] = L'\0';
                    return 0;
                }
                buf[out_pos++] = L'\\';
                buf[out_pos++] = L'"';
                i++;
            }
        } else if (tmp[i] == L'"') {
            if (cap - out_pos < 4) {
                free(tmp);
                buf[*pos] = L'\0';
                return 0;
            }
            buf[out_pos++] = L'\\';
            buf[out_pos++] = L'"';
            i++;
        } else {
            if (cap - out_pos < 3) {
                free(tmp);
                buf[*pos] = L'\0';
                return 0;
            }
            buf[out_pos++] = tmp[i];
            i++;
        }
    }
    free(tmp);
    if (cap - out_pos < 2) {
        buf[*pos] = L'\0';
        return 0;
    }
    buf[out_pos++] = L'"';
    buf[out_pos] = L'\0';
    *pos = out_pos;
    return 1;
}
#endif

int32_t kometa_proc_spawn_detached(KometaIpcRo exe, KometaIpcRo arg0, KometaIpcRo arg1) {
    char c_exe[1024];
    char c_a0[1024];
    char c_a1[1024];
    if (!k_ipc_cstr(exe, c_exe, sizeof(c_exe)) || c_exe[0] == '\0') {
        return 0;
    }
    if (!k_ipc_cstr(arg0, c_a0, sizeof(c_a0)) || !k_ipc_cstr(arg1, c_a1, sizeof(c_a1))) {
        return 0;
    }

#ifdef _WIN32
    wchar_t cmdline[4096];
    size_t pos = 0;
    cmdline[0] = L'\0';
    if (!k_append_utf8_quoted(cmdline, 4096, &pos, c_exe)) {
        return 0;
    }
    if (c_a0[0] != '\0' && !k_append_utf8_quoted(cmdline, 4096, &pos, c_a0)) {
        return 0;
    }
    if (c_a1[0] != '\0' && !k_append_utf8_quoted(cmdline, 4096, &pos, c_a1)) {
        return 0;
    }
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = sizeof(si);
    BOOL ok = CreateProcessW(
        NULL,
        cmdline,
        NULL,
        NULL,
        FALSE,
        DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW,
        NULL,
        NULL,
        &si,
        &pi);
    if (!ok) {
        return 0;
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return 1;
#else
    pid_t pid = fork();
    if (pid < 0) {
        return 0;
    }
    if (pid == 0) {
        (void)setsid();
        int null_fd = open("/dev/null", O_RDWR);
        if (null_fd >= 0) {
            (void)dup2(null_fd, STDIN_FILENO);
            (void)dup2(null_fd, STDOUT_FILENO);
            (void)dup2(null_fd, STDERR_FILENO);
            if (null_fd > 2) {
                close(null_fd);
            }
        }
        char *argv[4];
        int argc = 0;
        argv[argc++] = c_exe;
        if (c_a0[0] != '\0') {
            argv[argc++] = c_a0;
        }
        if (c_a1[0] != '\0') {
            argv[argc++] = c_a1;
        }
        argv[argc] = NULL;
        execvp(c_exe, argv);
        _exit(127);
    }
    return 1;
#endif
}

int64_t kometa_proc_cwd(KometaIpcMut dst) {
    if (!dst.data || dst.len <= 1) {
        return -1;
    }
#ifdef _WIN32
    wchar_t wbuf[4096];
    DWORD wn = GetCurrentDirectoryW(4096, wbuf);
    if (wn == 0 || wn >= 4096) {
        return -1;
    }
    int utf8_len = WideCharToMultiByte(
        CP_UTF8, WC_ERR_INVALID_CHARS, wbuf, (int)wn, (char *)dst.data, (int)(dst.len - 1), NULL, NULL);
    if (utf8_len <= 0 || (int64_t)utf8_len >= dst.len) {
        return -1;
    }
    dst.data[utf8_len] = '\0';
    for (int i = 0; i < utf8_len; i++) {
        if (dst.data[i] == '\\') {
            dst.data[i] = '/';
        }
    }
    return (int64_t)utf8_len;
#else
    if (!getcwd((char *)dst.data, (size_t)dst.len)) {
        return -1;
    }
    return (int64_t)strlen((const char *)dst.data);
#endif
}

int32_t kometa_proc_boost_audio_priority(void) {
#ifdef _WIN32
    int ok = SetPriorityClass(GetCurrentProcess(), ABOVE_NORMAL_PRIORITY_CLASS) ? 1 : 0;
    (void)SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
    return ok;
#else
    return 1;
#endif
}

#ifdef _WIN32
// Parses Windows UTF-16 GetCommandLineW() following Microsoft argv rules.
// If `out_buf` is NULL, only returns character count or counts total args when `target_idx < 0`.
static int64_t k_win_parse_cmdline(int64_t target_idx, wchar_t *out_buf, size_t out_cap, size_t *out_wlen) {
    const wchar_t *p = GetCommandLineW();
    if (!p) {
        return -1;
    }
    int64_t argc = 0;
    while (*p == L' ' || *p == L'\t') {
        p++;
    }
    while (*p != L'\0') {
        size_t wlen = 0;
        int capturing = (argc == target_idx && out_buf != NULL);
        if (argc == 0) {
            int in_q = 0;
            while (*p != L'\0' && (in_q || (*p != L' ' && *p != L'\t'))) {
                if (*p == L'"') {
                    in_q = !in_q;
                } else {
                    if (capturing && wlen + 1 < out_cap) {
                        out_buf[wlen] = *p;
                    }
                    wlen++;
                }
                p++;
            }
        } else {
            int in_q = 0;
            while (*p != L'\0') {
                if (!in_q && (*p == L' ' || *p == L'\t')) {
                    break;
                }
                if (*p == L'\\') {
                    size_t slashes = 0;
                    while (*p == L'\\') {
                        slashes++;
                        p++;
                    }
                    if (*p == L'"') {
                        size_t emit = slashes / 2;
                        for (size_t k = 0; k < emit; k++) {
                            if (capturing && wlen + 1 < out_cap) {
                                out_buf[wlen] = L'\\';
                            }
                            wlen++;
                        }
                        if ((slashes & 1u) != 0) {
                            if (capturing && wlen + 1 < out_cap) {
                                out_buf[wlen] = L'"';
                            }
                            wlen++;
                            p++;
                        } else {
                            if (in_q && p[1] == L'"') {
                                if (capturing && wlen + 1 < out_cap) {
                                    out_buf[wlen] = L'"';
                                }
                                wlen++;
                                p += 2;
                            } else {
                                in_q = !in_q;
                                p++;
                            }
                        }
                    } else {
                        for (size_t k = 0; k < slashes; k++) {
                            if (capturing && wlen + 1 < out_cap) {
                                out_buf[wlen] = L'\\';
                            }
                            wlen++;
                        }
                    }
                } else if (*p == L'"') {
                    if (in_q && p[1] == L'"') {
                        if (capturing && wlen + 1 < out_cap) {
                            out_buf[wlen] = L'"';
                        }
                        wlen++;
                        p += 2;
                    } else {
                        in_q = !in_q;
                        p++;
                    }
                } else {
                    if (capturing && wlen + 1 < out_cap) {
                        out_buf[wlen] = *p;
                    }
                    wlen++;
                    p++;
                }
            }
        }
        if (argc == target_idx) {
            if (capturing && out_cap > 0) {
                size_t term = wlen < out_cap ? wlen : (out_cap - 1);
                out_buf[term] = L'\0';
            }
            if (out_wlen) {
                *out_wlen = wlen;
            }
            return (int64_t)wlen;
        }
        argc++;
        while (*p == L' ' || *p == L'\t') {
            p++;
        }
    }
    return target_idx < 0 ? argc : -1;
}
#endif

int64_t kometa_proc_win_arg_count(void) {
#ifdef _WIN32
    return k_win_parse_cmdline(-1, NULL, 0, NULL);
#else
    return -1;
#endif
}

int64_t kometa_proc_win_arg(int64_t idx, KometaIpcMut dst) {
#ifdef _WIN32
    if (idx < 0 || !dst.data || dst.len <= 0) {
        return -1;
    }
    wchar_t wstack[4096];
    size_t wlen = 0;
    if (k_win_parse_cmdline(idx, wstack, 4096, &wlen) < 0) {
        return -1;
    }
    if (wlen == 0) {
        return 0;
    }
    const wchar_t *wsrc = wstack;
    wchar_t *wheap = NULL;
    if (wlen >= 4096) {
        wheap = (wchar_t *)malloc((wlen + 1) * sizeof(wchar_t));
        if (!wheap) {
            return -1;
        }
        if (k_win_parse_cmdline(idx, wheap, wlen + 1, &wlen) < 0) {
            free(wheap);
            return -1;
        }
        wsrc = wheap;
    }
    int n = WideCharToMultiByte(
        CP_UTF8, WC_ERR_INVALID_CHARS, wsrc, (int)wlen, (char *)dst.data, (int)dst.len, NULL, NULL);
    if (wheap) {
        free(wheap);
    }
    return n > 0 ? (int64_t)n : -1;
#else
    (void)idx;
    (void)dst;
    return -1;
#endif
}

typedef struct {
    uint64_t file_size;
#ifdef _WIN32
    HANDLE         file_handle;
    HANDLE         mapping_handle;
    const uint8_t *base;
    int            is_mapped;
#else
    int            file_fd;
#endif
} KometaIpcFile;

int32_t kometa_ipc_file_open(KometaIpcRo path, uint64_t *out_handle, uint64_t *out_size) {
    if (!out_handle || !out_size || !path.data || path.len <= 0 || path.len >= 4096) {
        return -1;
    }
    if (memchr(path.data, 0, (size_t)path.len) != NULL) {
        return -1;
    }

    KometaIpcFile *mf = (KometaIpcFile *)calloc(1, sizeof(KometaIpcFile));
    if (!mf) {
        return -2;
    }

#ifdef _WIN32
    wchar_t wpath[4096];
    int wn = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)path.data, (int)path.len, wpath, 4095);
    if (wn <= 0) {
        free(mf);
        return -1;
    }
    wpath[wn] = L'\0';

    HANDLE hFile = CreateFileW(
        wpath,
        GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL);
    if (hFile == INVALID_HANDLE_VALUE) {
        free(mf);
        return -3;
    }

    LARGE_INTEGER liSize;
    if (GetFileType(hFile) != FILE_TYPE_DISK || !GetFileSizeEx(hFile, &liSize) || liSize.QuadPart < 0) {
        CloseHandle(hFile);
        free(mf);
        return -4;
    }

    mf->file_size = (uint64_t)liSize.QuadPart;
    mf->file_handle = hFile;
    if (mf->file_size > 0) {
        HANDLE hMap = CreateFileMappingW(hFile, NULL, PAGE_READONLY, 0, 0, NULL);
        if (hMap) {
            LPVOID base = MapViewOfFile(hMap, FILE_MAP_READ, 0, 0, 0);
            if (base) {
                mf->mapping_handle = hMap;
                mf->base = (const uint8_t *)base;
                mf->is_mapped = 1;
            } else {
                CloseHandle(hMap);
            }
        }
    }
#else
    char path_buf[4096];
    memcpy(path_buf, path.data, (size_t)path.len);
    path_buf[path.len] = '\0';

    int open_flags = O_RDONLY;
#ifdef O_CLOEXEC
    open_flags |= O_CLOEXEC;
#endif
    int fd = open(path_buf, open_flags);
    if (fd < 0) {
        free(mf);
        return -3;
    }

    struct stat st;
    if (fstat(fd, &st) < 0 || !S_ISREG(st.st_mode) || st.st_size < 0 || (uint64_t)st.st_size > (uint64_t)SIZE_MAX) {
        close(fd);
        free(mf);
        return -4;
    }

    mf->file_size = (uint64_t)st.st_size;
    mf->file_fd = fd;
#endif

    *out_handle = (uint64_t)(uintptr_t)mf;
    *out_size = mf->file_size;
    return 0;
}

int64_t kometa_ipc_file_read(uint64_t handle, uint64_t offset, KometaIpcMut dst) {
    if (handle == 0 || !dst.data || dst.len <= 0) {
        return 0;
    }
    KometaIpcFile *mf = (KometaIpcFile *)(uintptr_t)handle;
    if (!mf) {
        return -1;
    }
    if (offset >= mf->file_size) {
        return 0;
    }
    uint64_t avail = mf->file_size - offset;
    uint64_t to_read = ((uint64_t)dst.len < avail) ? (uint64_t)dst.len : avail;
    if (to_read == 0) {
        return 0;
    }

#ifdef _WIN32
    if (mf->is_mapped && mf->base) {
        memcpy(dst.data, mf->base + offset, (size_t)to_read);
        return (int64_t)to_read;
    }
    if (mf->file_handle == INVALID_HANDLE_VALUE) {
        return -1;
    }
    size_t done = 0;
    while (done < (size_t)to_read) {
        uint64_t cur_off = offset + (uint64_t)done;
        uint64_t rem = to_read - (uint64_t)done;
        DWORD want = rem > 0x40000000ULL ? (DWORD)0x40000000U : (DWORD)rem;
        OVERLAPPED ov;
        memset(&ov, 0, sizeof(ov));
        ov.Offset = (DWORD)(cur_off & 0xFFFFFFFFULL);
        ov.OffsetHigh = (DWORD)(cur_off >> 32);
        DWORD got = 0;
        if (!ReadFile(mf->file_handle, dst.data + done, want, &got, &ov)) {
            if (GetLastError() == ERROR_HANDLE_EOF) {
                break;
            }
            return done > 0 ? (int64_t)done : -1;
        }
        if (got == 0) {
            break;
        }
        done += (size_t)got;
    }
    return (int64_t)done;
#else
    if (mf->file_fd < 0) {
        return -1;
    }
    if (to_read > (uint64_t)SSIZE_MAX) {
        to_read = (uint64_t)SSIZE_MAX;
    }
    size_t done = 0;
    while (done < (size_t)to_read) {
        ssize_t n = pread(mf->file_fd, dst.data + done, (size_t)to_read - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return done > 0 ? (int64_t)done : -1;
        }
        if (n == 0) {
            break;
        }
        done += (size_t)n;
    }
    return (int64_t)done;
#endif
}

void kometa_ipc_file_close(uint64_t handle) {
    if (handle == 0) {
        return;
    }
    KometaIpcFile *mf = (KometaIpcFile *)(uintptr_t)handle;
#ifdef _WIN32
    if (mf->base) {
        UnmapViewOfFile(mf->base);
    }
    if (mf->mapping_handle) {
        CloseHandle(mf->mapping_handle);
    }
    if (mf->file_handle && mf->file_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(mf->file_handle);
    }
#else
    if (mf->file_fd >= 0) {
        close(mf->file_fd);
    }
#endif
    free(mf);
}

#ifdef _WIN32
static int k_ipc_load_sym(void *lib, void *fn_out, const char *name) {
    FARPROC raw = GetProcAddress((HMODULE)lib, name);
    if (!raw) {
        return 0;
    }
    _Static_assert(sizeof(FARPROC) == sizeof(void *), "FARPROC size mismatch");
    memcpy(fn_out, &raw, sizeof(raw));
    return 1;
}
#endif

int32_t kometa_proc_platform(void) {
#ifdef _WIN32
    return 0;
#elif defined(__APPLE__)
    return 2;
#else
    return 1;
#endif
}

#ifdef _WIN32
static void k_normalize_slashes(uint8_t *buf, int len) {
    for (int i = 0; i < len; i++) {
        if (buf[i] == '\\') {
            buf[i] = '/';
        }
    }
}

static int k_utf8_to_wide(const char *s, int len, wchar_t **out_w, int *out_wlen) {
    if (!s || len < 0) {
        return 0;
    }
    if (len == 0) {
        wchar_t *w = (wchar_t *)malloc(sizeof(wchar_t));
        if (!w) {
            return 0;
        }
        w[0] = L'\0';
        *out_w = w;
        *out_wlen = 0;
        return 1;
    }
    if (memchr(s, 0, (size_t)len) != NULL) {
        return 0;
    }
    int need = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, len, NULL, 0);
    if (need <= 0) {
        return 0;
    }
    wchar_t *w = (wchar_t *)malloc((size_t)(need + 1) * sizeof(wchar_t));
    if (!w) {
        return 0;
    }
    int wrote = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, len, w, need);
    if (wrote <= 0) {
        free(w);
        return 0;
    }
    w[wrote] = L'\0';
    *out_w = w;
    *out_wlen = wrote;
    return 1;
}
#endif

int64_t kometa_proc_exe_dir(KometaIpcMut dst) {
    if (!dst.data || dst.len <= 1) {
        return -1;
    }
#ifdef _WIN32
    DWORD cap = 4096;
    wchar_t *wbuf = NULL;
    DWORD wn = 0;
    for (;;) {
        wbuf = (wchar_t *)malloc((size_t)cap * sizeof(wchar_t));
        if (!wbuf) {
            return -1;
        }
        wn = GetModuleFileNameW(NULL, wbuf, cap);
        if (wn == 0) {
            free(wbuf);
            return -1;
        }
        if (wn < cap) {
            break;
        }
        free(wbuf);
        if (cap >= 32768) {
            return -1;
        }
        cap *= 2u;
    }
    int last_sep = -1;
    for (DWORD i = 0; i < wn; i++) {
        if (wbuf[i] == L'\\' || wbuf[i] == L'/') {
            last_sep = (int)i;
        }
    }
    if (last_sep < 0) {
        free(wbuf);
        return -1;
    }
    int dir_wlen = (last_sep == 2 && wbuf[1] == L':') ? (last_sep + 1) : last_sep;
    if (dir_wlen == 0) {
        dir_wlen = 1;
    }
    int u8len = WideCharToMultiByte(
        CP_UTF8, WC_ERR_INVALID_CHARS, wbuf, dir_wlen, (char *)dst.data, (int)(dst.len - 1), NULL, NULL);
    free(wbuf);
    if (u8len <= 0 || (int64_t)u8len >= dst.len) {
        return -1;
    }
    dst.data[u8len] = '\0';
    k_normalize_slashes(dst.data, u8len);
    return (int64_t)u8len;
#elif defined(__APPLE__)
    char raw[4096];
    uint32_t sz = (uint32_t)sizeof(raw);
    char *heap_raw = NULL;
    const char *src = raw;
    if (_NSGetExecutablePath(raw, &sz) != 0) {
        if (sz == 0 || sz > 65536u) {
            return -1;
        }
        heap_raw = (char *)malloc(sz);
        if (!heap_raw || _NSGetExecutablePath(heap_raw, &sz) != 0) {
            free(heap_raw);
            return -1;
        }
        src = heap_raw;
    }
    char resolved[PATH_MAX];
    const char *p = realpath(src, resolved) ? resolved : src;
    size_t plen = strlen(p);
    const char *slash = NULL;
    for (size_t i = 0; i < plen; i++) {
        if (p[i] == '/') {
            slash = p + i;
        }
    }
    if (!slash) {
        free(heap_raw);
        return -1;
    }
    size_t dlen = (slash == p) ? 1u : (size_t)(slash - p);
    if ((int64_t)dlen >= dst.len) {
        free(heap_raw);
        return -1;
    }
    memcpy(dst.data, p, dlen);
    dst.data[dlen] = '\0';
    free(heap_raw);
    return (int64_t)dlen;
#else
    char link_buf[4096];
    ssize_t rn = readlink("/proc/self/exe", link_buf, sizeof(link_buf) - 1);
    if (rn <= 0 || (size_t)rn >= sizeof(link_buf) - 1) {
        return -1;
    }
    link_buf[rn] = '\0';
    char resolved[PATH_MAX];
    const char *p = realpath(link_buf, resolved) ? resolved : link_buf;
    size_t plen = strlen(p);
    const char *slash = NULL;
    for (size_t i = 0; i < plen; i++) {
        if (p[i] == '/') {
            slash = p + i;
        }
    }
    if (!slash) {
        return -1;
    }
    size_t dlen = (slash == p) ? 1u : (size_t)(slash - p);
    if ((int64_t)dlen >= dst.len) {
        return -1;
    }
    memcpy(dst.data, p, dlen);
    dst.data[dlen] = '\0';
    return (int64_t)dlen;
#endif
}

int64_t kometa_ipc_canonical_path(KometaIpcRo path, KometaIpcMut dst, int32_t *out_kind) {
    if (out_kind) {
        *out_kind = 0;
    }
    if (!path.data || path.len <= 0 || path.len >= 4096 || !dst.data || dst.len <= 1) {
        return -1;
    }
    if (memchr(path.data, 0, (size_t)path.len) != NULL) {
        return -1;
    }
#ifdef _WIN32
    wchar_t *wpath = NULL;
    int wlen = 0;
    if (!k_utf8_to_wide((const char *)path.data, (int)path.len, &wpath, &wlen)) {
        return -1;
    }
    HANDLE h = CreateFileW(
        wpath,
        0,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        NULL);
    free(wpath);
    if (h == INVALID_HANDLE_VALUE) {
        return -1;
    }
    BY_HANDLE_FILE_INFORMATION bhfi;
    memset(&bhfi, 0, sizeof(bhfi));
    if (!GetFileInformationByHandle(h, &bhfi)) {
        CloseHandle(h);
        return -1;
    }
    int32_t kind = 3;
    if ((bhfi.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        kind = 2;
    } else if (GetFileType(h) == FILE_TYPE_DISK && (bhfi.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0) {
        kind = 1;
    }
    wchar_t wcanon[4096];
    DWORD fn = GetFinalPathNameByHandleW(h, wcanon, 4096, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    CloseHandle(h);
    if (fn == 0 || fn >= 4096) {
        return -1;
    }
    const wchar_t *start = wcanon;
    int clen = (int)fn;
    if (clen >= 7 && start[0] == L'\\' && start[1] == L'\\' && start[2] == L'?' && start[3] == L'\\' &&
        start[5] == L':' && start[6] == L'\\') {
        start += 4;
        clen -= 4;
    }
    while (clen > 3 && (start[clen - 1] == L'\\' || start[clen - 1] == L'/')) {
        clen--;
    }
    int u8len = WideCharToMultiByte(
        CP_UTF8, WC_ERR_INVALID_CHARS, start, clen, (char *)dst.data, (int)(dst.len - 1), NULL, NULL);
    if (u8len <= 0 || (int64_t)u8len >= dst.len) {
        return -1;
    }
    dst.data[u8len] = '\0';
    k_normalize_slashes(dst.data, u8len);
    if (out_kind) {
        *out_kind = kind;
    }
    return (int64_t)u8len;
#else
    char cpath[4096];
    memcpy(cpath, path.data, (size_t)path.len);
    cpath[path.len] = '\0';
    char resolved[PATH_MAX];
    if (!realpath(cpath, resolved)) {
        return -1;
    }
    struct stat st;
    if (stat(resolved, &st) != 0) {
        return -1;
    }
    size_t rlen = strlen(resolved);
    if (rlen == 0 || (int64_t)rlen >= dst.len) {
        return -1;
    }
    memcpy(dst.data, resolved, rlen);
    dst.data[rlen] = '\0';
    if (out_kind) {
        if (S_ISREG(st.st_mode)) {
            *out_kind = 1;
        } else if (S_ISDIR(st.st_mode)) {
            *out_kind = 2;
        } else {
            *out_kind = 3;
        }
    }
    return (int64_t)rlen;
#endif
}

int32_t kometa_ipc_random_bytes(KometaIpcMut dst) {
    if (!dst.data || dst.len <= 0 || dst.len > 65536) {
        return 0;
    }
#ifdef _WIN32
    typedef LONG(WINAPI * KometaBCryptGenRandomFn)(void *, uint8_t *, ULONG, ULONG);
    HMODULE hBcrypt = LoadLibraryW(L"bcrypt.dll");
    if (!hBcrypt) {
        return 0;
    }
    KometaBCryptGenRandomFn pBCryptGenRandom = NULL;
    if (!k_ipc_load_sym(hBcrypt, &pBCryptGenRandom, "BCryptGenRandom") || !pBCryptGenRandom) {
        FreeLibrary(hBcrypt);
        return 0;
    }
    LONG st = pBCryptGenRandom(NULL, dst.data, (ULONG)dst.len, 0x00000002u);
    FreeLibrary(hBcrypt);
    return st == 0 ? 1 : 0;
#else
    int flags = O_RDONLY;
#ifdef O_CLOEXEC
    flags |= O_CLOEXEC;
#endif
    int fd = open("/dev/urandom", flags);
    if (fd < 0) {
        return 0;
    }
    size_t done = 0;
    while (done < (size_t)dst.len) {
        ssize_t n = read(fd, dst.data + done, (size_t)dst.len - done);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return 0;
        }
        if (n == 0) {
            close(fd);
            return 0;
        }
        done += (size_t)n;
    }
    close(fd);
    return 1;
#endif
}

static volatile uint32_t k_priv_tmp_seq = 0;

#ifdef _WIN32
static wchar_t *k_wappend_u32(wchar_t *p, uint32_t v) {
    wchar_t tmp[16];
    int n = 0;
    if (v == 0) {
        tmp[n++] = L'0';
    } else {
        while (v > 0 && n < 16) {
            tmp[n++] = (wchar_t)(L'0' + (v % 10u));
            v /= 10u;
        }
    }
    while (n > 0) {
        *p++ = tmp[--n];
    }
    *p = L'\0';
    return p;
}
#endif

int32_t kometa_ipc_write_file_private(KometaIpcRo path, KometaIpcRo data) {
    if (!path.data || path.len <= 0 || path.len >= 3800 || data.len < 0) {
        return 0;
    }
    if (data.len > 0 && !data.data) {
        return 0;
    }
    if (memchr(path.data, 0, (size_t)path.len) != NULL) {
        return 0;
    }

#ifdef _WIN32
    typedef BOOL(WINAPI * K_OpenProcessTokenFn)(HANDLE, DWORD, PHANDLE);
    typedef BOOL(WINAPI * K_GetTokenInformationFn)(HANDLE, TOKEN_INFORMATION_CLASS, LPVOID, DWORD, PDWORD);
    typedef DWORD(WINAPI * K_GetLengthSidFn)(PSID);
    typedef BOOL(WINAPI * K_InitSdFn)(PSECURITY_DESCRIPTOR, DWORD);
    typedef BOOL(WINAPI * K_InitAclFn)(PACL, DWORD, DWORD);
    typedef BOOL(WINAPI * K_AddAceFn)(PACL, DWORD, DWORD, PSID);
    typedef BOOL(WINAPI * K_SetSdDaclFn)(PSECURITY_DESCRIPTOR, BOOL, PACL, BOOL);
    typedef BOOL(WINAPI * K_SetSdCtrlFn)(PSECURITY_DESCRIPTOR, SECURITY_DESCRIPTOR_CONTROL, SECURITY_DESCRIPTOR_CONTROL);

    HMODULE hAdv = LoadLibraryW(L"advapi32.dll");
    if (!hAdv) {
        return 0;
    }
    K_OpenProcessTokenFn pOpenProcessToken = NULL;
    K_GetTokenInformationFn pGetTokenInfo = NULL;
    K_GetLengthSidFn pGetLengthSid = NULL;
    K_InitSdFn pInitSd = NULL;
    K_InitAclFn pInitAcl = NULL;
    K_AddAceFn pAddAce = NULL;
    K_SetSdDaclFn pSetSdDacl = NULL;
    K_SetSdCtrlFn pSetSdCtrl = NULL;
    if (!k_ipc_load_sym(hAdv, &pOpenProcessToken, "OpenProcessToken") ||
        !k_ipc_load_sym(hAdv, &pGetTokenInfo, "GetTokenInformation") ||
        !k_ipc_load_sym(hAdv, &pGetLengthSid, "GetLengthSid") ||
        !k_ipc_load_sym(hAdv, &pInitSd, "InitializeSecurityDescriptor") ||
        !k_ipc_load_sym(hAdv, &pInitAcl, "InitializeAcl") ||
        !k_ipc_load_sym(hAdv, &pAddAce, "AddAccessAllowedAce") ||
        !k_ipc_load_sym(hAdv, &pSetSdDacl, "SetSecurityDescriptorDacl") ||
        !k_ipc_load_sym(hAdv, &pSetSdCtrl, "SetSecurityDescriptorControl")) {
        FreeLibrary(hAdv);
        return 0;
    }

    HANDLE hToken = NULL;
    if (!pOpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &hToken)) {
        FreeLibrary(hAdv);
        return 0;
    }
    DWORD tu_len = 0;
    (void)pGetTokenInfo(hToken, TokenUser, NULL, 0, &tu_len);
    if (tu_len == 0 || tu_len > 65536u) {
        CloseHandle(hToken);
        FreeLibrary(hAdv);
        return 0;
    }
    TOKEN_USER *tu = (TOKEN_USER *)malloc(tu_len);
    if (!tu || !pGetTokenInfo(hToken, TokenUser, tu, tu_len, &tu_len)) {
        free(tu);
        CloseHandle(hToken);
        FreeLibrary(hAdv);
        return 0;
    }
    CloseHandle(hToken);

    DWORD sid_len = pGetLengthSid(tu->User.Sid);
    DWORD acl_size = (DWORD)(sizeof(ACL) + sizeof(ACCESS_ALLOWED_ACE) - sizeof(DWORD)) + sid_len;
    PACL pAcl = (PACL)malloc(acl_size);
    SECURITY_DESCRIPTOR sd;
    int sd_ok = (pAcl != NULL) && pInitSd(&sd, SECURITY_DESCRIPTOR_REVISION) &&
                pInitAcl(pAcl, acl_size, ACL_REVISION) &&
                pAddAce(pAcl, ACL_REVISION, FILE_ALL_ACCESS, tu->User.Sid) &&
                pSetSdDacl(&sd, TRUE, pAcl, FALSE) &&
                pSetSdCtrl(&sd, SE_DACL_PROTECTED, SE_DACL_PROTECTED);
    free(tu);
    if (!sd_ok) {
        free(pAcl);
        FreeLibrary(hAdv);
        return 0;
    }

    wchar_t *wpath = NULL;
    int wlen = 0;
    if (!k_utf8_to_wide((const char *)path.data, (int)path.len, &wpath, &wlen) || wlen <= 0 || wlen + 32 >= 4096) {
        free(wpath);
        free(pAcl);
        FreeLibrary(hAdv);
        return 0;
    }

    SECURITY_ATTRIBUTES sa;
    sa.nLength = sizeof(SECURITY_ATTRIBUTES);
    sa.lpSecurityDescriptor = &sd;
    sa.bInheritHandle = FALSE;

    wchar_t wtmp[4096];
    HANDLE hFile = INVALID_HANDLE_VALUE;
    DWORD pid = GetCurrentProcessId();
    for (int attempt = 0; attempt < 8; attempt++) {
        uint32_t seq = k_atomic_inc_u32(&k_priv_tmp_seq);
        memcpy(wtmp, wpath, (size_t)wlen * sizeof(wchar_t));
        wchar_t *p = wtmp + wlen;
        memcpy(p, L".tmp.", 5 * sizeof(wchar_t));
        p += 5;
        p = k_wappend_u32(p, (uint32_t)pid);
        *p++ = L'.';
        (void)k_wappend_u32(p, seq);
        hFile = CreateFileW(wtmp, GENERIC_WRITE, 0, &sa, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hFile != INVALID_HANDLE_VALUE) {
            break;
        }
        if (GetLastError() != ERROR_FILE_EXISTS) {
            break;
        }
    }

    free(pAcl);
    FreeLibrary(hAdv);
    if (hFile == INVALID_HANDLE_VALUE) {
        free(wpath);
        return 0;
    }

    int write_ok = 1;
    size_t off = 0;
    while (off < (size_t)data.len) {
        size_t rem = (size_t)data.len - off;
        DWORD want = rem > 0x40000000u ? (DWORD)0x40000000u : (DWORD)rem;
        DWORD wrote = 0;
        if (!WriteFile(hFile, data.data + off, want, &wrote, NULL) || wrote == 0) {
            write_ok = 0;
            break;
        }
        off += (size_t)wrote;
    }
    if (write_ok && !FlushFileBuffers(hFile)) {
        write_ok = 0;
    }
    CloseHandle(hFile);
    if (!write_ok || !MoveFileExW(wtmp, wpath, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(wtmp);
        free(wpath);
        return 0;
    }
    free(wpath);
    return 1;
#else
    char cpath[4096];
    memcpy(cpath, path.data, (size_t)path.len);
    cpath[path.len] = '\0';

    char ctmp[4096];
    int fd = -1;
    unsigned long pid = (unsigned long)getpid();
    for (int attempt = 0; attempt < 8; attempt++) {
        uint32_t seq = __atomic_add_fetch(&k_priv_tmp_seq, 1u, __ATOMIC_RELAXED);
        int n = snprintf(ctmp, sizeof(ctmp), "%s.tmp.%lu.%u", cpath, pid, seq);
        if (n <= 0 || (size_t)n >= sizeof(ctmp)) {
            return 0;
        }
        int flags = O_WRONLY | O_CREAT | O_EXCL;
#ifdef O_CLOEXEC
        flags |= O_CLOEXEC;
#endif
        fd = open(ctmp, flags, (mode_t)0600);
        if (fd >= 0) {
            break;
        }
        if (errno != EEXIST) {
            return 0;
        }
    }
    if (fd < 0) {
        return 0;
    }
    if (fchmod(fd, (mode_t)0600) != 0) {
        close(fd);
        unlink(ctmp);
        return 0;
    }
    size_t off = 0;
    while (off < (size_t)data.len) {
        ssize_t n = write(fd, data.data + off, (size_t)data.len - off);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            unlink(ctmp);
            return 0;
        }
        off += (size_t)n;
    }
    if (fsync(fd) != 0 && errno != EINVAL && errno != ENOTSUP) {
        close(fd);
        unlink(ctmp);
        return 0;
    }
    if (close(fd) != 0) {
        unlink(ctmp);
        return 0;
    }
    if (rename(ctmp, cpath) != 0) {
        unlink(ctmp);
        return 0;
    }
    return 1;
#endif
}

#define KOMETA_PROC_LOG_CAP 65536u
#define KOMETA_PROC_LOG_MASK (KOMETA_PROC_LOG_CAP - 1u)

typedef struct {
    uint64_t pid;
    uint8_t  log_ring[KOMETA_PROC_LOG_CAP];
    uint32_t log_tail;
    uint32_t log_len;
    int      exited;
    int32_t  exit_code;
#ifdef _WIN32
    HANDLE   job_handle;
    HANDLE   proc_handle;
    HANDLE   pipe_read;
#else
    int      pipe_read;
    int      pipe_eof;
#endif
} KometaSupervisedProc;

static void k_sp_ring_push(KometaSupervisedProc *sp, const uint8_t *src, size_t n) {
    if (!sp || !src || n == 0) {
        return;
    }
    if (n >= KOMETA_PROC_LOG_CAP) {
        src += (n - KOMETA_PROC_LOG_CAP);
        memcpy(sp->log_ring, src, KOMETA_PROC_LOG_CAP);
        sp->log_tail = 0;
        sp->log_len = KOMETA_PROC_LOG_CAP;
        return;
    }
    uint32_t nu = (uint32_t)n;
    if (sp->log_len + nu > KOMETA_PROC_LOG_CAP) {
        uint32_t drop = (sp->log_len + nu) - KOMETA_PROC_LOG_CAP;
        sp->log_tail = (sp->log_tail + drop) & KOMETA_PROC_LOG_MASK;
        sp->log_len -= drop;
    }
    uint32_t wpos = (sp->log_tail + sp->log_len) & KOMETA_PROC_LOG_MASK;
    uint32_t first = KOMETA_PROC_LOG_CAP - wpos;
    if (first > nu) {
        first = nu;
    }
    memcpy(sp->log_ring + wpos, src, first);
    if (nu > first) {
        memcpy(sp->log_ring, src + first, nu - first);
    }
    sp->log_len += nu;
}

static void k_sp_drain_pipe(KometaSupervisedProc *sp) {
    if (!sp) {
        return;
    }
#ifdef _WIN32
    if (!sp->pipe_read || sp->pipe_read == INVALID_HANDLE_VALUE) {
        return;
    }
    uint8_t tmp[4096];
    for (int iter = 0; iter < 64; iter++) {
        DWORD avail = 0;
        if (!PeekNamedPipe(sp->pipe_read, NULL, 0, NULL, &avail, NULL)) {
            break;
        }
        if (avail == 0) {
            break;
        }
        DWORD want = avail > sizeof(tmp) ? (DWORD)sizeof(tmp) : avail;
        DWORD got = 0;
        if (!ReadFile(sp->pipe_read, tmp, want, &got, NULL) || got == 0) {
            break;
        }
        k_sp_ring_push(sp, tmp, (size_t)got);
    }
#else
    if (sp->pipe_read < 0 || sp->pipe_eof) {
        return;
    }
    uint8_t tmp[4096];
    for (int iter = 0; iter < 64; iter++) {
        ssize_t n = read(sp->pipe_read, tmp, sizeof(tmp));
        if (n > 0) {
            k_sp_ring_push(sp, tmp, (size_t)n);
        } else if (n == 0) {
            sp->pipe_eof = 1;
            break;
        } else {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
    }
#endif
}

#ifdef _WIN32
typedef struct {
    wchar_t *data;
    size_t   len;
    size_t   cap;
} KWinWBuf;

static int k_wbuf_reserve(KWinWBuf *b, size_t extra) {
    if (extra > SIZE_MAX - b->len - 1u) {
        return 0;
    }
    size_t need = b->len + extra + 1u;
    if (need <= b->cap) {
        return 1;
    }
    size_t ncap = b->cap ? b->cap : 256u;
    while (ncap < need) {
        if (ncap > SIZE_MAX / 2u) {
            return 0;
        }
        ncap *= 2u;
    }
    wchar_t *p = (wchar_t *)realloc(b->data, ncap * sizeof(wchar_t));
    if (!p) {
        return 0;
    }
    b->data = p;
    b->cap = ncap;
    return 1;
}

static int k_wbuf_push(KWinWBuf *b, const wchar_t *s, size_t n) {
    if (!k_wbuf_reserve(b, n)) {
        return 0;
    }
    if (n > 0) {
        memcpy(b->data + b->len, s, n * sizeof(wchar_t));
        b->len += n;
    }
    b->data[b->len] = L'\0';
    return 1;
}

static int k_wbuf_push_ch(KWinWBuf *b, wchar_t c) {
    return k_wbuf_push(b, &c, 1u);
}

static int k_win_append_quoted_arg(KWinWBuf *b, const char *s, int len) {
    wchar_t *w = NULL;
    int wlen = 0;
    if (!k_utf8_to_wide(s, len, &w, &wlen)) {
        return 0;
    }
    if (b->len > 0 && !k_wbuf_push_ch(b, L' ')) {
        free(w);
        return 0;
    }
    if (!k_wbuf_push_ch(b, L'"')) {
        free(w);
        return 0;
    }
    int bs = 0;
    int ok = 1;
    for (int i = 0; i < wlen && ok; i++) {
        if (w[i] == L'\\') {
            bs++;
        } else if (w[i] == L'"') {
            for (int k = 0; k < bs * 2 + 1 && ok; k++) {
                ok = k_wbuf_push_ch(b, L'\\');
            }
            bs = 0;
            if (ok) {
                ok = k_wbuf_push_ch(b, L'"');
            }
        } else {
            for (int k = 0; k < bs && ok; k++) {
                ok = k_wbuf_push_ch(b, L'\\');
            }
            bs = 0;
            if (ok) {
                ok = k_wbuf_push_ch(b, w[i]);
            }
        }
    }
    for (int k = 0; k < bs * 2 && ok; k++) {
        ok = k_wbuf_push_ch(b, L'\\');
    }
    if (ok) {
        ok = k_wbuf_push_ch(b, L'"');
    }
    free(w);
    return ok;
}

static size_t k_wcslen(const wchar_t *s) {
    size_t n = 0;
    while (s[n] != L'\0') {
        n++;
    }
    return n;
}

static const wchar_t *k_wcschr(const wchar_t *s, wchar_t ch) {
    while (*s != L'\0') {
        if (*s == ch) {
            return s;
        }
        s++;
    }
    return NULL;
}

static wchar_t k_wascii_lower(wchar_t c) {
    return (c >= L'A' && c <= L'Z') ? (wchar_t)(c + (L'a' - L'A')) : c;
}

static int k_wcs_ascii_ieq(const wchar_t *a, size_t alen, const wchar_t *b, size_t blen) {
    if (alen != blen) {
        return 0;
    }
    for (size_t i = 0; i < alen; i++) {
        if (k_wascii_lower(a[i]) != k_wascii_lower(b[i])) {
            return 0;
        }
    }
    return 1;
}

typedef struct {
    wchar_t *wfull;
    int      wlen;
    int      eq_pos;
    int      skipped;
} KWinEnvEntry;

static int k_win_build_env_block(KometaIpcRo env_kv_nul, KWinWBuf *out) {
    memset(out, 0, sizeof(*out));
    size_t n_ent = 0;
    size_t cap_ent = 0;
    KWinEnvEntry *ents = NULL;

    if (env_kv_nul.len > 0 && env_kv_nul.data) {
        const char *p = (const char *)env_kv_nul.data;
        size_t tot = (size_t)env_kv_nul.len;
        size_t pos = 0;
        while (pos < tot) {
            size_t end = pos;
            while (end < tot && p[end] != '\0') {
                end++;
            }
            size_t slen = end - pos;
            if (slen > 0) {
                const char *eq = (const char *)memchr(p + pos, '=', slen);
                if (!eq || eq == p + pos) {
                    for (size_t j = 0; j < n_ent; j++) {
                        free(ents[j].wfull);
                    }
                    free(ents);
                    return 0;
                }
                wchar_t *wf = NULL;
                int wfl = 0;
                if (!k_utf8_to_wide(p + pos, (int)slen, &wf, &wfl)) {
                    for (size_t j = 0; j < n_ent; j++) {
                        free(ents[j].wfull);
                    }
                    free(ents);
                    return 0;
                }
                int weq = -1;
                for (int k = 0; k < wfl; k++) {
                    if (wf[k] == L'=') {
                        weq = k;
                        break;
                    }
                }
                if (weq <= 0) {
                    free(wf);
                    for (size_t j = 0; j < n_ent; j++) {
                        free(ents[j].wfull);
                    }
                    free(ents);
                    return 0;
                }
                for (size_t j = 0; j < n_ent; j++) {
                    if (!ents[j].skipped &&
                        k_wcs_ascii_ieq(ents[j].wfull, (size_t)ents[j].eq_pos, wf, (size_t)weq)) {
                        ents[j].skipped = 1;
                    }
                }
                if (n_ent == cap_ent) {
                    size_t nc = cap_ent ? cap_ent * 2u : 8u;
                    KWinEnvEntry *np = (KWinEnvEntry *)realloc(ents, nc * sizeof(KWinEnvEntry));
                    if (!np) {
                        free(wf);
                        for (size_t j = 0; j < n_ent; j++) {
                            free(ents[j].wfull);
                        }
                        free(ents);
                        return 0;
                    }
                    ents = np;
                    cap_ent = nc;
                }
                ents[n_ent].wfull = wf;
                ents[n_ent].wlen = wfl;
                ents[n_ent].eq_pos = weq;
                ents[n_ent].skipped = 0;
                n_ent++;
            }
            pos = end + 1u;
        }
    }

    LPWCH parent_env = GetEnvironmentStringsW();
    int ok = 1;
    if (parent_env) {
        const wchar_t *cur = parent_env;
        while (*cur != L'\0' && ok) {
            size_t clen = k_wcslen(cur);
            int overridden = 0;
            if (cur[0] != L'=') {
                const wchar_t *eq = k_wcschr(cur, L'=');
                if (eq && eq > cur) {
                    size_t klen = (size_t)(eq - cur);
                    for (size_t j = 0; j < n_ent; j++) {
                        if (!ents[j].skipped && k_wcs_ascii_ieq(cur, klen, ents[j].wfull, (size_t)ents[j].eq_pos)) {
                            overridden = 1;
                            break;
                        }
                    }
                }
            }
            if (!overridden) {
                ok = k_wbuf_push(out, cur, clen + 1u);
            }
            cur += clen + 1u;
        }
        FreeEnvironmentStringsW(parent_env);
    }

    for (size_t j = 0; j < n_ent && ok; j++) {
        if (!ents[j].skipped) {
            ok = k_wbuf_push(out, ents[j].wfull, (size_t)ents[j].wlen + 1u);
        }
    }
    if (ok) {
        if (out->len == 0) {
            ok = k_wbuf_push_ch(out, L'\0');
        }
        if (ok) {
            ok = k_wbuf_push_ch(out, L'\0');
        }
    }
    for (size_t j = 0; j < n_ent; j++) {
        free(ents[j].wfull);
    }
    free(ents);
    if (!ok) {
        free(out->data);
        out->data = NULL;
    }
    return ok;
}
#else
extern char **environ;

static int k_posix_build_envp(KometaIpcRo env_kv_nul, char ***out_envp, size_t *out_count) {
    *out_envp = NULL;
    *out_count = 0;
    size_t cap = 16u;
    size_t cnt = 0;
    char **envp = (char **)calloc(cap, sizeof(char *));
    if (!envp) {
        return 0;
    }

    if (environ) {
        for (char **e = environ; *e != NULL; e++) {
            size_t slen = strlen(*e);
            char *dup = (char *)malloc(slen + 1u);
            if (!dup) {
                goto fail;
            }
            memcpy(dup, *e, slen + 1u);
            if (cnt + 2u >= cap) {
                cap *= 2u;
                char **np = (char **)realloc(envp, cap * sizeof(char *));
                if (!np) {
                    free(dup);
                    goto fail;
                }
                envp = np;
            }
            envp[cnt++] = dup;
            envp[cnt] = NULL;
        }
    }

    if (env_kv_nul.len > 0 && env_kv_nul.data) {
        const char *p = (const char *)env_kv_nul.data;
        size_t tot = (size_t)env_kv_nul.len;
        size_t pos = 0;
        while (pos < tot) {
            size_t end = pos;
            while (end < tot && p[end] != '\0') {
                end++;
            }
            size_t slen = end - pos;
            if (slen > 0) {
                const char *eq = (const char *)memchr(p + pos, '=', slen);
                if (!eq || eq == p + pos) {
                    goto fail;
                }
                size_t klen = (size_t)(eq - (p + pos));
                char *dup = (char *)malloc(slen + 1u);
                if (!dup) {
                    goto fail;
                }
                memcpy(dup, p + pos, slen);
                dup[slen] = '\0';

                int replaced = 0;
                for (size_t i = 0; i < cnt; i++) {
                    if (strncmp(envp[i], dup, klen) == 0 && envp[i][klen] == '=') {
                        free(envp[i]);
                        envp[i] = dup;
                        replaced = 1;
                        break;
                    }
                }
                if (!replaced) {
                    if (cnt + 2u >= cap) {
                        cap *= 2u;
                        char **np = (char **)realloc(envp, cap * sizeof(char *));
                        if (!np) {
                            free(dup);
                            goto fail;
                        }
                        envp = np;
                    }
                    envp[cnt++] = dup;
                    envp[cnt] = NULL;
                }
            }
            pos = end + 1u;
        }
    }

    *out_envp = envp;
    *out_count = cnt;
    return 1;

fail:
    for (size_t i = 0; i < cnt; i++) {
        free(envp[i]);
    }
    free(envp);
    return 0;
}

static void k_posix_free_strv(char **v) {
    if (!v) {
        return;
    }
    for (size_t i = 0; v[i] != NULL; i++) {
        free(v[i]);
    }
    free(v);
}
#endif

uint64_t kometa_proc_spawn_supervised(
    KometaIpcRo exe,
    KometaIpcRo args_nul,
    KometaIpcRo env_kv_nul,
    KometaIpcRo work_dir) {
    if (!exe.data || exe.len <= 0 || exe.len >= 4096) {
        return 0;
    }
    if (memchr(exe.data, 0, (size_t)exe.len) != NULL) {
        return 0;
    }
    if (work_dir.len < 0 || work_dir.len >= 4096) {
        return 0;
    }
    if (work_dir.len > 0 && (!work_dir.data || memchr(work_dir.data, 0, (size_t)work_dir.len) != NULL)) {
        return 0;
    }

    KometaSupervisedProc *sp = (KometaSupervisedProc *)calloc(1, sizeof(KometaSupervisedProc));
    if (!sp) {
        return 0;
    }

#ifdef _WIN32
    sp->pipe_read = INVALID_HANDLE_VALUE;
    sp->proc_handle = INVALID_HANDLE_VALUE;

    KWinWBuf cmdline;
    memset(&cmdline, 0, sizeof(cmdline));
    if (!k_win_append_quoted_arg(&cmdline, (const char *)exe.data, (int)exe.len)) {
        free(cmdline.data);
        free(sp);
        return 0;
    }
    if (args_nul.len > 0 && args_nul.data) {
        int64_t alen = args_nul.len;
        if (args_nul.data[alen - 1] == '\0') {
            alen--;
        }
        int64_t pos = 0;
        while (pos <= alen) {
            if (pos == alen) {
                if (alen == 0 || args_nul.data[alen - 1] != '\0') {
                    break;
                }
                if (!k_win_append_quoted_arg(&cmdline, "", 0)) {
                    free(cmdline.data);
                    free(sp);
                    return 0;
                }
                break;
            }
            int64_t end = pos;
            while (end < alen && args_nul.data[end] != '\0') {
                end++;
            }
            if (!k_win_append_quoted_arg(&cmdline, (const char *)args_nul.data + pos, (int)(end - pos))) {
                free(cmdline.data);
                free(sp);
                return 0;
            }
            if (end == alen) {
                break;
            }
            pos = end + 1;
        }
    }

    KWinWBuf env_block;
    if (!k_win_build_env_block(env_kv_nul, &env_block)) {
        free(cmdline.data);
        free(sp);
        return 0;
    }

    wchar_t *wdir = NULL;
    if (work_dir.len > 0) {
        int wdlen = 0;
        if (!k_utf8_to_wide((const char *)work_dir.data, (int)work_dir.len, &wdir, &wdlen)) {
            free(env_block.data);
            free(cmdline.data);
            free(sp);
            return 0;
        }
    }

    SECURITY_ATTRIBUTES sa_inh;
    sa_inh.nLength = sizeof(SECURITY_ATTRIBUTES);
    sa_inh.lpSecurityDescriptor = NULL;
    sa_inh.bInheritHandle = TRUE;

    HANDLE hRead = INVALID_HANDLE_VALUE;
    HANDLE hWrite = INVALID_HANDLE_VALUE;
    if (!CreatePipe(&hRead, &hWrite, &sa_inh, 262144u)) {
        free(wdir);
        free(env_block.data);
        free(cmdline.data);
        free(sp);
        return 0;
    }
    if (!SetHandleInformation(hRead, HANDLE_FLAG_INHERIT, 0)) {
        CloseHandle(hRead);
        CloseHandle(hWrite);
        free(wdir);
        free(env_block.data);
        free(cmdline.data);
        free(sp);
        return 0;
    }

    HANDLE hNul = CreateFileW(
        L"NUL",
        GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        &sa_inh,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL);
    if (hNul == INVALID_HANDLE_VALUE) {
        CloseHandle(hRead);
        CloseHandle(hWrite);
        free(wdir);
        free(env_block.data);
        free(cmdline.data);
        free(sp);
        return 0;
    }

    HANDLE hJob = CreateJobObjectW(NULL, NULL);
    if (!hJob) {
        CloseHandle(hNul);
        CloseHandle(hRead);
        CloseHandle(hWrite);
        free(wdir);
        free(env_block.data);
        free(cmdline.data);
        free(sp);
        return 0;
    }
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli;
    memset(&jeli, 0, sizeof(jeli));
    jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(hJob, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli))) {
        CloseHandle(hJob);
        CloseHandle(hNul);
        CloseHandle(hRead);
        CloseHandle(hWrite);
        free(wdir);
        free(env_block.data);
        free(cmdline.data);
        free(sp);
        return 0;
    }

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = hNul;
    si.hStdOutput = hWrite;
    si.hStdError = hWrite;

    BOOL ok = CreateProcessW(
        NULL,
        cmdline.data,
        NULL,
        NULL,
        TRUE,
        CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED,
        env_block.data,
        wdir,
        &si,
        &pi);

    CloseHandle(hWrite);
    CloseHandle(hNul);
    free(wdir);
    free(env_block.data);
    free(cmdline.data);

    if (!ok) {
        CloseHandle(hJob);
        CloseHandle(hRead);
        free(sp);
        return 0;
    }

    if (!AssignProcessToJobObject(hJob, pi.hProcess)) {
        TerminateProcess(pi.hProcess, 1);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        CloseHandle(hJob);
        CloseHandle(hRead);
        free(sp);
        return 0;
    }

    (void)ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);

    sp->pid = (uint64_t)pi.dwProcessId;
    sp->job_handle = hJob;
    sp->proc_handle = pi.hProcess;
    sp->pipe_read = hRead;
    return (uint64_t)(uintptr_t)sp;
#else
    sp->pipe_read = -1;

    char *c_exe = (char *)malloc((size_t)exe.len + 1u);
    if (!c_exe) {
        free(sp);
        return 0;
    }
    memcpy(c_exe, exe.data, (size_t)exe.len);
    c_exe[exe.len] = '\0';

    if (c_exe[0] != '/' && strchr(c_exe, '/') != NULL) {
        char resolved_exe[PATH_MAX];
        if (realpath(c_exe, resolved_exe) != NULL) {
            size_t rlen = strlen(resolved_exe);
            char *abs_exe = (char *)malloc(rlen + 1u);
            if (!abs_exe) {
                free(c_exe);
                free(sp);
                return 0;
            }
            memcpy(abs_exe, resolved_exe, rlen + 1u);
            free(c_exe);
            c_exe = abs_exe;
        }
    }

    char c_dir[4096];
    c_dir[0] = '\0';
    if (work_dir.len > 0) {
        memcpy(c_dir, work_dir.data, (size_t)work_dir.len);
        c_dir[work_dir.len] = '\0';
    }

    size_t argv_cap = 8u;
    size_t argc = 0;
    char **argv = (char **)calloc(argv_cap, sizeof(char *));
    if (!argv) {
        free(c_exe);
        free(sp);
        return 0;
    }
    argv[argc++] = c_exe;
    argv[argc] = NULL;

    if (args_nul.len > 0 && args_nul.data) {
        int64_t alen = args_nul.len;
        if (args_nul.data[alen - 1] == '\0') {
            alen--;
        }
        int64_t pos = 0;
        while (pos <= alen) {
            if (pos == alen) {
                if (alen == 0 || args_nul.data[alen - 1] != '\0') {
                    break;
                }
                char *empty_s = (char *)malloc(1u);
                if (!empty_s) {
                    k_posix_free_strv(argv);
                    free(sp);
                    return 0;
                }
                empty_s[0] = '\0';
                if (argc + 2u >= argv_cap) {
                    argv_cap *= 2u;
                    char **np = (char **)realloc(argv, argv_cap * sizeof(char *));
                    if (!np) {
                        free(empty_s);
                        k_posix_free_strv(argv);
                        free(sp);
                        return 0;
                    }
                    argv = np;
                }
                argv[argc++] = empty_s;
                argv[argc] = NULL;
                break;
            }
            int64_t end = pos;
            while (end < alen && args_nul.data[end] != '\0') {
                end++;
            }
            size_t slen = (size_t)(end - pos);
            char *arg_s = (char *)malloc(slen + 1u);
            if (!arg_s) {
                k_posix_free_strv(argv);
                free(sp);
                return 0;
            }
            if (slen > 0) {
                memcpy(arg_s, args_nul.data + pos, slen);
            }
            arg_s[slen] = '\0';
            if (argc + 2u >= argv_cap) {
                argv_cap *= 2u;
                char **np = (char **)realloc(argv, argv_cap * sizeof(char *));
                if (!np) {
                    free(arg_s);
                    k_posix_free_strv(argv);
                    free(sp);
                    return 0;
                }
                argv = np;
            }
            argv[argc++] = arg_s;
            argv[argc] = NULL;
            if (end == alen) {
                break;
            }
            pos = end + 1;
        }
    }

    char **envp = NULL;
    size_t env_cnt = 0;
    if (!k_posix_build_envp(env_kv_nul, &envp, &env_cnt)) {
        k_posix_free_strv(argv);
        free(sp);
        return 0;
    }

    int pfd[2] = { -1, -1 };
    if (pipe(pfd) != 0) {
        k_posix_free_strv(envp);
        k_posix_free_strv(argv);
        free(sp);
        return 0;
    }
    // Defense(fd-leak): marks both pipe ends FD_CLOEXEC so unrelated forks never keep the log pipe open.
    // Cost: parent log readers hang waiting for EOF after the supervised child process exits.
    (void)fcntl(pfd[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(pfd[1], F_SETFD, FD_CLOEXEC);
    int devnull = open("/dev/null", O_RDONLY);
    pid_t parent_pid = getpid();

    pid_t pid = fork();
    if (pid < 0) {
        if (devnull >= 0) {
            close(devnull);
        }
        close(pfd[0]);
        close(pfd[1]);
        k_posix_free_strv(envp);
        k_posix_free_strv(argv);
        free(sp);
        return 0;
    }
    if (pid == 0) {
#ifdef __linux__
        (void)prctl(PR_SET_PDEATHSIG, SIGTERM);
#endif
        // Quirk(POSIX-fork-race): exits immediately if the parent died between fork() and prctl().
        // Cost: orphaned plugin child runs indefinitely with no parent to send SIGTERM.
        if (getppid() != parent_pid) {
            _exit(127);
        }
        (void)setpgid(0, 0);
        if (devnull >= 0) {
            (void)dup2(devnull, STDIN_FILENO);
            if (devnull > 2) {
                close(devnull);
            }
        }
        (void)dup2(pfd[1], STDOUT_FILENO);
        (void)dup2(pfd[1], STDERR_FILENO);
        if (pfd[0] > 2) {
            close(pfd[0]);
        }
        if (pfd[1] > 2) {
            close(pfd[1]);
        }
        if (c_dir[0] != '\0' && chdir(c_dir) != 0) {
            _exit(127);
        }
        environ = envp;
        execvp(c_exe, argv);
        _exit(127);
    }

    (void)setpgid(pid, pid);
    if (devnull >= 0) {
        close(devnull);
    }
    close(pfd[1]);
    int fl = fcntl(pfd[0], F_GETFL, 0);
    if (fl >= 0) {
        (void)fcntl(pfd[0], F_SETFL, fl | O_NONBLOCK);
    }
    k_posix_free_strv(envp);
    k_posix_free_strv(argv);

    sp->pid = (uint64_t)pid;
    sp->pipe_read = pfd[0];
    return (uint64_t)(uintptr_t)sp;
#endif
}

uint64_t kometa_proc_supervised_pid(uint64_t handle) {
    if (handle == 0) {
        return 0;
    }
    KometaSupervisedProc *sp = (KometaSupervisedProc *)(uintptr_t)handle;
    return sp->pid;
}

int64_t kometa_proc_read_log(uint64_t handle, KometaIpcMut dst) {
    if (handle == 0 || !dst.data || dst.len <= 0) {
        return handle == 0 ? -1 : 0;
    }
    KometaSupervisedProc *sp = (KometaSupervisedProc *)(uintptr_t)handle;
    k_sp_drain_pipe(sp);
    if (sp->log_len == 0) {
        return 0;
    }
    uint32_t want = ((uint64_t)dst.len > (uint64_t)sp->log_len) ? sp->log_len : (uint32_t)dst.len;
    uint32_t first = KOMETA_PROC_LOG_CAP - sp->log_tail;
    if (first > want) {
        first = want;
    }
    memcpy(dst.data, sp->log_ring + sp->log_tail, first);
    if (want > first) {
        memcpy(dst.data + first, sp->log_ring, want - first);
    }
    sp->log_tail = (sp->log_tail + want) & KOMETA_PROC_LOG_MASK;
    sp->log_len -= want;
    return (int64_t)want;
}

int32_t kometa_proc_poll_exit(uint64_t handle, int32_t *out_code) {
    if (handle == 0) {
        if (out_code) {
            *out_code = -1;
        }
        return 1;
    }
    KometaSupervisedProc *sp = (KometaSupervisedProc *)(uintptr_t)handle;
    k_sp_drain_pipe(sp);
    if (sp->exited) {
        if (out_code) {
            *out_code = sp->exit_code;
        }
        return 1;
    }
#ifdef _WIN32
    DWORD wr = WaitForSingleObject(sp->proc_handle, 0);
    if (wr == WAIT_OBJECT_0) {
        DWORD code = 0;
        if (!GetExitCodeProcess(sp->proc_handle, &code)) {
            code = 1;
        }
        sp->exited = 1;
        sp->exit_code = (int32_t)code;
        k_sp_drain_pipe(sp);
        if (out_code) {
            *out_code = sp->exit_code;
        }
        return 1;
    }
    if (out_code) {
        *out_code = 0;
    }
    return 0;
#else
    int status = 0;
    pid_t res = waitpid((pid_t)sp->pid, &status, WNOHANG);
    if (res == (pid_t)sp->pid) {
        sp->exited = 1;
        if (WIFEXITED(status)) {
            sp->exit_code = WEXITSTATUS(status);
        } else if (WIFSIGNALED(status)) {
            sp->exit_code = 128 + WTERMSIG(status);
        } else {
            sp->exit_code = -1;
        }
        k_sp_drain_pipe(sp);
        if (out_code) {
            *out_code = sp->exit_code;
        }
        return 1;
    }
    if (res < 0 && errno == ECHILD) {
        sp->exited = 1;
        sp->exit_code = -1;
        if (out_code) {
            *out_code = -1;
        }
        return 1;
    }
    if (out_code) {
        *out_code = 0;
    }
    return 0;
#endif
}

void kometa_proc_terminate(uint64_t handle) {
    if (handle == 0) {
        return;
    }
    KometaSupervisedProc *sp = (KometaSupervisedProc *)(uintptr_t)handle;
#ifdef _WIN32
    if (!sp->exited) {
        if (sp->job_handle) {
            (void)TerminateJobObject(sp->job_handle, 1);
        } else if (sp->proc_handle && sp->proc_handle != INVALID_HANDLE_VALUE) {
            (void)TerminateProcess(sp->proc_handle, 1);
        }
        if (sp->proc_handle && sp->proc_handle != INVALID_HANDLE_VALUE) {
            (void)WaitForSingleObject(sp->proc_handle, 1000);
        }
    }
    if (sp->pipe_read && sp->pipe_read != INVALID_HANDLE_VALUE) {
        CloseHandle(sp->pipe_read);
    }
    if (sp->proc_handle && sp->proc_handle != INVALID_HANDLE_VALUE) {
        CloseHandle(sp->proc_handle);
    }
    if (sp->job_handle) {
        CloseHandle(sp->job_handle);
    }
#else
    if (!sp->exited && sp->pid > 0) {
        pid_t p = (pid_t)sp->pid;
        (void)kill(-p, SIGTERM);
        int status = 0;
        int reaped = 0;
        for (int i = 0; i < 20; i++) {
            pid_t r = waitpid(p, &status, WNOHANG);
            if (r == p || (r < 0 && errno == ECHILD)) {
                reaped = 1;
                break;
            }
            struct timespec ts;
            ts.tv_sec = 0;
            ts.tv_nsec = 10000000L;
            (void)nanosleep(&ts, NULL);
        }
        if (!reaped) {
            (void)kill(-p, SIGKILL);
            (void)waitpid(p, &status, 0);
        }
    }
    if (sp->pipe_read >= 0) {
        close(sp->pipe_read);
    }
#endif
    free(sp);
}

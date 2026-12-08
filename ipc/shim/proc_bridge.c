// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// ipc/shim/proc_bridge.c - Minimal C11 PID, liveness, and detached spawn bridge.

#ifndef _WIN32
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#ifndef MB_ERR_INVALID_CHARS
#define MB_ERR_INVALID_CHARS 0x00000008
#endif
#ifndef WC_ERR_INVALID_CHARS
#define WC_ERR_INVALID_CHARS 0x00000080
#endif
#else
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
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
    int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
    if (wlen <= 0 || (size_t)wlen + 4 >= cap - *pos) {
        return 0;
    }
    if (*pos > 0) {
        buf[(*pos)++] = L' ';
    }
    buf[(*pos)++] = L'"';
    wchar_t *tmp = (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
    if (!tmp) {
        return 0;
    }
    MultiByteToWideChar(CP_UTF8, 0, utf8, -1, tmp, wlen);
    for (int i = 0; i < wlen - 1; i++) {
        if (*pos + 3 >= cap) {
            free(tmp);
            return 0;
        }
        if (tmp[i] == L'"') {
            buf[(*pos)++] = L'\\';
        }
        buf[(*pos)++] = tmp[i];
    }
    free(tmp);
    buf[(*pos)++] = L'"';
    buf[*pos] = L'\0';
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

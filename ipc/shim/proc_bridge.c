// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// ipc/shim/proc_bridge.c - Minimal C11 PID, liveness, and detached spawn bridge.

#ifndef _WIN32
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <fcntl.h>
#include <signal.h>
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
    DWORD n = GetCurrentDirectoryA((DWORD)dst.len, (char *)dst.data);
    if (n == 0 || (int64_t)n >= dst.len) {
        return -1;
    }
    for (DWORD i = 0; i < n; i++) {
        if (dst.data[i] == '\\') {
            dst.data[i] = '/';
        }
    }
    return (int64_t)n;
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

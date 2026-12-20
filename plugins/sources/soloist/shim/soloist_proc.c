// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// plugins/sources/soloist/shim/soloist_proc.c
// Standalone C11 process supervisor and canonical path validator for kometa-soloist.

#ifndef _WIN32
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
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
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/prctl.h>
#endif
#endif

typedef struct {
    const uint8_t *data;
    int64_t        len;
} SoloistRo;

typedef struct {
    uint8_t *data;
    int64_t  len;
} SoloistMut;

_Static_assert(sizeof(SoloistRo) == 16, "SoloistRo must match Goose slice ABI");
_Static_assert(sizeof(SoloistMut) == 16, "SoloistMut must match Goose mut slice ABI");

// Defense(secret-scrub): wipes API keys and command buffers through a volatile byte pointer.
// Cost: optimizing compilers eliminate plain memset() calls on stack buffers before return.
static void k_scrub_mem(void *ptr, size_t n) {
    if (!ptr || n == 0) {
        return;
    }
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    for (size_t i = 0; i < n; i++) {
        p[i] = 0;
    }
}

static int k_cstr(SoloistRo s, char *dst, size_t cap) {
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

static int k_has_dotdot_segment_utf8(const char *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        while (i < n && (s[i] == '/' || s[i] == '\\')) {
            i++;
        }
        size_t start = i;
        while (i < n && s[i] != '/' && s[i] != '\\') {
            i++;
        }
        if (i - start == 2 && s[start] == '.' && s[start + 1] == '.') {
            return 1;
        }
    }
    return 0;
}

int32_t soloist_native_is_windows(void) {
#ifdef _WIN32
    return 1;
#else
    return 0;
#endif
}

#ifdef _WIN32
static wchar_t k_wlower_ascii(wchar_t c) {
    if (c >= L'A' && c <= L'Z') {
        return (wchar_t)(c + (L'a' - L'A'));
    }
    return c;
}

static int k_wcsieq_ascii(const wchar_t *a, const wchar_t *b) {
    while (*a != L'\0' && *b != L'\0') {
        if (k_wlower_ascii(*a) != k_wlower_ascii(*b)) {
            return 0;
        }
        a++;
        b++;
    }
    return (*a == L'\0' && *b == L'\0') ? 1 : 0;
}

static int k_is_unc_or_device_w(const wchar_t *w, size_t len) {
    if (len >= 2 && (w[0] == L'\\' || w[0] == L'/') && (w[1] == L'\\' || w[1] == L'/')) {
        if (len >= 8 &&
            (k_wlower_ascii(w[4]) == L'u' && k_wlower_ascii(w[5]) == L'n' && k_wlower_ascii(w[6]) == L'c') &&
            (w[7] == L'\\' || w[7] == L'/')) {
            return 1;
        }
        if (w[0] == L'\\' && w[1] == L'\\' && len >= 4 && (w[2] == L'.' || w[2] == L'?') &&
            (w[3] == L'\\' || w[3] == L'/')) {
            if (w[2] == L'.') {
                return 1;
            }
            if (len >= 6 && ((w[4] >= L'A' && w[4] <= L'Z') || (w[4] >= L'a' && w[4] <= L'z')) && w[5] == L':') {
                return 0;
            }
            return 1;
        }
        return 1;
    }
    return 0;
}

static int k_utf8_to_wide(const char *src, wchar_t *dst, int cap) {
    if (!src || !dst || cap <= 0) {
        return -1;
    }
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, src, -1, dst, cap);
    return n > 0 ? (n - 1) : -1;
}

static int k_append_quoted_w(wchar_t *buf, size_t cap, size_t *pos, const char *utf8) {
    wchar_t tmp[4096];
    int wlen = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, tmp, 4096);
    if (wlen <= 0) {
        k_scrub_mem(tmp, sizeof(tmp));
        return 0;
    }
    if (*pos > 0) {
        if (*pos + 1 >= cap) {
            k_scrub_mem(tmp, sizeof(tmp));
            return 0;
        }
        buf[(*pos)++] = L' ';
    }
    if (*pos + 1 >= cap) {
        k_scrub_mem(tmp, sizeof(tmp));
        return 0;
    }
    buf[(*pos)++] = L'"';
    for (int i = 0; i < wlen - 1;) {
        if (tmp[i] == L'\\') {
            size_t slashes = 0;
            while (i < wlen - 1 && tmp[i] == L'\\') {
                slashes++;
                i++;
            }
            size_t emit = slashes;
            if (i == wlen - 1 || tmp[i] == L'"') {
                emit = slashes * 2;
            }
            if (*pos + emit + 2 >= cap) {
                k_scrub_mem(tmp, sizeof(tmp));
                return 0;
            }
            for (size_t k = 0; k < emit; k++) {
                buf[(*pos)++] = L'\\';
            }
            if (i < wlen - 1 && tmp[i] == L'"') {
                buf[(*pos)++] = L'\\';
                buf[(*pos)++] = L'"';
                i++;
            }
        } else if (tmp[i] == L'"') {
            if (*pos + 3 >= cap) {
                k_scrub_mem(tmp, sizeof(tmp));
                return 0;
            }
            buf[(*pos)++] = L'\\';
            buf[(*pos)++] = L'"';
            i++;
        } else {
            if (*pos + 2 >= cap) {
                k_scrub_mem(tmp, sizeof(tmp));
                return 0;
            }
            buf[(*pos)++] = tmp[i];
            i++;
        }
    }
    k_scrub_mem(tmp, sizeof(tmp));
    if (*pos + 2 > cap) {
        return 0;
    }
    buf[(*pos)++] = L'"';
    buf[*pos] = L'\0';
    return 1;
}
#endif

int64_t soloist_native_validate_path(SoloistRo path, SoloistMut out_canon) {
    char c_path[4096];
    if (!k_cstr(path, c_path, sizeof(c_path)) || c_path[0] == '\0') {
        return -1;
    }
    // Defense(path-traversal): rejects `..` segments before opening or resolving the plugin binary.
    // Cost: relative traversal escapes the expected plugin directory prior to canonicalization.
    if (k_has_dotdot_segment_utf8(c_path, (size_t)path.len)) {
        return -2;
    }

#ifdef _WIN32
    wchar_t wpath[4096];
    int wlen = k_utf8_to_wide(c_path, wpath, 4096);
    if (wlen <= 0) {
        return -1;
    }
    if (k_is_unc_or_device_w(wpath, (size_t)wlen)) {
        return -2;
    }

    HANDLE h = CreateFileW(
        wpath,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_BACKUP_SEMANTICS,
        NULL);
    if (h == INVALID_HANDLE_VALUE) {
        return -3;
    }

    BY_HANDLE_FILE_INFORMATION info;
    if (GetFileType(h) != FILE_TYPE_DISK || !GetFileInformationByHandle(h, &info) ||
        (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        CloseHandle(h);
        return -4;
    }

    wchar_t wcanon[4096];
    DWORD cn = GetFinalPathNameByHandleW(h, wcanon, 4096, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    CloseHandle(h);
    if (cn == 0 || cn >= 4096) {
        return -3;
    }
    if (k_is_unc_or_device_w(wcanon, (size_t)cn)) {
        return -2;
    }

    const wchar_t *clean = wcanon;
    size_t clean_len = (size_t)cn;
    if (clean_len >= 6 && clean[0] == L'\\' && clean[1] == L'\\' && clean[2] == L'?' && clean[3] == L'\\' &&
        ((clean[4] >= L'A' && clean[4] <= L'Z') || (clean[4] >= L'a' && clean[4] <= L'z')) && clean[5] == L':') {
        clean += 4;
        clean_len -= 4;
    }
    if (clean_len >= 2 && (clean[0] == L'\\' || clean[0] == L'/') && (clean[1] == L'\\' || clean[1] == L'/')) {
        return -2;
    }

    const wchar_t *base = clean;
    for (size_t i = 0; i < clean_len; i++) {
        if (clean[i] == L'\\' || clean[i] == L'/') {
            base = clean + i + 1;
        }
    }
    if (!k_wcsieq_ascii(base, L"soloist.exe")) {
        return -5;
    }

    if (!out_canon.data || out_canon.len <= 0) {
        return -6;
    }
    int out_cap = (out_canon.len > INT_MAX) ? INT_MAX : (int)out_canon.len;
    int utf8_len = WideCharToMultiByte(
        CP_UTF8, WC_ERR_INVALID_CHARS, clean, (int)clean_len, (char *)out_canon.data, out_cap, NULL, NULL);
    if (utf8_len <= 0 || (int64_t)utf8_len > out_canon.len) {
        return -6;
    }
    return (int64_t)utf8_len;
#else
    if (path.len >= 2 && c_path[0] == '/' && c_path[1] == '/') {
        return -2;
    }
    char resolved[PATH_MAX];
    if (!realpath(c_path, resolved)) {
        return -3;
    }
    size_t rlen = strlen(resolved);
    if (rlen >= 2 && resolved[0] == '/' && resolved[1] == '/') {
        return -2;
    }
    struct stat st;
    if (stat(resolved, &st) != 0) {
        return -3;
    }
    if (!S_ISREG(st.st_mode)) {
        return -4;
    }
    const char *slash = strrchr(resolved, '/');
    const char *base = slash ? slash + 1 : resolved;
    if (strcmp(base, "soloist") != 0) {
        return -5;
    }
    // Defense(bounds-copy): refuses canonical paths larger than the caller output slice before memcpy.
    // Cost: writing past out_canon.len corrupts caller stack memory on long resolved paths.
    if (!out_canon.data || out_canon.len < (int64_t)rlen) {
        return -6;
    }
    memcpy(out_canon.data, resolved, rlen);
    return (int64_t)rlen;
#endif
}

typedef struct {
    uint64_t pid;
    int      exited;
    int32_t  exit_code;
#ifdef _WIN32
    HANDLE   job;
    HANDLE   proc;
    HANDLE   log_read;
#else
    pid_t    cpid;
    int      log_fd;
#endif
} SoloistChild;

int32_t soloist_native_spawn(
    SoloistRo exe,
    SoloistRo device_name,
    SoloistRo api_key,
    SoloistRo data_dir,
    SoloistRo cache_dir,
    SoloistRo ws_bind,
    uint64_t *out_handle,
    uint64_t *out_pid) {
    if (!out_handle || !out_pid) {
        return -1;
    }
    *out_handle = 0;
    *out_pid = 0;

    char c_exe[4096];
    char c_dev[256];
    char c_key[1024];
    char c_data[4096];
    char c_cache[4096];
    char c_ws[128];

    int ok = 1;
    if (!k_cstr(exe, c_exe, sizeof(c_exe)) || c_exe[0] == '\0') {
        ok = 0;
    }
    if (ok && !k_cstr(device_name, c_dev, sizeof(c_dev))) {
        ok = 0;
    }
    if (ok && (!k_cstr(api_key, c_key, sizeof(c_key)) || c_key[0] == '\0')) {
        ok = 0;
    }
    if (ok && (!k_cstr(data_dir, c_data, sizeof(c_data)) || c_data[0] == '\0')) {
        ok = 0;
    }
    if (ok && (!k_cstr(cache_dir, c_cache, sizeof(c_cache)) || c_cache[0] == '\0')) {
        ok = 0;
    }
    if (ok && (!k_cstr(ws_bind, c_ws, sizeof(c_ws)) || c_ws[0] == '\0')) {
        ok = 0;
    }
    if (!ok) {
        k_scrub_mem(c_key, sizeof(c_key));
        return -1;
    }

    SoloistChild *ch = (SoloistChild *)calloc(1, sizeof(SoloistChild));
    if (!ch) {
        k_scrub_mem(c_key, sizeof(c_key));
        return -2;
    }

#ifdef _WIN32
    wchar_t w_exe[4096];
    if (k_utf8_to_wide(c_exe, w_exe, 4096) <= 0) {
        k_scrub_mem(c_key, sizeof(c_key));
        free(ch);
        return -1;
    }

    size_t cmd_cap = 16384;
    wchar_t *w_cmd = (wchar_t *)calloc(cmd_cap, sizeof(wchar_t));
    if (!w_cmd) {
        k_scrub_mem(c_key, sizeof(c_key));
        free(ch);
        return -2;
    }
    int is_pair_mode = (strcmp(c_ws, "--pair") == 0) ? 1 : 0;
    size_t pos = 0;
    int cmd_ok = k_append_quoted_w(w_cmd, cmd_cap, &pos, c_exe) &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, "--device-name") &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, c_dev[0] ? c_dev : "Kometa FM") &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, "--api-key") &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, c_key) &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, "--data-dir") &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, c_data) &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, "--cache-dir") &&
        k_append_quoted_w(w_cmd, cmd_cap, &pos, c_cache);
    if (cmd_ok) {
        if (is_pair_mode) {
            cmd_ok = k_append_quoted_w(w_cmd, cmd_cap, &pos, "--pair");
        } else {
            cmd_ok = k_append_quoted_w(w_cmd, cmd_cap, &pos, "--ws") &&
                k_append_quoted_w(w_cmd, cmd_cap, &pos, c_ws);
        }
    }
    k_scrub_mem(c_key, sizeof(c_key));
    if (!cmd_ok) {
        k_scrub_mem(w_cmd, cmd_cap * sizeof(wchar_t));
        free(w_cmd);
        free(ch);
        return -1;
    }

    SECURITY_ATTRIBUTES sa;
    sa.nLength = sizeof(sa);
    sa.lpSecurityDescriptor = NULL;
    sa.bInheritHandle = TRUE;

    HANDLE hRead = NULL;
    HANDLE hWrite = NULL;
    if (!CreatePipe(&hRead, &hWrite, &sa, 65536)) {
        k_scrub_mem(w_cmd, cmd_cap * sizeof(wchar_t));
        free(w_cmd);
        free(ch);
        return -3;
    }
    (void)SetHandleInformation(hRead, HANDLE_FLAG_INHERIT, 0);

    HANDLE hNul = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, NULL);

    HANDLE hJob = CreateJobObjectW(NULL, NULL);
    if (!hJob) {
        CloseHandle(hRead);
        CloseHandle(hWrite);
        if (hNul != INVALID_HANDLE_VALUE) {
            CloseHandle(hNul);
        }
        k_scrub_mem(w_cmd, cmd_cap * sizeof(wchar_t));
        free(w_cmd);
        free(ch);
        return -3;
    }
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION jeli;
    memset(&jeli, 0, sizeof(jeli));
    jeli.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(hJob, JobObjectExtendedLimitInformation, &jeli, sizeof(jeli))) {
        CloseHandle(hJob);
        CloseHandle(hRead);
        CloseHandle(hWrite);
        if (hNul != INVALID_HANDLE_VALUE) {
            CloseHandle(hNul);
        }
        k_scrub_mem(w_cmd, cmd_cap * sizeof(wchar_t));
        free(w_cmd);
        free(ch);
        return -3;
    }

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = (hNul != INVALID_HANDLE_VALUE) ? hNul : NULL;
    si.hStdOutput = hWrite;
    si.hStdError = hWrite;

    BOOL created = CreateProcessW(
        w_exe,
        w_cmd,
        NULL,
        NULL,
        TRUE,
        CREATE_NO_WINDOW | CREATE_SUSPENDED,
        NULL,
        NULL,
        &si,
        &pi);
    k_scrub_mem(w_cmd, cmd_cap * sizeof(wchar_t));
    free(w_cmd);
    CloseHandle(hWrite);
    if (hNul != INVALID_HANDLE_VALUE) {
        CloseHandle(hNul);
    }

    if (!created) {
        CloseHandle(hJob);
        CloseHandle(hRead);
        free(ch);
        return -4;
    }

    // Defense(job-containment): assigns the suspended child to its kill-on-close Job before resuming.
    // Cost: crashing or killing the host leaves an unsupervised soloist child running on Windows.
    if (!AssignProcessToJobObject(hJob, pi.hProcess)) {
        TerminateProcess(pi.hProcess, 1);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        CloseHandle(hJob);
        CloseHandle(hRead);
        free(ch);
        return -4;
    }
    (void)ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);

    ch->pid = (uint64_t)pi.dwProcessId;
    ch->job = hJob;
    ch->proc = pi.hProcess;
    ch->log_read = hRead;
    *out_handle = (uint64_t)(uintptr_t)ch;
    *out_pid = ch->pid;
    return 0;
#else
    int pfd[2];
    if (pipe(pfd) != 0) {
        k_scrub_mem(c_key, sizeof(c_key));
        free(ch);
        return -3;
    }
    // Defense(fd-leak): sets FD_CLOEXEC and O_NONBLOCK so reads never stall and forks drop pipe fds.
    // Cost: blocking reads stall daemon event ticks or hang EOF after child exit.
    (void)fcntl(pfd[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(pfd[1], F_SETFD, FD_CLOEXEC);
    int fl = fcntl(pfd[0], F_GETFL, 0);
    if (fl >= 0) {
        (void)fcntl(pfd[0], F_SETFL, fl | O_NONBLOCK);
    }

    pid_t pid = fork();
    if (pid < 0) {
        k_scrub_mem(c_key, sizeof(c_key));
        close(pfd[0]);
        close(pfd[1]);
        free(ch);
        return -4;
    }
    if (pid == 0) {
        (void)setpgid(0, 0);
#ifdef __linux__
        (void)prctl(PR_SET_PDEATHSIG, SIGTERM);
#endif
        int null_fd = open("/dev/null", O_RDONLY);
        if (null_fd >= 0) {
            (void)dup2(null_fd, STDIN_FILENO);
            if (null_fd > 2) {
                close(null_fd);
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
        char *argv[12];
        argv[0] = c_exe;
        argv[1] = (char *)"--device-name";
        argv[2] = c_dev[0] ? c_dev : (char *)"Kometa FM";
        argv[3] = (char *)"--api-key";
        argv[4] = c_key;
        argv[5] = (char *)"--data-dir";
        argv[6] = c_data;
        argv[7] = (char *)"--cache-dir";
        argv[8] = c_cache;
        if (strcmp(c_ws, "--pair") == 0) {
            argv[9] = (char *)"--pair";
            argv[10] = NULL;
        } else {
            argv[9] = (char *)"--ws";
            argv[10] = c_ws;
            argv[11] = NULL;
        }
        execv(c_exe, argv);
        _exit(127);
    }

    k_scrub_mem(c_key, sizeof(c_key));
    close(pfd[1]);
    ch->pid = (uint64_t)pid;
    ch->cpid = pid;
    ch->log_fd = pfd[0];
    *out_handle = (uint64_t)(uintptr_t)ch;
    *out_pid = ch->pid;
    return 0;
#endif
}

int32_t soloist_native_poll_exit(uint64_t handle, int32_t *out_code) {
    if (handle == 0 || !out_code) {
        return -1;
    }
    SoloistChild *ch = (SoloistChild *)(uintptr_t)handle;
    if (ch->exited) {
        *out_code = ch->exit_code;
        return 1;
    }

#ifdef _WIN32
    if (!ch->proc) {
        return -1;
    }
    DWORD w = WaitForSingleObject(ch->proc, 0);
    if (w == WAIT_OBJECT_0) {
        DWORD code = 0;
        if (!GetExitCodeProcess(ch->proc, &code)) {
            code = 1;
        }
        ch->exited = 1;
        ch->exit_code = (int32_t)code;
        *out_code = ch->exit_code;
        return 1;
    }
    if (w == WAIT_TIMEOUT) {
        return 0;
    }
    return -1;
#else
    if (ch->cpid <= 0) {
        return -1;
    }
    int st = 0;
    pid_t r = waitpid(ch->cpid, &st, WNOHANG);
    if (r == 0) {
        return 0;
    }
    if (r == ch->cpid) {
        ch->exited = 1;
        if (WIFEXITED(st)) {
            ch->exit_code = (int32_t)WEXITSTATUS(st);
        } else if (WIFSIGNALED(st)) {
            ch->exit_code = (int32_t)(128 + WTERMSIG(st));
        } else {
            ch->exit_code = 1;
        }
        *out_code = ch->exit_code;
        return 1;
    }
    if (errno == ECHILD) {
        ch->exited = 1;
        ch->exit_code = 1;
        *out_code = 1;
        return 1;
    }
    return -1;
#endif
}

int64_t soloist_native_read_log(uint64_t handle, SoloistMut dst) {
    if (handle == 0 || !dst.data || dst.len <= 0) {
        return -1;
    }
    SoloistChild *ch = (SoloistChild *)(uintptr_t)handle;
#ifdef _WIN32
    if (!ch->log_read) {
        return 0;
    }
    DWORD avail = 0;
    if (!PeekNamedPipe(ch->log_read, NULL, 0, NULL, &avail, NULL)) {
        DWORD err = GetLastError();
        if (err == ERROR_BROKEN_PIPE || err == ERROR_PIPE_NOT_CONNECTED) {
            return 0;
        }
        return -1;
    }
    if (avail == 0) {
        return -2;
    }
    DWORD want = avail;
    if ((uint64_t)want > (uint64_t)dst.len) {
        want = (DWORD)dst.len;
    }
    DWORD got = 0;
    if (!ReadFile(ch->log_read, dst.data, want, &got, NULL)) {
        DWORD err = GetLastError();
        if (err == ERROR_BROKEN_PIPE || err == ERROR_HANDLE_EOF) {
            return 0;
        }
        return -1;
    }
    return (int64_t)got;
#else
    if (ch->log_fd < 0) {
        return 0;
    }
    ssize_t n = read(ch->log_fd, dst.data, (size_t)dst.len);
    if (n > 0) {
        return (int64_t)n;
    }
    if (n == 0) {
        return 0;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
        return -2;
    }
    return -1;
#endif
}

void soloist_native_terminate(uint64_t handle) {
    if (handle == 0) {
        return;
    }
    SoloistChild *ch = (SoloistChild *)(uintptr_t)handle;
#ifdef _WIN32
    if (ch->proc) {
        if (!ch->exited) {
            DWORD w = WaitForSingleObject(ch->proc, 0);
            if (w != WAIT_OBJECT_0) {
                (void)TerminateProcess(ch->proc, 1);
                (void)WaitForSingleObject(ch->proc, 200);
            }
        }
        CloseHandle(ch->proc);
        ch->proc = NULL;
    }
    if (ch->job) {
        CloseHandle(ch->job);
        ch->job = NULL;
    }
    if (ch->log_read) {
        CloseHandle(ch->log_read);
        ch->log_read = NULL;
    }
#else
    if (!ch->exited && ch->cpid > 0) {
        (void)kill(-ch->cpid, SIGTERM);
        struct timespec ts;
        ts.tv_sec = 0;
        ts.tv_nsec = 5000000L;
        for (int i = 0; i < 10; i++) {
            int st = 0;
            pid_t r = waitpid(ch->cpid, &st, WNOHANG);
            if (r == ch->cpid || (r < 0 && errno == ECHILD)) {
                ch->exited = 1;
                break;
            }
            (void)nanosleep(&ts, NULL);
        }
        if (!ch->exited) {
            (void)kill(-ch->cpid, SIGKILL);
            int st = 0;
            (void)waitpid(ch->cpid, &st, 0);
            ch->exited = 1;
        }
    }
    if (ch->log_fd >= 0) {
        close(ch->log_fd);
        ch->log_fd = -1;
    }
#endif
    free(ch);
}

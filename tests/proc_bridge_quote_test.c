// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

#ifdef _WIN32
#include "../ipc/shim/proc_bridge.c"
#include <shellapi.h>

static int check_case(const char *input, const wchar_t *expected_quoted, const wchar_t *expected_argv) {
    wchar_t buf[512];
    size_t pos = 0;
    buf[0] = L'\0';
    if (!k_append_utf8_quoted(buf, 512, &pos, input)) {
        fprintf(stderr, "FAIL: k_append_utf8_quoted returned 0 for input=%s\n", input);
        return 0;
    }
    if (wcscmp(buf, expected_quoted) != 0) {
        fwprintf(stderr, L"FAIL: quoted mismatch for %hs: got [%ls] want [%ls]\n", input, buf, expected_quoted);
        return 0;
    }
    wchar_t full[600];
    swprintf(full, 600, L"prog %ls", buf);
    int argc = 0;
    LPWSTR *argv = CommandLineToArgvW(full, &argc);
    if (!argv || argc != 2 || wcscmp(argv[1], expected_argv) != 0) {
        fwprintf(stderr, L"FAIL: argv mismatch for %hs: argc=%d got [%ls] want [%ls]\n",
                 input, argc, (argv && argc > 1) ? argv[1] : L"(null)", expected_argv);
        if (argv) {
            LocalFree(argv);
        }
        return 0;
    }
    LocalFree(argv);
    return 1;
}

int main(void) {
    int ok = 1;
    ok &= check_case("a\\b", L"\"a\\b\"", L"a\\b");
    ok &= check_case("a\\\"b", L"\"a\\\\\\\"b\"", L"a\\\"b");
    ok &= check_case("a\\\\b\\", L"\"a\\\\b\\\\\"", L"a\\\\b\\");
    ok &= check_case("\\", L"\"\\\\\"", L"\\");
    ok &= check_case("a\\\\\"b", L"\"a\\\\\\\\\\\"b\"", L"a\\\\\"b");
    ok &= check_case("\"", L"\"\\\"\"", L"\"");
    ok &= check_case("plain", L"\"plain\"", L"plain");
    ok &= check_case("", L"\"\"", L"");

    wchar_t multi[256];
    size_t pos = 0;
    wcscpy(multi, L"prog");
    pos = 4;
    if (!k_append_utf8_quoted(multi, 256, &pos, "C:\\dir with space\\")
        || !k_append_utf8_quoted(multi, 256, &pos, "arg\\\"1")) {
        fprintf(stderr, "FAIL: multi append\n");
        return 1;
    }
    int argc = 0;
    LPWSTR *argv = CommandLineToArgvW(multi, &argc);
    if (!argv || argc != 3
        || wcscmp(argv[1], L"C:\\dir with space\\") != 0
        || wcscmp(argv[2], L"arg\\\"1") != 0) {
        fprintf(stderr, "FAIL: multi argv round-trip\n");
        if (argv) {
            LocalFree(argv);
        }
        return 1;
    }
    LocalFree(argv);

    wchar_t tiny[6];
    size_t tpos = 0;
    tiny[0] = L'\0';
    if (k_append_utf8_quoted(tiny, 6, &tpos, "a\\\\") || tpos != 0) {
        fprintf(stderr, "FAIL: tiny buffer should reject without advancing pos\n");
        return 1;
    }

    if (!ok) {
        return 1;
    }
    printf("proc_bridge quoting tests ok\n");
    return 0;
}
#else
int main(void) {
    printf("proc_bridge quoting tests skipped (non-Windows)\n");
    return 0;
}
#endif

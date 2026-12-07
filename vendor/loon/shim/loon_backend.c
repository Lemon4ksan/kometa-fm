// SPDX-License-Identifier: MIT
// Cross-platform C11 native terminal & interrupt backend for vendored Loon.

#ifndef _WIN32
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <stdint.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#endif

typedef struct {
    const uint8_t *data;
    int64_t        len;
} LoonRoSlice;

typedef struct {
    uint8_t *data;
    int64_t  len;
} LoonMutSlice;

_Static_assert(sizeof(LoonRoSlice) == 16, "Goose ro slice ABI mismatch");
_Static_assert(sizeof(LoonMutSlice) == 16, "Goose mut slice ABI mismatch");

enum {
    LOON_IN_DATA    = 0,
    LOON_IN_TIMEOUT = 1,
    LOON_IN_RESIZED = 2,
    LOON_IN_CLOSED  = 3,
    LOON_IN_ERROR   = 4,
};

static int32_t g_irq_depth = 0;
static volatile int32_t g_irq_pending = 0;
static int32_t g_irq_reported = 0;

static int l_buf_push(uint8_t *dst, int64_t cap, int64_t *len, uint8_t b) {
    if (*len >= cap) return 0;
    dst[(*len)++] = b;
    return 1;
}

static void l_buf_append(uint8_t *dst, int64_t cap, int64_t *len, const char *s) {
    size_t n = strlen(s);
    for (size_t i = 0; i < n && *len < cap; i++) {
        dst[(*len)++] = (uint8_t)s[i];
    }
}

static void l_buf_fmt(uint8_t *dst, int64_t cap, int64_t *len, const char *fmt, ...) {
    char tmp[64];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    if (n > 0) {
        for (int i = 0; i < n && *len < cap; i++) {
            dst[(*len)++] = (uint8_t)tmp[i];
        }
    }
}

static void l_push_utf8(uint8_t *dst, int64_t cap, int64_t *len, uint32_t cp) {
    if (cp < 0x80) {
        l_buf_push(dst, cap, len, (uint8_t)cp);
    } else if (cp < 0x800) {
        l_buf_push(dst, cap, len, (uint8_t)(0xC0 | (cp >> 6)));
        l_buf_push(dst, cap, len, (uint8_t)(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        l_buf_push(dst, cap, len, (uint8_t)(0xE0 | (cp >> 12)));
        l_buf_push(dst, cap, len, (uint8_t)(0x80 | ((cp >> 6) & 0x3F)));
        l_buf_push(dst, cap, len, (uint8_t)(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
        l_buf_push(dst, cap, len, (uint8_t)(0xF0 | (cp >> 18)));
        l_buf_push(dst, cap, len, (uint8_t)(0x80 | ((cp >> 12) & 0x3F)));
        l_buf_push(dst, cap, len, (uint8_t)(0x80 | ((cp >> 6) & 0x3F)));
        l_buf_push(dst, cap, len, (uint8_t)(0x80 | (cp & 0x3F)));
    }
}

static void l_record_irq(int32_t kind) {
    if (kind >= 1 && kind <= 4 && g_irq_pending == 0) {
        g_irq_pending = kind;
    }
}

#ifdef _WIN32

static int      g_win_active = 0;
static HANDLE   g_win_in = INVALID_HANDLE_VALUE;
static HANDLE   g_win_out = INVALID_HANDLE_VALUE;
static DWORD    g_win_in_mode = 0;
static DWORD    g_win_out_mode = 0;
static int32_t  g_win_mouse_mode = 0;
static int32_t  g_win_focus = 0;
static int32_t  g_win_ext = 0;
static int32_t  g_win_last_w = 0;
static int32_t  g_win_last_h = 0;
static uint16_t g_win_surrogate = 0;
static uint32_t g_win_buttons = 0;

static BOOL WINAPI l_win_ctrl_handler(DWORD ctrl) {
    if (ctrl == CTRL_C_EVENT) { l_record_irq(1); return TRUE; }
    if (ctrl == CTRL_BREAK_EVENT) { l_record_irq(4); return TRUE; }
    if (ctrl == CTRL_CLOSE_EVENT) { l_record_irq(3); return TRUE; }
    if (ctrl == CTRL_LOGOFF_EVENT || ctrl == CTRL_SHUTDOWN_EVENT) { l_record_irq(2); return TRUE; }
    return FALSE;
}

int32_t loon_interrupt_trap(void) {
    if (g_irq_depth == 0) {
        g_irq_pending = 0;
        g_irq_reported = 0;
        SetConsoleCtrlHandler(l_win_ctrl_handler, TRUE);
    }
    g_irq_depth++;
    return 1;
}

void loon_interrupt_release(void) {
    if (g_irq_depth <= 0) return;
    g_irq_depth--;
    if (g_irq_depth == 0) SetConsoleCtrlHandler(l_win_ctrl_handler, FALSE);
}

int32_t loon_interrupt_pending(void) { return g_irq_pending; }

int32_t loon_interrupt_take(void) {
    int32_t p = g_irq_pending;
    if (p == 0 || g_irq_reported != 0) return 0;
    g_irq_reported = p;
    return p;
}

void loon_interrupt_clear(void) {
    g_irq_pending = 0;
    g_irq_reported = 0;
}

void loon_interrupt_request(int32_t kind) { l_record_irq(kind); }

int32_t loon_backend_color_default(void) { return 3; }

static int l_win_size(HANDLE h, int32_t *ow, int32_t *oh) {
    CONSOLE_SCREEN_BUFFER_INFO csbi;
    if (!GetConsoleScreenBufferInfo(h, &csbi)) return 0;
    int32_t w = (int32_t)csbi.srWindow.Right - (int32_t)csbi.srWindow.Left + 1;
    int32_t hgt = (int32_t)csbi.srWindow.Bottom - (int32_t)csbi.srWindow.Top + 1;
    if (w <= 0 || hgt <= 0) return 0;
    *ow = w;
    *oh = hgt;
    return 1;
}

int32_t loon_backend_open(
    int32_t *out_w, int32_t *out_h,
    int32_t mouse, int32_t focus, int32_t ext_keys, int32_t all_keys
) {
    if (g_win_active) return 0;
    HANDLE hin = GetStdHandle(STD_INPUT_HANDLE);
    HANDLE hout = GetStdHandle(STD_OUTPUT_HANDLE);
    DWORD imode = 0, omode = 0;
    if (!GetConsoleMode(hin, &imode) || !GetConsoleMode(hout, &omode)) return 0;
    int32_t w = 0, h = 0;
    if (!l_win_size(hout, &w, &h)) return 0;
    DWORD raw_in = (imode & ~(DWORD)0x257u) | 0x88u;
    if (mouse != 0) raw_in |= ENABLE_MOUSE_INPUT;
    if (!SetConsoleMode(hin, raw_in)) return 0;
    if (!SetConsoleMode(hout, omode | ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING)) {
        SetConsoleMode(hin, imode);
        return 0;
    }
    fflush(stdout);
    g_win_active = 1;
    g_win_in = hin;
    g_win_out = hout;
    g_win_in_mode = imode;
    g_win_out_mode = omode;
    g_win_mouse_mode = mouse;
    g_win_focus = focus;
    g_win_ext = (ext_keys || all_keys) ? 1 : 0;
    g_win_last_w = w;
    g_win_last_h = h;
    g_win_surrogate = 0;
    g_win_buttons = 0;
    *out_w = w;
    *out_h = h;
    return 1;
}

int32_t loon_backend_close(void) {
    if (!g_win_active) return 1;
    BOOL a = SetConsoleMode(g_win_in, g_win_in_mode);
    BOOL b = SetConsoleMode(g_win_out, g_win_out_mode);
    g_win_active = 0;
    g_win_surrogate = 0;
    return (a && b) ? 1 : 0;
}

int32_t loon_backend_write(LoonRoSlice bytes) {
    if (!g_win_active || bytes.len < 0) return 0;
    if (bytes.len == 0) return 1;
    if (!bytes.data) return 0;
    int wlen = MultiByteToWideChar(CP_UTF8, 0, (const char *)bytes.data, (int)bytes.len, NULL, 0);
    if (wlen <= 0) {
        DWORD wr = 0;
        return WriteFile(g_win_out, bytes.data, (DWORD)bytes.len, &wr, NULL) ? 1 : 0;
    }
    wchar_t stack_buf[4096];
    wchar_t *wbuf = (wlen <= 4096) ? stack_buf : (wchar_t *)malloc((size_t)wlen * sizeof(wchar_t));
    if (!wbuf) return 0;
    int conv = MultiByteToWideChar(CP_UTF8, 0, (const char *)bytes.data, (int)bytes.len, wbuf, wlen);
    int ok = 1;
    int at = 0;
    while (ok && at < conv) {
        int chunk = conv - at;
        if (chunk > 8192) chunk = 8192;
        if (at + chunk < conv && wbuf[at + chunk - 1] >= 0xD800 && wbuf[at + chunk - 1] <= 0xDBFF) chunk--;
        DWORD written = 0;
        if (!WriteConsoleW(g_win_out, wbuf + at, (DWORD)chunk, &written, NULL) || written == 0) ok = 0;
        at += (int)written;
    }
    if (wbuf != stack_buf) free(wbuf);
    return ok;
}

static int32_t l_win_mods(DWORD ctrl) {
    return ((ctrl & SHIFT_PRESSED) ? 1 : 0)
         | ((ctrl & (RIGHT_ALT_PRESSED | LEFT_ALT_PRESSED)) ? 2 : 0)
         | ((ctrl & (RIGHT_CTRL_PRESSED | LEFT_CTRL_PRESSED)) ? 4 : 0);
}

static uint32_t l_win_base_latin(uint16_t vk, int shift) {
    if (vk >= 'A' && vk <= 'Z') {
        return shift ? (uint32_t)vk : (uint32_t)(vk + ('a' - 'A'));
    }
    if (!shift && vk >= '0' && vk <= '9') {
        return (uint32_t)vk;
    }
    switch (vk) {
        case 0xBA: return shift ? ':' : ';';
        case 0xBB: return shift ? '+' : '=';
        case 0xBC: return shift ? '<' : ',';
        case 0xBD: return shift ? '_' : '-';
        case 0xBE: return shift ? '>' : '.';
        case 0xBF: return shift ? '?' : '/';
        case 0xC0: return shift ? '~' : '`';
        case 0xDB: return shift ? '{' : '[';
        case 0xDC: return shift ? '|' : '\\';
        case 0xDD: return shift ? '}' : ']';
        case 0xDE: return shift ? '"' : '\'';
        default: return 0;
    }
}

static void l_win_emit_ext_key(const KEY_EVENT_RECORD *ke, int64_t param, uint8_t fin, uint8_t *dst, int64_t cap, int64_t *len) {
    int rep = ke->wRepeatCount;
    if (rep < 1) rep = 1;
    if (rep > 256) rep = 256;
    int mod = l_win_mods(ke->dwControlKeyState) + 1;
    for (int i = 0; i < rep; i++) {
        if (!ke->bKeyDown) {
            l_buf_fmt(dst, cap, len, "\x1b[%lld;%d:3%c", (long long)param, mod, (char)fin);
        } else if (i > 0) {
            l_buf_fmt(dst, cap, len, "\x1b[%lld;%d:2%c", (long long)param, mod, (char)fin);
        } else {
            l_buf_fmt(dst, cap, len, "\x1b[%lld;%d%c", (long long)param, mod, (char)fin);
        }
    }
}

static uint32_t l_win_decode_code(const KEY_EVENT_RECORD *ke) {
    uint16_t unit = (uint16_t)ke->uChar.UnicodeChar;
    if (unit >= 0xD800 && unit <= 0xDBFF) {
        if (g_win_surrogate != 0) return 0xFFFDu;
        g_win_surrogate = unit;
        return 0;
    }
    uint32_t code = unit;
    if (g_win_surrogate != 0) {
        if (unit >= 0xDC00 && unit <= 0xDFFF) {
            code = 0x10000u + (((uint32_t)g_win_surrogate - 0xD800u) << 10) + ((uint32_t)unit - 0xDC00u);
        } else {
            code = 0xFFFDu;
        }
        g_win_surrogate = 0;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
        code = 0xFFFDu;
    }
    return code;
}

static void l_win_handle_key(const KEY_EVENT_RECORD *ke, uint8_t *dst, int64_t cap, int64_t *len) {
    if (!ke->bKeyDown && !g_win_ext) return;
    uint32_t code = l_win_decode_code(ke);
    int rep = ke->wRepeatCount;
    if (rep < 1) rep = 1;
    if (rep > 256) rep = 256;
    int mod_bits = l_win_mods(ke->dwControlKeyState);
    uint32_t base = l_win_base_latin(ke->wVirtualKeyCode, (mod_bits & 1) != 0);

    if (code != 0) {
        if (g_win_ext) {
            if ((mod_bits & 4) != 0 && code >= 1 && code <= 26 && code != 8 && code != 9 && code != 13) {
                code += ('a' - 1);
            }
            l_win_emit_ext_key(ke, (int64_t)code, 'u', dst, cap, len);
            return;
        }
        if (code >= 0x80 && base >= 0x20 && base < 0x7F && base != code) {
            for (int i = 0; i < rep; i++) {
                l_buf_fmt(dst, cap, len, "\x1b[%u::%u;%du", (unsigned)code, (unsigned)base, mod_bits + 1);
            }
            return;
        }
        for (int i = 0; i < rep; i++) l_push_utf8(dst, cap, len, code);
        return;
    }
    if ((mod_bits & 6) != 0 && base >= 0x20 && base < 0x7F) {
        for (int i = 0; i < rep; i++) {
            l_buf_fmt(dst, cap, len, "\x1b[%u::%u;%du", (unsigned)base, (unsigned)base, mod_bits + 1);
        }
        return;
    }
    uint8_t d = 0;
    int p = 0;
    switch (ke->wVirtualKeyCode) {
        case 0x23: d = 'F'; break; case 0x24: d = 'H'; break;
        case 0x25: d = 'D'; break; case 0x26: d = 'A'; break;
        case 0x27: d = 'C'; break; case 0x28: d = 'B'; break;
        case 0x70: d = 'P'; break; case 0x71: d = 'Q'; break;
        case 0x72: d = 'R'; break; case 0x73: d = 'S'; break;
        case 0x21: p = 5; break; case 0x22: p = 6; break;
        case 0x2D: p = 2; break; case 0x2E: p = 3; break;
        case 0x74: p = 15; break; case 0x75: p = 17; break;
        case 0x76: p = 18; break; case 0x77: p = 19; break;
        case 0x78: p = 20; break; case 0x79: p = 21; break;
        case 0x7A: p = 23; break; case 0x7B: p = 24; break;
        default: break;
    }
    if (g_win_ext) {
        if (d) l_win_emit_ext_key(ke, 1, d, dst, cap, len);
        else if (p) l_win_emit_ext_key(ke, p, '~', dst, cap, len);
        return;
    }
    int mod = l_win_mods(ke->dwControlKeyState);
    if (d) {
        for (int i = 0; i < rep; i++) {
            if (mod != 0) l_buf_fmt(dst, cap, len, "\x1b[1;%d%c", mod + 1, (char)d);
            else if (d >= 'P' && d <= 'S') l_buf_fmt(dst, cap, len, "\x1bO%c", (char)d);
            else l_buf_fmt(dst, cap, len, "\x1b[%c", (char)d);
        }
    } else if (p) {
        for (int i = 0; i < rep; i++) {
            if (mod != 0) l_buf_fmt(dst, cap, len, "\x1b[%d;%d~", p, mod + 1);
            else l_buf_fmt(dst, cap, len, "\x1b[%d~", p);
        }
    }
}

static void l_win_handle_mouse(const MOUSE_EVENT_RECORD *me, uint8_t *dst, int64_t cap, int64_t *len) {
    if (g_win_mouse_mode == 0) return;
    uint32_t btns = me->dwButtonState & 7u;
    uint32_t prev = g_win_buttons;
    g_win_buttons = btns;
    CONSOLE_SCREEN_BUFFER_INFO csbi;
    if (!GetConsoleScreenBufferInfo(g_win_out, &csbi)) return;
    int32_t x = (int32_t)me->dwMousePosition.X - (int32_t)csbi.srWindow.Left + 1;
    int32_t y = (int32_t)me->dwMousePosition.Y - (int32_t)csbi.srWindow.Top + 1;
    if (x < 1 || y < 1) return;
    int32_t mods = l_win_mods(me->dwControlKeyState) << 2;
    static const uint32_t masks[3] = { 1u, 4u, 2u };
    if (me->dwEventFlags == MOUSE_WHEELED || me->dwEventFlags == MOUSE_HWHEELED) {
        int neg = ((int16_t)(me->dwButtonState >> 16)) < 0;
        int wheel = (me->dwEventFlags == MOUSE_WHEELED) ? (neg ? 65 : 64) : (neg ? 66 : 67);
        l_buf_fmt(dst, cap, len, "\x1b[<%d;%d;%dM", (int)(wheel | mods), (int)x, (int)y);
    } else if (me->dwEventFlags == MOUSE_MOVED) {
        if (g_win_mouse_mode == 3 || (g_win_mouse_mode == 2 && btns != 0)) {
            int btn = 3;
            for (int i = 0; i < 3; i++) { if (btns & masks[i]) { btn = i; break; } }
            l_buf_fmt(dst, cap, len, "\x1b[<%d;%d;%dM", (int)(btn | 32 | mods), (int)x, (int)y);
        }
    } else {
        for (int i = 0; i < 3; i++) {
            if ((prev ^ btns) & masks[i]) {
                char endc = (btns & masks[i]) ? 'M' : 'm';
                l_buf_fmt(dst, cap, len, "\x1b[<%d;%d;%d%c", (int)(i | mods), (int)x, (int)y, endc);
            }
        }
    }
}

int32_t loon_backend_resize(int32_t *out_w, int32_t *out_h) {
    if (!g_win_active) return 0;
    int32_t w = 0, h = 0;
    if (!l_win_size(g_win_out, &w, &h)) return 0;
    *out_w = w;
    *out_h = h;
    if (w == g_win_last_w && h == g_win_last_h) return 0;
    g_win_last_w = w;
    g_win_last_h = h;
    return 1;
}

static int l_win_is_modifier_vk(uint16_t vk) {
    return (vk >= 0x10 && vk <= 0x14) || vk == 0x5B || vk == 0x5C
        || vk == 0x90 || vk == 0x91 || (vk >= 0xA0 && vk <= 0xA5);
}

int64_t loon_backend_input(LoonMutSlice bytes, int32_t timeout_ms, int32_t *out_kind, int32_t *out_w, int32_t *out_h) {
    *out_kind = LOON_IN_TIMEOUT;
    *out_w = g_win_last_w;
    *out_h = g_win_last_h;
    if (!g_win_active || !bytes.data || bytes.len <= 0) {
        *out_kind = LOON_IN_CLOSED;
        return 0;
    }
    int64_t len = 0;
    ULONGLONG start = GetTickCount64();
    DWORD budget = (timeout_ms > 0) ? (DWORD)timeout_ms : 0u;
    for (int iter = 0; iter < 256; iter++) {
        ULONGLONG elapsed = GetTickCount64() - start;
        DWORD wait_ms = (elapsed >= budget) ? 0u : (DWORD)(budget - elapsed);
        DWORD st = WaitForSingleObject(g_win_in, wait_ms);
        if (st == WAIT_TIMEOUT) { *out_kind = LOON_IN_TIMEOUT; return 0; }
        if (st != WAIT_OBJECT_0) { *out_kind = LOON_IN_ERROR; return 0; }
        INPUT_RECORD rec;
        DWORD nread = 0;
        if (!ReadConsoleInputW(g_win_in, &rec, 1, &nread)) { *out_kind = LOON_IN_ERROR; return 0; }
        if (nread == 0) { *out_kind = LOON_IN_CLOSED; return 0; }
        if (rec.EventType == WINDOW_BUFFER_SIZE_EVENT) {
            if (loon_backend_resize(out_w, out_h)) { *out_kind = LOON_IN_RESIZED; return 0; }
        } else if (rec.EventType == KEY_EVENT) {
            uint16_t u0 = (uint16_t)rec.Event.KeyEvent.uChar.UnicodeChar;
            DWORD m0 = rec.Event.KeyEvent.dwControlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED | LEFT_ALT_PRESSED | RIGHT_ALT_PRESSED);
            int can_start = !g_win_ext && rec.Event.KeyEvent.bKeyDown && (m0 == 0)
                         && (u0 == '"' || u0 == '\'' || u0 == '\\' || u0 == '/' || u0 == '.' ||
                             (u0 >= 'a' && u0 <= 'z') || (u0 >= 'A' && u0 <= 'Z') || u0 >= 0x80);
            if (can_start) {
                KEY_EVENT_RECORD small_recs[4];
                small_recs[0] = rec.Event.KeyEvent;
                int burst = 1;
                int all_same = 1;
                l_push_utf8(bytes.data, bytes.len, &len, (uint32_t)u0);
                for (int b = 0; b < 2048; b++) {
                    DWORD avail = 0;
                    if (!GetNumberOfConsoleInputEvents(g_win_in, &avail) || avail == 0) {
                        if (WaitForSingleObject(g_win_in, 16) != WAIT_OBJECT_0) break;
                        if (!GetNumberOfConsoleInputEvents(g_win_in, &avail) || avail == 0) break;
                    }
                    INPUT_RECORD nxt;
                    DWORD pn = 0;
                    if (!PeekConsoleInputW(g_win_in, &nxt, 1, &pn) || pn == 0) break;
                    if (nxt.EventType == MENU_EVENT || (nxt.EventType == FOCUS_EVENT && !g_win_focus)) {
                        (void)ReadConsoleInputW(g_win_in, &nxt, 1, &pn);
                        continue;
                    }
                    if (nxt.EventType != KEY_EVENT) break;
                    if (!nxt.Event.KeyEvent.bKeyDown) {
                        (void)ReadConsoleInputW(g_win_in, &nxt, 1, &pn);
                        continue;
                    }
                    uint16_t uk = (uint16_t)nxt.Event.KeyEvent.uChar.UnicodeChar;
                    if (uk == 0 && l_win_is_modifier_vk(nxt.Event.KeyEvent.wVirtualKeyCode)) {
                        (void)ReadConsoleInputW(g_win_in, &nxt, 1, &pn);
                        continue;
                    }
                    DWORD mk = nxt.Event.KeyEvent.dwControlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED | LEFT_ALT_PRESSED | RIGHT_ALT_PRESSED);
                    int printable = (uk >= 0x20 && uk != 0x7F) || ((uk == '\r' || uk == '\n' || uk == '\t') && avail > 1);
                    if (mk != 0 || !printable || len + 24 >= bytes.len) break;
                    (void)ReadConsoleInputW(g_win_in, &nxt, 1, &pn);
                    if (burst < 4) small_recs[burst] = nxt.Event.KeyEvent;
                    uint32_t dc = l_win_decode_code(&nxt.Event.KeyEvent);
                    if (dc != 0) l_push_utf8(bytes.data, bytes.len, &len, dc);
                    if (uk != u0) all_same = 0;
                    burst++;
                }
                if (burst >= 4 && !all_same && len + 12 <= bytes.len) {
                    memmove(bytes.data + 6, bytes.data, (size_t)len);
                    memcpy(bytes.data, "\x1b[200~", 6);
                    memcpy(bytes.data + 6 + len, "\x1b[201~", 6);
                    len += 12;
                } else {
                    len = 0;
                    g_win_surrogate = 0;
                    for (int k = 0; k < burst && k < 4; k++) {
                        l_win_handle_key(&small_recs[k], bytes.data, bytes.len, &len);
                    }
                }
            } else {
                l_win_handle_key(&rec.Event.KeyEvent, bytes.data, bytes.len, &len);
            }
        } else if (rec.EventType == MOUSE_EVENT) {
            l_win_handle_mouse(&rec.Event.MouseEvent, bytes.data, bytes.len, &len);
        } else if (rec.EventType == FOCUS_EVENT && g_win_focus) {
            l_buf_append(bytes.data, bytes.len, &len, rec.Event.FocusEvent.bSetFocus ? "\x1b[I" : "\x1b[O");
        }
        if (len > 0) { *out_kind = LOON_IN_DATA; return len; }
    }
    return 0;
}

int32_t loon_backend_set_input(int32_t mouse, int32_t focus, int32_t ext_keys, int32_t all_keys) {
    if (!g_win_active) return 0;
    DWORD mode = 0;
    if (!GetConsoleMode(g_win_in, &mode)) return 0;
    if (mouse != 0) mode |= ENABLE_MOUSE_INPUT; else mode &= ~ENABLE_MOUSE_INPUT;
    if (!SetConsoleMode(g_win_in, mode)) return 0;
    g_win_mouse_mode = mouse;
    g_win_focus = focus;
    g_win_ext = (ext_keys || all_keys) ? 1 : 0;
    return 1;
}

int32_t loon_backend_queries(void) { return 0; }

int32_t loon_backend_process(LoonRoSlice exe, LoonRoSlice packed, LoonRoSlice recovery) {
    (void)exe; (void)packed; (void)recovery;
    return 127;
}

#else

static int g_posix_active = 0;
static struct termios g_posix_saved;
static sigset_t g_irq_saved_mask;
static int g_posix_sig_blocking = 0;
static int32_t g_posix_last_w = 0;
static int32_t g_posix_last_h = 0;
static int32_t g_posix_mouse = 0;
static int32_t g_posix_focus = 0;
static int32_t g_posix_ext = 0;
static int32_t g_posix_all = 0;

static sigset_t l_posix_sigset(void) {
    sigset_t s;
    sigemptyset(&s);
    sigaddset(&s, SIGINT);
    sigaddset(&s, SIGTERM);
    sigaddset(&s, SIGHUP);
    return s;
}

static void l_posix_poll_signals(void) {
    if (g_irq_pending != 0 || !g_posix_sig_blocking) return;
    sigset_t pend;
    if (sigpending(&pend) != 0) return;
    static const int sigs[3] = { SIGINT, SIGTERM, SIGHUP };
    for (int i = 0; i < 3; i++) {
        if (sigismember(&pend, sigs[i]) == 1) {
            sigset_t one;
            int out_sig = 0;
            sigemptyset(&one);
            sigaddset(&one, sigs[i]);
            sigwait(&one, &out_sig);
            l_record_irq(i + 1);
            return;
        }
    }
}

static void l_posix_settle(void) {
    if (g_irq_depth <= 0 && g_posix_sig_blocking) {
        sigprocmask(SIG_SETMASK, &g_irq_saved_mask, NULL);
        g_posix_sig_blocking = 0;
    }
}

int32_t loon_interrupt_trap(void) {
    if (g_irq_depth == 0) {
        g_irq_pending = 0;
        g_irq_reported = 0;
        sigset_t blk = l_posix_sigset();
        if (sigprocmask(SIG_BLOCK, &blk, &g_irq_saved_mask) != 0) return 0;
        g_posix_sig_blocking = 1;
    }
    g_irq_depth++;
    return 1;
}

void loon_interrupt_release(void) {
    if (g_irq_depth <= 0) return;
    g_irq_depth--;
    l_posix_settle();
}

int32_t loon_interrupt_pending(void) { l_posix_poll_signals(); return g_irq_pending; }

int32_t loon_interrupt_take(void) {
    l_posix_poll_signals();
    int32_t p = g_irq_pending;
    if (p == 0 || g_irq_reported != 0) return 0;
    g_irq_reported = p;
    return p;
}

void loon_interrupt_clear(void) {
    l_posix_poll_signals();
    if (g_posix_sig_blocking) {
        sigset_t blk = l_posix_sigset();
        sigset_t pend;
        if (sigpending(&pend) == 0) {
            int sig = 0;
            if (sigismember(&pend, SIGINT) == 1) { sigset_t o; sigemptyset(&o); sigaddset(&o, SIGINT); sigwait(&o, &sig); }
            if (sigismember(&pend, SIGTERM) == 1) { sigset_t o; sigemptyset(&o); sigaddset(&o, SIGTERM); sigwait(&o, &sig); }
            if (sigismember(&pend, SIGHUP) == 1) { sigset_t o; sigemptyset(&o); sigaddset(&o, SIGHUP); sigwait(&o, &sig); }
        }
        (void)blk;
    }
    g_irq_pending = 0;
    g_irq_reported = 0;
}

void loon_interrupt_request(int32_t kind) { l_record_irq(kind); }

int32_t loon_backend_color_default(void) { return 1; }

static int l_posix_size(int32_t *ow, int32_t *oh) {
    struct winsize ws;
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) != 0 || ws.ws_col <= 0 || ws.ws_row <= 0) return 0;
    *ow = (int32_t)ws.ws_col;
    *oh = (int32_t)ws.ws_row;
    return 1;
}

static int l_posix_emit_modes(int32_t m, int32_t f, int32_t ek, int32_t ak, int enable) {
    char buf[128];
    int64_t len = 0;
    char sfx = enable ? 'h' : 'l';
    if (m != 0) {
        int code = (m == 2) ? 1002 : (m == 3 ? 1003 : 1000);
        l_buf_fmt((uint8_t *)buf, (int64_t)sizeof(buf), &len, "\x1b[?1006%c\x1b[?%d%c", sfx, code, sfx);
    }
    if (f) l_buf_fmt((uint8_t *)buf, (int64_t)sizeof(buf), &len, "\x1b[?1004%c", sfx);
    l_buf_fmt((uint8_t *)buf, (int64_t)sizeof(buf), &len, "\x1b[?2004%c", sfx);
    if (ek || ak) {
        const char *k = !enable ? "\x1b[<u" : (ak ? "\x1b[>27u" : "\x1b[>3u");
        l_buf_append((uint8_t *)buf, (int64_t)sizeof(buf), &len, k);
    }
    int64_t at = 0;
    while (at < len) {
        ssize_t n = write(STDOUT_FILENO, buf + at, (size_t)(len - at));
        if (n < 0) { if (errno == EINTR) continue; return 0; }
        at += (int64_t)n;
    }
    return 1;
}

int32_t loon_backend_open(int32_t *out_w, int32_t *out_h, int32_t m, int32_t f, int32_t ek, int32_t ak) {
    if (g_posix_active || !isatty(STDIN_FILENO) || !isatty(STDOUT_FILENO)) return 0;
    if (tcgetattr(STDIN_FILENO, &g_posix_saved) != 0) return 0;
    struct termios raw = g_posix_saved;
    cfmakeraw(&raw);
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0) return 0;
    int32_t w = 80, h = 24;
    (void)l_posix_size(&w, &h);
    g_posix_active = 1;
    g_posix_last_w = w;
    g_posix_last_h = h;
    g_posix_mouse = m;
    g_posix_focus = f;
    g_posix_ext = ek;
    g_posix_all = ak;
    (void)l_posix_emit_modes(m, f, ek, ak, 1);
    *out_w = w;
    *out_h = h;
    return 1;
}

int32_t loon_backend_close(void) {
    if (!g_posix_active) return 1;
    int sent = l_posix_emit_modes(g_posix_mouse, g_posix_focus, g_posix_ext, g_posix_all, 0);
    int ok = (tcsetattr(STDIN_FILENO, TCSADRAIN, &g_posix_saved) == 0);
    g_posix_active = 0;
    return (sent && ok) ? 1 : 0;
}

int32_t loon_backend_write(LoonRoSlice bytes) {
    if (!g_posix_active || bytes.len < 0) return 0;
    int64_t at = 0;
    while (at < bytes.len) {
        ssize_t n = write(STDOUT_FILENO, bytes.data + at, (size_t)(bytes.len - at));
        if (n < 0) { if (errno == EINTR) continue; return 0; }
        at += (int64_t)n;
    }
    return 1;
}

int32_t loon_backend_resize(int32_t *out_w, int32_t *out_h) {
    if (!g_posix_active) return 0;
    int32_t w = 0, h = 0;
    if (!l_posix_size(&w, &h)) return 0;
    *out_w = w;
    *out_h = h;
    if (w == g_posix_last_w && h == g_posix_last_h) return 0;
    g_posix_last_w = w;
    g_posix_last_h = h;
    return 1;
}

int64_t loon_backend_input(LoonMutSlice bytes, int32_t timeout_ms, int32_t *out_kind, int32_t *out_w, int32_t *out_h) {
    *out_kind = LOON_IN_TIMEOUT;
    *out_w = g_posix_last_w;
    *out_h = g_posix_last_h;
    if (!g_posix_active || !bytes.data || bytes.len <= 0) { *out_kind = LOON_IN_CLOSED; return 0; }
    if (loon_backend_resize(out_w, out_h)) { *out_kind = LOON_IN_RESIZED; return 0; }
    fd_set rfds;
    FD_ZERO(&rfds);
    FD_SET(STDIN_FILENO, &rfds);
    struct timeval tv;
    int ms = timeout_ms > 0 ? timeout_ms : 0;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    int rc = select(STDIN_FILENO + 1, &rfds, NULL, NULL, &tv);
    l_posix_poll_signals();
    if (rc < 0) {
        *out_kind = (errno == EINTR) ? LOON_IN_TIMEOUT : LOON_IN_ERROR;
        return 0;
    }
    if (rc == 0) { *out_kind = LOON_IN_TIMEOUT; return 0; }
    ssize_t n = read(STDIN_FILENO, bytes.data, (size_t)bytes.len);
    if (n < 0) { *out_kind = LOON_IN_ERROR; return 0; }
    if (n == 0) { *out_kind = LOON_IN_CLOSED; return 0; }
    *out_kind = LOON_IN_DATA;
    return (int64_t)n;
}

int32_t loon_backend_set_input(int32_t m, int32_t f, int32_t ek, int32_t ak) {
    if (!g_posix_active) return 0;
    int ok = l_posix_emit_modes(g_posix_mouse, g_posix_focus, g_posix_ext, g_posix_all, 0);
    g_posix_mouse = m;
    g_posix_focus = f;
    g_posix_ext = ek;
    g_posix_all = ak;
    if (!l_posix_emit_modes(m, f, ek, ak, 1)) ok = 0;
    return ok ? 1 : 0;
}

int32_t loon_backend_queries(void) { return (isatty(STDIN_FILENO) && isatty(STDOUT_FILENO)) ? 1 : 0; }

int32_t loon_backend_process(LoonRoSlice exe, LoonRoSlice packed, LoonRoSlice recovery) {
    (void)exe; (void)packed; (void)recovery;
    return 127;
}

#endif

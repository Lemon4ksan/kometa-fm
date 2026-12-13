// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// OS process discovery, detached background spawn, and `~/.kometa/daemon.json` lockfile helpers.
namespace kometa_ipc;

import std;
import os;
import json;

const LOCKFILE_NAME: const u8[:] = "daemon.json";

extern fn native_proc_pid() -> u64 = "kometa_proc_pid";
extern fn native_proc_is_alive(pid: u64) -> i32 = "kometa_proc_is_alive";
extern fn native_proc_spawn_detached(
    exe:  const u8[:],
    arg0: const u8[:],
    arg1: const u8[:],
) -> i32 = "kometa_proc_spawn_detached";
extern fn native_proc_cwd(dst: u8[:]) -> i64 = "kometa_proc_cwd";
extern fn native_proc_boost_audio_priority() -> i32 = "kometa_proc_boost_audio_priority";
extern fn native_proc_win_arg_count() -> i64 = "kometa_proc_win_arg_count";
extern fn native_proc_win_arg(idx: i64, dst: u8[:]) -> i64 = "kometa_proc_win_arg";
extern fn native_ipc_file_open(
    path:       const u8[:],
    out_handle: u64&,
    out_size:   u64&,
) -> i32 = "kometa_ipc_file_open";
extern fn native_ipc_file_read(handle: u64, offset: u64, dst: u8[:]) -> i64 = "kometa_ipc_file_read";
extern fn native_ipc_file_close(handle: u64) = "kometa_ipc_file_close";
extern fn native_proc_platform() -> i32 = "kometa_proc_platform";
extern fn native_proc_exe_dir(dst: u8[:]) -> i64 = "kometa_proc_exe_dir";
extern fn native_ipc_canonical_path(path: const u8[:], dst: u8[:], out_kind: i32&) -> i64 = "kometa_ipc_canonical_path";
extern fn native_ipc_random_bytes(dst: u8[:]) -> i32 = "kometa_ipc_random_bytes";
extern fn native_ipc_write_file_private(path: const u8[:], data: const u8[:]) -> i32 = "kometa_ipc_write_file_private";
extern fn native_proc_spawn_supervised(
    exe:        const u8[:],
    args_nul:   const u8[:],
    env_kv_nul: const u8[:],
    work_dir:   const u8[:],
) -> u64 = "kometa_proc_spawn_supervised";
extern fn native_proc_supervised_pid(handle: u64) -> u64 = "kometa_proc_supervised_pid";
extern fn native_proc_read_log(handle: u64, dst: u8[:]) -> i64 = "kometa_proc_read_log";
extern fn native_proc_poll_exit(handle: u64, out_code: i32&) -> i32 = "kometa_proc_poll_exit";
extern fn native_proc_terminate(handle: u64) = "kometa_proc_terminate";

const HEX_LOWER_DIGITS: const u8[:] = "0123456789abcdef";

// Host OS platform detected at compile time in `proc_bridge.c`.
enum ProcPlatform {
    Windows,
    Linux,
    MacOS,
}

// Canonical path object classification returned by `proc_canonical_path`.
enum PathKind {
    Missing,
    File,
    Dir,
    Other,
}

// Read-only UTF-8 path-safe random-access file mapping handle.
struct MappedFile {
    handle: u64 = 0,
    size:   u64 = 0,
}

// Opens a regular file by UTF-8 path (`CreateFileW` on Windows, `open`+`pread` on POSIX).
fn file_open(path: const u8[:]) -> MappedFile, bool {
    guard path.len > 0 && path.len < 4096 else {
        return MappedFile { .. }, false;
    }
    var h:  u64 = 0;
    var sz: u64 = 0;
    guard native_ipc_file_open(path, h, sz) == 0 && h != 0 else {
        return MappedFile { .. }, false;
    }
    return MappedFile { handle: h, size: sz }, true;
}

// Reads up to `dst.len` bytes at `offset` from an open `MappedFile`.
fn file_read(mf: const MappedFile&, offset: u64, dst: u8[:]) -> i64, bool {
    guard mf.handle != 0 else { return 0, false; }
    if dst.len == 0 || offset >= mf.size {
        return 0, true;
    }
    let n = native_ipc_file_read(mf.handle, offset, dst);
    guard n >= 0 else { return 0, false; }
    return n, true;
}

// Closes an open `MappedFile` and releases OS handles/mappings.
fn file_close(mf: MappedFile&) {
    if mf.handle != 0 {
        native_ipc_file_close(mf.handle);
        mf.handle = 0;
        mf.size = 0;
    }
}

// Returns CLI argument count using lossless UTF-16 `GetCommandLineW()` on Windows or `os::arg_count()` on POSIX.
fn proc_arg_count() -> i64 {
    let wn = native_proc_win_arg_count();
    if wn >= 0 {
        return wn;
    }
    return arg_count();
}

// Appends UTF-8 CLI argument `idx` into `out` (lossless for Unicode Windows paths).
fn proc_arg(idx: i64, out: u8[>..]&) {
    let wn = native_proc_win_arg_count();
    if wn >= 0 {
        guard idx >= 0 && idx < wn else { return; }
        var buf: u8[4096] = [0; 4096];
        let n = native_proc_win_arg(idx, buf[..]);
        if n > 0 && n <= buf.len {
            out.append(buf[..n]);
        }
        return;
    }
    arg(idx, out);
}

// Returns the current OS process ID.
fn proc_pid() -> u64 {
    return native_proc_pid();
}

// Returns true when `pid` matches a live OS process.
fn proc_is_alive(pid: u64) -> bool {
    return native_proc_is_alive(pid) != 0;
}

// Writes the current working directory into `out` with forward slashes.
fn proc_cwd(out: u8[>..]&) -> bool {
    out.clear();
    var buf: u8[1024] = [0; 1024];
    let n = native_proc_cwd(buf[..]);
    guard n > 0 && n <= buf.len else { return false; }
    out.append(buf[..n]);
    return true;
}

// Launches `exe` detached in background with up to 2 optional arguments.
fn proc_spawn_detached(exe: const u8[:], arg0: const u8[:] = "", arg1: const u8[:] = "") -> bool {
    guard exe.len > 0 else { return false; }
    return native_proc_spawn_detached(exe, arg0, arg1) != 0;
}

// Raises process and current audio thread scheduling priority so CPU spikes do not starve playback.
fn proc_boost_audio_priority() -> bool {
    return native_proc_boost_audio_priority() != 0;
}

fn ipc_path_join(base: const u8[:], leaf: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append(base);
    if out.len > 0 && out[out.len - 1] != '/' && out[out.len - 1] != '\\' {
        out.push('/');
    }
    out.append(leaf);
}

// Resolves the platform Kometa config directory (`KOMETA_DIR` -> `%APPDATA%\kometa` or `$HOME/.kometa`).
fn resolve_data_dir(override_dir: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    if override_dir.len > 0 {
        out.append(override_dir);
        return true;
    }
    var env_val: u8[>..] = [];
    if env("KOMETA_DIR", env_val) && env_val.len > 0 {
        out.append(env_val[..]);
        return true;
    }
    env_val.clear();
    if env("APPDATA", env_val) && env_val.len > 0 {
        ipc_path_join(env_val[..], "kometa", out);
        return true;
    }
    env_val.clear();
    if env("HOME", env_val) && env_val.len > 0 {
        ipc_path_join(env_val[..], ".kometa", out);
        return true;
    }
    env_val.clear();
    if env("USERPROFILE", env_val) && env_val.len > 0 {
        ipc_path_join(env_val[..], ".kometa", out);
        return true;
    }
    out.append(".kometa");
    return true;
}

// Atomically writes `daemon.json` (`pid`, `port`) under `dir`.
fn lockfile_write(dir: const u8[:], pid: u64, port: u16) -> bool {
    guard dir.len > 0 && pid > 0 && port > 0 else { return false; }
    var path: u8[>..] = [];
    ipc_path_join(dir, LOCKFILE_NAME, path);
    var body: u8[>..] = [];
    body.append("{\"pid\":");
    json::format_int(body, pid as! i64);
    body.append(",\"port\":");
    json::format_int(body, port);
    body.append("}\n");
    return write_file_atomic(path[..], body[..]);
}

// Reads `daemon.json` from `dir` without failing on stale PID checks.
fn lockfile_read_raw(dir: const u8[:], out_pid: i64&, out_port: u16&) -> bool {
    out_pid = 0;
    out_port = 0;
    guard dir.len > 0 else { return false; }
    var path: u8[>..] = [];
    ipc_path_join(dir, LOCKFILE_NAME, path);
    var raw: u8[>..] = [];
    guard read_file(path[..], raw) && raw.len > 0 else { return false; }

    var r = json::reader(raw[..]);
    var pid_v:  i64 = 0;
    var port_v: i64 = 0;
    json::each_member(r) { key =>
        if key == "pid" {
            pid_v = json::read_int(r);
        } else if key == "port" {
            port_v = json::read_int(r);
        } else {
            json::skip(r);
        }
    };
    guard r.finish() else { return false; }
    guard pid_v > 0 && port_v > 0 && port_v <= 65535 else { return false; }
    out_pid = pid_v;
    out_port = port_v as! u16;
    return true;
}

// Reads `daemon.json` and verifies that `out_pid` is currently alive.
fn lockfile_read(dir: const u8[:], out_pid: i64&, out_port: u16&) -> bool {
    guard lockfile_read_raw(dir, out_pid, out_port) else { return false; }
    guard proc_is_alive(out_pid as! u64) else {
        out_pid = 0;
        out_port = 0;
        return false;
    }
    return true;
}

// Removes `daemon.json` under `dir` if present.
fn lockfile_remove(dir: const u8[:]) {
    guard dir.len > 0 else { return; }
    var path: u8[>..] = [];
    ipc_path_join(dir, LOCKFILE_NAME, path);
    let _ = delete_file(path[..]);
}

// Returns the host operating system platform.
fn proc_platform() -> ProcPlatform {
    let p = native_proc_platform();
    if p == 0 { return ProcPlatform.Windows; }
    if p == 2 { return ProcPlatform.MacOS; }
    return ProcPlatform.Linux;
}

// Writes the parent directory of the running executable into `out` with forward slashes.
fn proc_exe_dir(out: u8[>..]&) -> bool {
    out.clear();
    var buf: u8[4096] = [0; 4096];
    let n = native_proc_exe_dir(buf[..]);
    guard n > 0 && n <= buf.len else { return false; }
    out.append(buf[..n]);
    return true;
}

// Resolves `path` to its canonical normalized path and object classification.
fn proc_canonical_path(path: const u8[:], out: u8[>..]&, out_kind: PathKind&) -> bool {
    out.clear();
    out_kind = PathKind.Missing;
    guard path.len > 0 && path.len < 4096 else { return false; }
    var buf:  u8[4096] = [0; 4096];
    var kind: i32      = 0;
    let n = native_ipc_canonical_path(path, buf[..], kind);
    guard n > 0 && n <= buf.len else { return false; }
    out.append(buf[..n]);
    out_kind = if kind == 1 {
        PathKind.File
    } else if kind == 2 {
        PathKind.Dir
    } else if kind == 3 {
        PathKind.Other
    } else {
        PathKind.Missing
    };
    return out_kind != PathKind.Missing;
}

// Atomically writes `data` to `path` with private permissions (POSIX `0600`, Windows current-user-only DACL).
fn write_file_private(path: const u8[:], data: const u8[:]) -> bool {
    guard path.len > 0 && path.len < 3800 else { return false; }
    return native_ipc_write_file_private(path, data) != 0;
}

// Fills `dst` with CSPRNG bytes from `BCryptGenRandom` (Windows) or `/dev/urandom` (POSIX).
fn random_bytes_os(dst: u8[:]) -> bool {
    guard dst.len > 0 && dst.len <= 65536 else { return false; }
    return native_ipc_random_bytes(dst) != 0;
}

// Appends `2 * num_bytes` lowercase CSPRNG hex characters into `out` (default 32 bytes -> 64 hex chars).
fn random_token_hex<B>(out: B&, num_bytes: i64 = 32) -> bool {
    out.clear();
    guard num_bytes > 0 && num_bytes <= 256 else { return false; }
    var raw: u8[256] = [0; 256];
    guard random_bytes_os(raw[..num_bytes]) else { return false; }
    for i in num_bytes {
        let b = raw[i] as i64;
        out.push(HEX_LOWER_DIGITS[(b >> 4) & 15]);
        out.push(HEX_LOWER_DIGITS[b & 15]);
    }
    return true;
}

// Generates and returns `2 * num_bytes` lowercase CSPRNG hex characters (default 32 bytes -> 64 hex chars).
fn random_token_hex(num_bytes: i64 = 32) -> u8[>..], bool {
    var out: u8[>..] = [];
    let ok = random_token_hex(out, num_bytes);
    return out, ok;
}

// Encodes `parts` into a NUL-separated byte buffer, failing closed if any item contains NUL.
fn proc_pack_nul(parts: const u8[:][:], out: u8[>..]&) -> bool {
    out.clear();
    for &p in parts {
        for b in p {
            guard b != 0 else {
                out.clear();
                return false;
            }
        }
        out.append(p);
        out.push(0);
    }
    return true;
}

fn proc_has_ctrl_or_nul(s: const u8[:]) -> bool {
    for b in s {
        if b == 0 || b == '\r' || b == '\n' { return true; }
    }
    return false;
}

// Formats NUL-delimited plugin environment overrides (`KOMETA_HUB_PORT`, `KOMETA_PLUGIN_TOKEN`, `KOMETA_PLUGIN_DATA_DIR`).
fn proc_build_plugin_env(port: u16, token: const u8[:], data_dir: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    guard port > 0 && token.len > 0 && data_dir.len > 0 else { return false; }
    guard !proc_has_ctrl_or_nul(token) && !proc_has_ctrl_or_nul(data_dir) else { return false; }
    out.append("KOMETA_HUB_PORT=");
    format(out, port);
    out.push(0);
    out.append("KOMETA_PLUGIN_TOKEN=");
    out.append(token);
    out.push(0);
    out.append("KOMETA_PLUGIN_DATA_DIR=");
    out.append(data_dir);
    out.push(0);
    return true;
}

// Spawns a supervised child process with NUL-delimited `args_nul` and `env_kv_nul` merged over OS env.
// Returns an opaque non-zero handle on success, or `0` on failure.
fn proc_spawn_supervised(
    exe:        const u8[:],
    args_nul:   const u8[:],
    env_kv_nul: const u8[:],
    data_dir:   const u8[:],
) -> u64 {
    guard exe.len > 0 && exe.len < 4096 else { return 0; }
    guard data_dir.len < 4096 else { return 0; }
    return native_proc_spawn_supervised(exe, args_nul, env_kv_nul, data_dir);
}

// Spawns a supervised child process from string slices `args` and `env_kv` (`"KEY=VAL"`).
fn proc_spawn_supervised(
    exe:      const u8[:],
    args:     const u8[:][:],
    env_kv:   const u8[:][:],
    data_dir: const u8[:],
) -> u64 {
    var args_nul: u8[>..] = [];
    var env_nul:  u8[>..] = [];
    guard proc_pack_nul(args, args_nul) else { return 0; }
    guard proc_pack_nul(env_kv, env_nul) else { return 0; }
    return proc_spawn_supervised(exe, args_nul[..], env_nul[..], data_dir);
}

// Returns the OS PID of a supervised process handle, or `0` when invalid.
fn proc_supervised_pid(handle: u64) -> u64 {
    guard handle != 0 else { return 0; }
    return native_proc_supervised_pid(handle);
}

// Non-blocking drain of unread stdout/stderr log bytes from `handle`, appending into `out`.
// Returns the number of bytes appended (`0` when empty, `-1` on invalid handle).
fn proc_read_log(handle: u64, out: u8[>..]&) -> i64 {
    guard handle != 0 else { return -1; }
    var buf: u8[4096] = [0; 4096];
    let n = native_proc_read_log(handle, buf[..]);
    if n > 0 && n <= buf.len {
        out.append(buf[..n]);
    }
    return n;
}

// Non-blocking drain of unread stdout/stderr log bytes from `handle`, discarding bytes.
fn proc_drain_log(handle: u64) -> i64 {
    guard handle != 0 else { return -1; }
    var buf: u8[4096] = [0; 4096];
    return native_proc_read_log(handle, buf[..]);
}

// Non-blocking exit check; returns `true` if exited (setting `out_code`) or handle invalid (`out_code = -1`).
fn proc_poll_exit(handle: u64, out_code: i32&) -> bool {
    out_code = 0;
    return native_proc_poll_exit(handle, out_code) != 0;
}

// Terminates the supervised process (and job/process group) if running, closes pipes/handles, and frees state.
fn proc_terminate(handle: u64) {
    if handle != 0 {
        native_proc_terminate(handle);
    }
}

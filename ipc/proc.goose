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
fn lockfile_read_raw(dir: const u8[:], out_pid: u64&, out_port: u16&) -> bool {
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
    out_pid = pid_v as! u64;
    out_port = port_v as! u16;
    return true;
}

// Reads `daemon.json` and verifies that `out_pid` is currently alive.
fn lockfile_read(dir: const u8[:], out_pid: u64&, out_port: u16&) -> bool {
    guard lockfile_read_raw(dir, out_pid, out_port) else { return false; }
    guard proc_is_alive(out_pid) else {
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

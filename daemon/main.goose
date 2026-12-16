// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Standalone headless background audio daemon binary (`kometa-d`).
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import smtc from "github.com/Lemon4ksan/goose-smtc@v0.1.0";
import kometa from "..";
import audio from "github.com/Lemon4ksan/goose-audio@v0.1.0";
import kometa_ipc from "../ipc";
import kometa_daemon from ".";

fn parse_u16_arg(s: const u8[:]) -> u16, bool {
    guard s.len > 0 else { return 0, false; }
    var v: i64 = 0;
    for b in s {
        guard b >= '0' && b <= '9' else { return 0, false; }
        v = v * 10 + (b - '0');
        guard v <= 65535 else { return 0, false; }
    }
    return v as! u16, true;
}

fn main() {
    var req_port:     u16     = 0;
    var override_dir: u8[>..] = [];
    var backend = audio::AudioBackend.Auto;

    let argc = kometa_ipc::proc_arg_count();
    var av: u8[>..] = [];
    var i:  i64     = 1;
    while i < argc {
        av.clear();
        kometa_ipc::proc_arg(i, av);
        if av[..] == "--port" && i + 1 < argc {
            i += 1;
            av.clear();
            kometa_ipc::proc_arg(i, av);
            let p, ok = parse_u16_arg(av[..]);
            if ok { req_port = p; }
        } else if av[..] == "--dir" && i + 1 < argc {
            i += 1;
            override_dir.clear();
            kometa_ipc::proc_arg(i, override_dir);
        } else if av[..] == "--backend" && i + 1 < argc {
            i += 1;
            av.clear();
            kometa_ipc::proc_arg(i, av);
            if av[..] == "null" {
                backend = audio::AudioBackend.Null;
            } else if av[..] == "native" {
                backend = audio::AudioBackend.OsNative;
            }
        }
        i += 1;
    }

    var data_dir: u8[>..] = [];
    if !kometa_ipc::resolve_data_dir(override_dir[..], data_dir) {
        print("kometa-d: failed to resolve data dir\n");
        exit(1);
    }

    var existing_pid:  i64 = 0;
    var existing_port: u16 = 0;
    if kometa_ipc::lockfile_read(data_dir[..], existing_pid, existing_port) {
        print("kometa-d: already running pid=", existing_pid, " port=", existing_port, "\n");
        return;
    }

    if !kometa_daemon::daemon_run(data_dir[..], req_port, backend) {
        print("kometa-d: failed to initialize engine\n");
        exit(1);
    }
}

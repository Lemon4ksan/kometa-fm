// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Standalone one-shot CLI controller binary (`kometa-ctl`).
import std;
import os;
import crypto from "SorinS/goose-crypto@v0.9.8";
import wing from "github.com/Lemon4ksan/goose-wing@v0.3.0";
import kometa_ipc from "../ipc";
import kometa_ctl from ".";

fn print_usage() {
    print("usage: kometa-ctl [--port <port>] [--dir <dir>] <cmd> [arg]\n");
    print("cmds: toggle play pause next prev status quit seek <±s> vol <±%|0..100> rate <f> pitch <on|off> crossfade <ms> eq-preset <name> eq-bypass [on|off] open <uri> add <uri> rec [on|off] clip [1..30] cue <uri|clear> swap\n");
}

fn main() {
    let argc = kometa_ipc::proc_arg_count();
    if argc <= 1 {
        print_usage();
        exit(2);
    }
    var arg_text:  u8[>..]  = [];
    var arg_spans: i64[>..] = [];
    for k in argc {
        let s = arg_text.len;
        kometa_ipc::proc_arg(k, arg_text);
        arg_spans.push(s);
        arg_spans.push(arg_text.len);
    }
    var views: const u8[:][>..] = [];
    for i in 1..argc {
        views.push(arg_text[arg_spans[i * 2]..arg_spans[i * 2 + 1]]);
    }

    var req = kometa_ctl::CtlRequest { .. };
    if !kometa_ctl::parse_ctl_args(views[..], req) {
        print("kometa-ctl: ", kometa_ipc::ipc_text(req.err_msg, req.err_len), "\n");
        print_usage();
        exit(2);
    }

    var out: u8[>..] = [];
    if !kometa_ctl::ctl_execute(req, out) {
        print("kometa-ctl: ", out[..], "\n");
        exit(1);
    }
    print(out[..], "\n");
}

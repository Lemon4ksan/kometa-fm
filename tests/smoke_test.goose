// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: kometa 0.1.0 ok
import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";

fn main() {
    let ver = kometa::version();
    assert(ver == "0.1.0");
    print("kometa ", ver, " ok\n");
}

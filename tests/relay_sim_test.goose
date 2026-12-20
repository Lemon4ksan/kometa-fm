// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Deterministic simulator test suite for `kometa_relay`.
// RUN: goose build -O2 -o %t.exe %s
// RUN: %t.exe
// CHECK: RELAY_SIM_OK

import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";
import kometa from "..";
import kometa_relay from "../relay";

fn main() {
    let r1 = kometa_relay::relay_run_sim(0x1234_5678_9ABC_DEF0);
    let r2 = kometa_relay::relay_run_sim(0x1234_5678_9ABC_DEF0);
    let r3 = kometa_relay::relay_run_sim(0x0FED_CBA9_8765_4321);

    assert(r1.ok);
    assert(r2.ok);
    assert(r3.ok);
    assert(r1.fail_code == 0);
    assert(r1.trace_hash == r2.trace_hash);
    assert(r1.ssrf_blocks == 4);
    assert(r1.loop_blocks == 2);
    assert(r1.seq_dispatched == 3);
    assert(r1.reconnect_fails == 1);
    assert(r1.smtc_pushes > 0);
    assert(r1.trace_hash != r3.trace_hash);

    // Verify RelayState reset and explicit invalid-deck handling.
    var st = kometa_relay::RelayState { .. };
    var fx: kometa_relay::RelayEffect[4] = [kometa_relay::RelayEffect.SwapDecks { from_deck: 0, to_deck: 0 }; 4];
    let empty: u8[1] = [0; 1];
    let n_bad = kometa_relay::step(
        st,
        kometa_relay::RelayInput.TuneUri {
            deck:        9,
            uri:         kometa_relay::ByteSpan { .. },
            kind:        kometa_relay::StreamKind.DirectAudio,
            allow_local: false,
            now_ns:      0,
        },
        empty[..],
        fx[..],
    );
    assert(n_bad == 1);
    match fx[0] {
        FailDeck f => { assert(f.reason == kometa_relay::FailReason.InvalidDeck); },
        _ => { assert(false); },
    }

    // Verify SMTC throttle helper semantics.
    assert(kometa_relay::relay_smtc_should_push(0, 0, 0, 0, 0, 0, false));
    assert(!kometa_relay::relay_smtc_should_push(1000, 5000, 2_000_000_000, 1500, 5000, 2_500_000_000, true));
    assert(kometa_relay::relay_smtc_should_push(1000, 5000, 2_000_000_000, 2600, 5000, 2_500_000_000, true));
    assert(kometa_relay::relay_smtc_should_push(1000, 5000, 2_000_000_000, 1100, 5000, 3_000_000_000, true));
    assert(kometa_relay::relay_smtc_should_push(1000, 5000, 2_000_000_000, 1000, 5000, 1_000_000_000, true));

    print("RELAY_SIM_OK steps=", r1.steps_run, " ssrf=", r1.ssrf_blocks, " loops=", r1.loop_blocks, "\n");
}

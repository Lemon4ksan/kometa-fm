// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// kometa_codec: freestanding pure-Goose audio codec package (`x86_64`, `arm64`, and `wasm32`).
namespace kometa_codec;

import std;

import codec.types;
import codec.bitreader;
import codec.adpcm;
import codec.wav;
import codec.aiff;
import codec.dsd;
import codec.flac;
import codec.mp3_tables;
import codec.mp3_synth;
import codec.mp3;
import codec.ogg_packet;
import codec.ogg_flac;
import codec.vorbis_tables;
import codec.vorbis_codebook;
import codec.vorbis;
import codec.opus_ec;
import codec.opus_tables;
import codec.opus_celt;
import codec.opus_silk_tables;
import codec.opus_silk;
import codec.opus;
import codec.aac_tables;
import codec.aac;
import codec.wma_tables;
import codec.wma;
import codec.alac;
import codec.ac3_tables;
import codec.ac3;
import codec.wavpack;
import codec.ape;
import codec.mpc_tables;
import codec.mpc;
import codec.mime;
import codec.decoder;

const CODEC_VERSION: const u8[:] = "0.1.0";

// Returns the current semantic version string of kometa_codec.
fn codec_version() -> const u8[:] {
    return CODEC_VERSION;
}

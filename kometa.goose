// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// kometa-fm: zero-allocation live radio time-machine and reusable pure-Goose media primitives.
namespace kometa;

import std;
import etch from "github.com/Lemon4ksan/goose-etch@v0.1.0";

import media.cp1251;
import media.icy;
import media.frame_sync;
import media.m3u8;
import media.id3v2;
import media.ogg;
import media.mp4;
import media.webm;
import media.tags;
import media.asf;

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

import dsp.math;
import dsp.biquad;
import dsp.lufs;
import dsp.fft;
import dsp.scope;
import dsp.mixer;
import dsp.nodes;
import dsp.eq;
import dsp.timestretch;
import dsp.visualizer;
import dsp.generator;

import player.stream_pipeline;
import player.playlist;
import player.deck_source;

const VERSION: const u8[:] = "0.1.0";

// Returns the current semantic version string of kometa.
fn version() -> const u8[:] {
    return VERSION;
}

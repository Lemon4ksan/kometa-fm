# Test suite consolidation plan

`kometa-fm` currently has 62 `.goose` test files in `tests/` (74,881 SLOC
measured in Phase 1, plus `tests/relay_sim_test.goose` added with `relay/`) and
1 plugin test outside `.litconfig`
(`plugins/sources/soloist/tests/soloist_protocol_test.goose`). This document
records a consolidation plan into 11 thematic suites. No existing test files are
deleted by this plan.

## Proposed 11 thematic suites

1. `tests/codec_pcm_lossless_suite_test.goose`: `codec_wav_test`,
   `codec_adpcm_test`, `codec_aiff_dsd_test`, `codec_flac_test`,
   `codec_ogg_flac_test`, `codec_ape_test`, `codec_mpc_test`,
   `codec_bitreader_test`, `codec_core_audit_test`, `codec_facade_test`,
   `codec_stream_test` (keep `codec_ac3_wavpack_test.goose` and
   `codec_alac_test.goose` standalone because of size: 12,205 and 6,488 lines).
2. `tests/codec_lossy_suite_test.goose`: `codec_mp3_test`, `codec_aac_test`,
   `codec_vorbis_test`, `codec_vorbis_floor0_test`, `codec_opus_test`,
   `codec_asf_wma_test`.
3. `tests/codec_ac3_wavpack_test.goose` (kept standalone; fix dual-build output
   path below).
4. `tests/codec_alac_test.goose` (kept standalone; fix dual-build output path
   below).
5. `tests/dsp_core_suite_test.goose`: `dsp_biquad_test`, `dsp_eq_test`,
   `dsp_fft_test`, `dsp_generator_test` (92 SLOC), `dsp_lufs_test`,
   `dsp_mixer_test`, `dsp_scope_test`, `dsp_timestretch_test`.
6. `tests/dsp_nodes_vis_suite_test.goose`: `dsp_nodes_test`,
   `dsp_webaudio_test`, `dsp_visualizer_test`.
7. `tests/media_containers_suite_test.goose`: `mp4_test`, `ogg_test`,
   `mkv_audio_test`, `webm_test`, `media_file_extent_test`,
   `stream_pipeline_test`, `player_deck_source_test`, `player_playlist_test`.
8. `tests/media_tags_radio_suite_test.goose`: `smoke_test` (8 SLOC folded here),
   `cp1251_test`, `icy_test`, `id3v2_test`, `m3u8_test`, `frame_sync_test`,
   `tags_test`, `cover_art_test`, `marquee_test`.
9. `tests/relay_sim_test.goose`: deterministic `kometa_relay` simulator suite
   (zero globals, pure Goose).
10. `tests/daemon_ipc_suite_test.goose` (process-isolated per sub-binary):
    `daemon_engine_test`, `daemon_hub_sync_test`, `daemon_ipc_smoke_test`,
    `daemon_source_policy_test`, `daemon_storage_test` (149 SLOC),
    `ctl_cli_test` (145 SLOC), `ipc_source_plugin_test`.
11. `tests/tui_suite_test.goose` (process-isolated per sub-binary):
    `tui_loon_smoke_test` (35 SLOC folded here), `tui_client_test`,
    `tui_milk_test`, `tui_uikit_test`, `tui_views_test`, `tui_vis_layout_test`,
    `tui_vis_plugins_test`, `tui_vis_widgets_themes_test`.

Keep `plugins/sources/soloist/tests/soloist_protocol_test.goose` under `just
test-plugins` so `plugins/` stays excluded from core `.litconfig` discovery.

## Known harness defects to fix during consolidation

- Dual-build `%t.exe` overwrite: 9 tests compile both `-O2` and `--debug`.
  `tests/codec_ac3_wavpack_test.goose:4,6` and `tests/codec_alac_test.goose:4,6`
  write both builds to `%t.exe`, overwriting the release binary on the second
  step. Use `%t_rel.exe` and `%t_dbg.exe` (or put debug builds in a separate
  `debug` CI pass) and clean any stale `%t_dbg.exe` left in the repo root.
- `sleep_ms()` elimination (10 calls across 5 files reported in Phase 1):
  - `tests/ctl_cli_test.goose:116` (5 ms)
  - `tests/daemon_hub_sync_test.goose:80` (5 ms)
  - `tests/daemon_source_policy_test.goose:84` (4 ms)
  - `tests/ipc_source_plugin_test.goose:37,172,179,209,215` (5 to 50 ms)
  - `tests/tui_client_test.goose:256,407` (5 to 10 ms)
  Replace timer sleeps with non-blocking readiness polling backed by a bounded
  virtual clock or eventfd/pipe wakeup, and move retry/backoff/skew checks to
  `relay/sim.goose`.
- Process isolation for mutable globals: Phase 1 measured 103 prod globals
  across 15 files (94 Goose + 13 C in the AST count; top files:
  `daemon/ingest.goose` 26 globals at lines 377-402, `tui/render.goose` 14,
  `tui/vis_plugins.goose` 14, `tui/milk_render.goose` 9, `daemon/engine.goose`
  7, `cli/main.goose` 5, C shims 13) plus 28 test globals. Do not merge
  `daemon/*`, `tui/*`, and `ipc/*` tests into a single shared process unless
  each test resets every global or spawns a clean sub-process.
- `clutch` CI caching: `.github/workflows/ci.yml` does not install or enable
  `clutch`, rebuilding all 62 tests plus 9 debug builds cold on every matrix OS.
  Install `clutch v0.1.0` with SHA256 verification (matching `kometa-tv`), cache
  its shard directory per OS/compiler version, keep `lto = "none"`, and set
  `GOOSE_CC=clutch` on CI runners.

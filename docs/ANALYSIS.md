# G-code analysis

phobos optionally runs [klipper_estimator](https://github.com/Annex-Engineering/klipper_estimator) to estimate and embed print times into G-code. Off by default; enable for a preinstalled binary with:

```ini
[analysis]
enable_estimator: true
enable_auto_analysis: true
auto_dump_default_config: true
```

The last two default to `false`.

- `enable_auto_analysis`: analyzes G-code on upload, before print start, and on metadata rescan. On estimator failure, logs a warning and reads original metadata. Already-processed files have an end marker and are skipped; metadata reads never trigger analysis.
- Requests default config when Klippy becomes ready and none exists; `auto_dump_default_config` refreshes it on every Klippy ready.

Startup probes the estimator once. The estimator connects to phobos at the configured address/port (or loopback if bound to all interfaces); permit local read access. No API key is passed on the CLI.

## Optional installation

To download automatically, also set:
- `download_estimator: true`
- `estimator_version`: exact release tag (include leading `v` if present; never a mutable ref).
- `estimator_sha256`: 64-hex SHA-256 for your platform from an independent source.

If the installed binary matches the checksum, download is skipped. Otherwise phobos downloads from `Annex-Engineering/klipper_estimator` GitHub Releases (<=64 MiB, 60 s timeout), verifies SHA-256 before `chmod +x`, checks `--version`, and atomically renames into place. Any failure keeps the previous binary and blocks startup (disable options or fix version/checksum to recover).

- `[analysis] platform`: `auto` (`rpi` on ARM, `linux` elsewhere), `linux`, `rpi`, or `osx`. Stored at `<data_path>/tools/klipper_estimator/klipper_estimator_<platform>`.
- `estimator_config`: optional path under `config` root; defaults to `<data_path>/tools/klipper_estimator/default_estimator_cfg.json`.
- `estimator_timeout`: integer seconds, default 600 (capped at 1 year).

## Endpoints and files

`--version` is queried once and cached until the runner is replaced.

- `server.analysis.estimate`: takes `filename` (`gcodes` root) and optional `estimator_config` (`config` root); returns the first object in `sequences`.
- `server.analysis.process`: scans last 64 KiB for processed marker; returns `prev_processed`, `version`, `bypassed` (`force: true` reprocesses). Before replacing the original, verifies under Core that file, size, timestamps, and directory are unchanged and no print has it loaded; any failure keeps the original.
- `server.analysis.dump_config`: requires Klippy ready; validates JSON object output, writes atomically to requested or default config, returns `dest_root`, `dest_config_path`, `klipper_estimator_config`.

For estimation/processing, G-code and config are copied into a private directory under `<data_path>/tools/klipper_estimator` (must be outside all client-writable roots, else `Forbidden`) and opened via checked directory handles.

## For programs that embed phobos

Embedders may call `App.setAnalysisRunner` before serving requests. [`analysis.Runner`](../src/components/analysis.zig) holds a caller context and callback taking `(std.Io, Allocator, args)`:
- Return stdout allocated from that allocator; honor cancellation and reap child processes before returning.
- Allocator is always long-lived `smp_allocator` (never per-request); output is copied into the request after return.
- Stdout <= `analysis.max_output_bytes` (1 MiB), valid UTF-8.
- Embedder owns backend address/auth; only the built-in daemon runner uses the local address above.

Commands serialize under a mutex off Core, with timers: 10 s for version/config, `estimator_timeout` for estimate/process. A callback ignoring cancellation breaks timeout and shutdown bounds.

Tests use local fake binaries and temp dirs and do not verify physical printers or remote downloads.

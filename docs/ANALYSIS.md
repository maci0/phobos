# G-code analysis

Disabled by default. Embeddings may call `App.setAnalysisRunner` before serving. To enable the daemon runner with a local binary:

```ini
[analysis]
enable_estimator: true
enable_auto_analysis: true
auto_dump_default_config: true
```

The last two flags default to `false`. When enabled, auto-analysis runs on G-code upload (before print dispatch) and on explicit metadata rescans. Estimator errors warn and leave the original for metadata parsing. A processed footer prevents reprocessing. Ordinary metadata reads never spawn a process.

The daemon probes the binary at startup. If default config is missing, it requests one when Klippy becomes ready; `auto_dump_default_config` also refreshes existing default configs on every ready transition. The estimator connects to the configured bind address/port (wildcards use loopback); allow local read access if needed. No API key is passed on the CLI.

### Optional installation

Set `download_estimator: true`, `estimator_version` (exact numeric tag, optional leading `v`; never floating), and `estimator_sha256` (64-hex independently verified digest). A matching installed binary skips download. The daemon streams the `Annex-Engineering/klipper_estimator` GitHub release asset to a private workspace (64 MiB limit, 60 s deadline), verifies SHA-256 before setting `+x`, probes version, and atomically renames into place. Failure preserves the previous binary and fails startup.

`[analysis] platform` accepts `auto` (`rpi` on ARM, else `linux`), `linux`, `rpi`, or `osx`. Binary path: `<data_path>/tools/klipper_estimator/klipper_estimator_<platform>`. Optional `estimator_config` names a file under the config root (default: `<data_path>/tools/klipper_estimator/default_estimator_cfg.json`). `estimator_timeout` is positive seconds (default 600; >1 year capped to 1 year).

## Runner ownership

[`analysis.Runner`](../src/components/analysis.zig) holds an embedding-owned context and callback `(std.Io, Allocator, argv)`. Callback must return allocator-owned stdout (using stable `smp_allocator`, never a request arena), honor cancellation, and join any child before returning. Stdout is capped at `analysis.max_output_bytes` (1 MiB), must be UTF-8, and copies to request storage only after callback return. Embeddings own backend URL/auth.

Commands serialize through an analysis mutex off Core, bounded by a joined native timer (10 s for version/config probes; `estimator_timeout` for estimate/process). Runners ignoring cancellation cannot meet deadline or shutdown guarantees.

## Endpoints and files

- **Status**: probes `--version` once; caches readiness/version until runner replacement.
- **`server.analysis.estimate`**: takes `filename` (under `gcodes`) and optional `estimator_config` (under `config`); returns first object in `sequences`.
- **Workspace**: copies input/config into `<data_path>/tools/klipper_estimator` (must lie outside API-writable roots, else `Forbidden`). Opens via checked dir handles; passes snapshot paths, not API paths.
- **`server.analysis.process`**: inspects final 64 KiB for processed version; returns `prev_processed`, `version`, `bypassed` (`force: true` reruns). Atomically replaces original only after rechecking identity, size, timestamps, parent, and loaded-print guard under Core; failure preserves original.
- **`server.analysis.dump_config`**: requires Klippy ready; validates object response; atomically writes destination or default config; returns `dest_root`, `dest_config_path`, `klipper_estimator_config`.

Tests use local fixtures and temp dirs, not physical printers or external releases.

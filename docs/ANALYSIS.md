# G-code analysis

Execution is disabled by default. An embedding can call `App.setAnalysisRunner`
before serving requests. To enable the daemon runner with a locally installed
executable, add the following settings.

```ini
[analysis]
enable_estimator: true
enable_auto_analysis: true
auto_dump_default_config: true
```

The last two flags default to false. When enabled, automatic analysis runs on
G-code upload before print dispatch and on explicit metadata rescans. An
estimator error logs a warning and leaves the original available for metadata
parsing. A processed footer prevents repeated processing. Ordinary metadata
reads do not launch a process.

The daemon probes the executable at startup. If the default configuration is
missing, it requests one when Klippy becomes ready. The dump flag also
refreshes existing default configurations on each ready transition. The
estimator contacts the local daemon using its configured bind address and
port. Wildcard listeners use loopback. Allow local read access if needed.
No API key is passed on the command line.

### Optional installation

To fetch the executable, also set `download_estimator: true`,
`estimator_version` to an exact numeric release tag (optional leading `v`)
and `estimator_sha256` to the 64 hexadecimal characters of the independently
verified digest for your platform. Never use a floating version. A matching
installed binary skips the download. The daemon streams the official
Annex-Engineering/klipper_estimator GitHub release asset to a private
workspace with a 64 MiB limit and a 60-second deadline. It checks the digest
before granting execute permission, probes the version, then atomically
renames the verified file into place. Verification failure preserves the
previous installation and fails startup. Disable the opt-in settings or
correct the pin to recover.

`[analysis] platform` selects `auto`, `linux`, `rpi` or `osx`; `auto` selects
`rpi` on ARM and `linux` otherwise. The executable path is
`<data_path>/tools/klipper_estimator/klipper_estimator_<platform>`.
`estimator_config` optionally names a file under the config root; otherwise the
default is `<data_path>/tools/klipper_estimator/default_estimator_cfg.json`. `estimator_timeout` is a positive integer in seconds, defaulting to 600; more than one year counts as one year.

## Runner ownership

[`analysis.Runner`](../src/components/analysis.zig) contains an embedding-owned
context and a callback receiving `std.Io`, an allocator and an argv slice.
The callback must return allocator-owned stdout, honor cancellation and join any
child process before returning. It receives the stable `smp_allocator`, never a
request allocator. Stdout is limited to `analysis.max_output_bytes` (1 MiB), must
be UTF-8, and is copied into request storage only after the callback finishes.
An embedding owns its backend URL and authentication. The daemon runner uses the local URL described above.

Commands serialize through an analysis mutex while Core is released. A joined
native timer bounds estimator calls. Version and config probes have ten-second
deadlines; estimate and post-process use `estimator_timeout`. A runner that
ignores cancellation cannot satisfy that deadline or shutdown requirement.

## Endpoints and files

Status probes `--version` once and caches readiness and version until the runner
is replaced. `server.analysis.estimate` accepts a filename under gcodes and an
optional `estimator_config` under config. It returns the first object in the
estimator's `sequences` array.

Estimate and process copy their input and config into a private workspace under
`<data_path>/tools/klipper_estimator`. That directory must be outside every
API-writable root; otherwise the request returns `Forbidden`. Files open through
checked directory handles. The estimator receives snapshot paths, rather than
the API paths.

`server.analysis.process` checks the final 64 KiB for an existing processed
version. It reports `prev_processed`, `version` and `bypassed`; `force: true`
runs processing again. A processed file replaces the original atomically only
after rechecking its identity, size, timestamps, parent and loaded-print guard
under Core. Failure preserves the original file.

`server.analysis.dump_config` requires Klippy ready, validates an object response
and atomically writes the requested config destination or the default tools
config. Its response contains `dest_root`, `dest_config_path` and
`klipper_estimator_config`.

Tests use local fixture executables and private temporary directories.
They do not certify physical printer behavior or external release availability.

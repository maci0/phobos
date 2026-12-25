# G-code analysis

phobos can run [klipper_estimator](https://github.com/Annex-Engineering/klipper_estimator) to estimate
print times and to write them into G-code files. This is off by default. If you have installed the
program yourself, turn it on like this:

```ini
[analysis]
enable_estimator: true
enable_auto_analysis: true
auto_dump_default_config: true
```

The last two options are false by default.

- With `enable_auto_analysis`, phobos analyzes a G-code file when it is uploaded, before the print
  starts, and when you ask for a metadata rescan. If the estimator fails, phobos logs a warning and
  reads the metadata of the original file. A file that has already been processed carries a mark at its
  end and is not processed again. Just reading metadata never starts the estimator.
- phobos asks the estimator for a default configuration when Klippy becomes ready and none exists. With
  `auto_dump_default_config`, it renews the existing one each time Klippy becomes ready.

phobos starts the program once at startup to check it. The estimator then connects to phobos at the
configured address and port, or at loopback if phobos listens on all addresses. Allow local read
access if it is refused. phobos does not pass an API key on the command line.

## Optional installation

phobos can also download the program. Set these options as well:

- `download_estimator: true`
- `estimator_version`, the exact tag of a release: a version number, with a leading `v` if the tag has
  one. Never use a name that can move to another version.
- `estimator_sha256`, the 64 hexadecimal characters of the checksum for your platform. Get it from a
  source other than the download.

If the installed program already has this checksum, nothing is downloaded. Otherwise phobos gets the
file from the GitHub releases of Annex-Engineering/klipper_estimator, 64 MiB at most and within 60
seconds. It checks the checksum before it makes the file executable, asks the program for its version
and then renames it into place. If a check fails, the previous program stays and phobos does not
start. Turn the options off again or correct the version and checksum to recover.

`[analysis] platform` is `auto`, `linux`, `rpi` or `osx`. `auto` means `rpi` on ARM and `linux`
elsewhere. The program is stored at
`<data_path>/tools/klipper_estimator/klipper_estimator_<platform>`.

`estimator_config` can name a file under the config root. Without it, phobos uses
`<data_path>/tools/klipper_estimator/default_estimator_cfg.json`. `estimator_timeout` is a whole number
of seconds, 600 by default. More than one year counts as one year.

## Endpoints and files

phobos asks the program for its `--version` once and remembers the answer until the runner is replaced.

`server.analysis.estimate` takes a `filename` under gcodes and optionally an `estimator_config` under
config. It returns the first object in the estimator's `sequences` array.

`server.analysis.process` looks for an existing mark in the last 64 KiB of the file. It reports
`prev_processed`, `version` and `bypassed`, and `force: true` processes the file again. Before phobos
replaces the original, it checks under Core that the file, its size, its timestamps and its directory
have not changed and that no print has the file loaded. If anything fails, the original stays.

`server.analysis.dump_config` needs Klippy to be ready. It checks that the answer is a JSON object and
writes it atomically to the requested file or to the default configuration. The reply has `dest_root`,
`dest_config_path` and `klipper_estimator_config`.

For an estimate or processing, phobos copies the G-code and the configuration into a private directory
under `<data_path>/tools/klipper_estimator` and gives the estimator the paths of these copies. The
directory must be outside every root that clients can write to. Otherwise the request returns
`Forbidden`. Files are opened through checked directory handles.

## For programs that embed phobos

A program that embeds phobos can call `App.setAnalysisRunner` before it serves requests.
[`analysis.Runner`](../src/components/analysis.zig) holds a context that belongs to that program and a
callback that receives `std.Io`, an allocator and the arguments.

- The callback returns stdout in memory from that allocator. It must react to cancellation and wait for
  its child process before it returns.
- The allocator is always the lasting `smp_allocator` and never that of a request. phobos copies the
  output into the request only after the callback is done.
- Stdout may have `analysis.max_output_bytes` (1 MiB) and must be UTF-8.
- The program is responsible for the address of its backend and for authentication. Only the daemon's
  own runner uses the local address described above.

Commands run one at a time under a mutex, while Core is free. A timer ends them: the version and
configuration checks after ten seconds, estimates and processing after `estimator_timeout`. A runner
that ignores cancellation keeps neither this deadline nor the one for shutdown.

Tests use local replacement programs and private temporary directories. They prove nothing about a
physical printer or about whether a release can be downloaded.

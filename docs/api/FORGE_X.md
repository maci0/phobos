# Forge-X compatibility tracker

Forge-X ships a changed Moonraker. This page records how it differs from Moonraker and what phobos
does about each difference. Most of the extra behavior needs `--compat forge-x`, see
[Startup profile](#startup-profile).

The API of Forge-X has its own baseline,
[`api/forge_x_surface.json`](../../api/forge_x_surface.json). The baseline of Moonraker is
[`api/api_surface.json`](../../api/api_surface.json), and its coverage gate still requires that
phobos registers 100% of the names. Neither baseline proves that requests are checked in the same
way or that responses, side effects and the order of events match.

## Compared revisions

The first comparison was made on 2026-10-24 with the source and the API dump of phobos v0.2.3,
`0f21ca77c7c1e8375c97cc5872a451b68b6a23c6`. What this page describes ships since v0.3.0, and needs
`--compat forge-x` where the text says so.

| Source | Revision | Scope |
| --- | --- | --- |
| Upstream Moonraker | [`9008485843740c93e0154ccbdac1fc2b02b03aaa`](https://github.com/Arksine/moonraker/tree/9008485843740c93e0154ccbdac1fc2b02b03aaa/moonraker) | The version that phobos followed at that time, API 1.5.0. |
| Forge-X | [`f2c3f272d6e27400818a514d9d31d754eeb1b5e3`](https://github.com/DrA1ex/ff5m/tree/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker) | The `1.4.2` branch, `.root/moonraker`, API 1.4.0. `main` is a different release line. |
| Historical upstream reference | [`d4d2074466c834532b46c965beb233f6341e493a`](https://github.com/Arksine/moonraker/tree/d4d2074466c834532b46c965beb233f6341e493a/moonraker) | Upstream at 2025-01-24, the date Forge-X first tracked `.root/moonraker/server.py`. This is a dated reference, not a proven fork point. |

### Check of 2026-12-12

Forge-X `1.4.2` was at
[`3e379e2aeba306d73ec208999a9a660f47a26eb0`](https://github.com/DrA1ex/ff5m/tree/3e379e2aeba306d73ec208999a9a660f47a26eb0/.root/moonraker)
(archive SHA256 `6134119e29b004586cf7928b576ce1cd846ab4230c8120c7ba66ad1e8a46236b`). Since `f2c3f27`
it changes one file in `.root/moonraker`: `metadata.py` looks for the estimated printing time only
at the start of a line, which phobos does too. `api_scanner diff` against `api/forge_x_surface.json`
reports no change of the API, so that baseline keeps `f2c3f27`. phobos follows Moonraker
`73e8d797660c`.

The `1.4.2` release tag
([`daa334b`](https://github.com/DrA1ex/ff5m/tree/daa334babe10005cdba9eeecfbf3fce5f7fd69ec/.root/moonraker))
has the same `.root/moonraker` as the head of that branch. The unreleased `main` at
[`0a37a1a`](https://github.com/DrA1ex/ff5m/tree/0a37a1a305f38d443376eb08b610207796499774/.root/moonraker)
(archive SHA256 `ef7bc4d1dab782e52665d2ab059f353849c9f9d615a47080454f6d040149ce97`) changes
`update_manager.py` and `zip_deploy.py` (`d8c38d6`), so that recovery accepts ZIP installs, see
[ZIP recovery](#zip-recovery). `api_scanner diff` reports no change here either.

### Archives and size of the differences

The Forge-X source archive SHA256 is
`9816949151eac0b7ae69843a8000dc3ea73950337bde6e7d58747fdaf828f75a`. The historical upstream archive
SHA256 is `0d4db0005107ec1f76f0032dadfd47aade95bb19f0075ddcd4de504de188257a`. The archives come from
`codeload.github.com` with the full revisions above. The Forge-X baseline names its repository,
revision, source directory and archive hash. The scanner takes the commit from the git repository
around the source, which would be the wrong one for an archive that was extracted inside another
repository. The commit was therefore set by hand to the Forge-X revision that was downloaded.

The local Forge-X checkout was at `95d1771d8161df5e93eacdf3ec501861e607e202` (`1.4.2-beta-4`) and
was not updated for the comparison. The downloaded branch has more dialogs for the preparation of
3MF files and for errors, so the local beta alone is an incomplete reference.

Without bytecode, caches and the generated `__version__.py`, the Moonraker source in the table has
74 files and Forge-X has 73, and 55 paths differ. Against the Moonraker of 2025-01-24, 19 paths
differ, with 71 and 73 files. The first number is larger because Moonraker itself changed in
between, and not only because of the patches of Forge-X. Older serial code and replaced dependencies
must not be called new API features before their history is checked.

## Registered API differences

The scan of Forge-X finds 123 registered endpoints with 121 different fixed paths, 129 RPC names
that follow from them, 21 remote methods, 28 notifications, five router routes and six routes for
static files and uploads. Two of the endpoints have paths that only exist at run time. These numbers
count the source of all components, not what one configuration turns on.

Forge-X adds these endpoints:

| Added HTTP path | Requests | Added RPC names |
| --- | --- | --- |
| `/machine/timelapse/render` | POST | `machine.timelapse.render` |
| `/machine/timelapse/saveframes` | POST | `machine.timelapse.saveframes` |
| `/machine/timelapse/settings` | GET, POST | `machine.timelapse.get_settings`, `machine.timelapse.post_settings` |
| `/machine/timelapse/lastframeinfo` | GET | `machine.timelapse.lastframeinfo` |

Forge-X registers `objects/list` itself, as a remote endpoint with the path `/printer/objects/list`
and the RPC name `printer.objects.list`. Moonraker registers it when Klippy names it. That changes
who owns and filters it, but not the path. phobos registers this endpoint too.

Forge-X adds the notification `notify_timelapse_event` and these remote methods for Klippy:

- `feather_request_forge_x_update_status`
- `feather_start_forge_x_update`
- `feather_reset_forge_x_update`
- `timelapse_newframe`
- `timelapse_saveFrames`
- `timelapse_render`
- `timelapse_cancel_render`

phobos implements all seven names of Feather and timelapse. The coverage command does not count
remote methods.

Forge-X lacks the four routes `/server/analysis/*`, the two routes `/machine/td1/*` and
`/machine/update/upgrade`, which the newer Moonraker has. They are missing because the version is
older and has fewer components. phobos keeps them, and the Forge-X profile must not remove them to
make its API smaller.

phobos covers 121/121 endpoint paths of Forge-X, 129/129 RPC names and 28/28 notifications, and
123/123 paths, 130/130 RPC names and 27/27 notifications of Moonraker. All four fixed router paths
match. The fifth router route has a path that only exists at run time and is not counted. These
counts measure names, not complete behavior. CI checks the two baselines separately.

## Behavior tracker

The links point to the Forge-X source at `f2c3f27`. The checks of phobos use tests in Zig, loopback
connections, temporary files and simulated services. The new print macros, the camera captures and
the actions on services and updates were not tried on hardware.

### Timelapse

[`timelapse.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/timelapse.py)
limits the number of frames and the disk space, restores frames, and handles the confirmation that
the print head is parked, final frames, the cancellation of rendering and export, and changes of the
printer state.

phobos has its own implementation in `timelapse.zig`. Tests cover the capture, the end of a print,
the cancellation of a rendering, the confirmations of macros, the export as ZIP, stored settings and
output names that exist. A test with the real FFmpeg encodes and decodes a video and makes a
transformed preview. See [timelapse](../TIMELAPSE.md).

### Packaged G-code

[`gcode_3mf.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/file_manager/gcode_3mf.py)
accepts `.gcode.3mf`, selects `Metadata/plate_N.gcode` with `plateindex`, checks the MD5 sum if
there is one, and publishes through a temporary file.

phobos does this with `--compat forge-x`. It extracts stored and deflated entries as a stream and
checks CRC, MD5 and the selected plate before it replaces a file. HTTP tests cover fields after the
archive, metadata, malformed uploads, and that the old file is kept. See
[file management](../FILE_MANAGEMENT.md).

### Upload dialogs

[`GCode3MFUploadPrompt`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/file_manager/file_manager.py#L66)
shows extraction, processing and failures as prompts of Klippy, without an entry in the command
history. A prompt that fails must not make the upload fail.

phobos shows dialogs for extraction, processing, start and errors with quiet scripts whose text is
cleaned. It closes the prompt of the preparation before it starts a print. Errors can be dismissed,
and an upload does not fail when no prompt can be shown. How a real screen shows the prompts is not
verified.

### Print start with the stock firmware

[`klippy_apis.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/klippy_apis.py)
checks whether the stock configuration is included and the value of `print_leveling`. It then
selects `LEVELING_PRINT_FILE` or `NOLEVELING_PRINT_FILE`, and `SDCARD_PRINT_FILE` in all other
cases.

With the Forge-X profile, phobos builds the command in one place for starts from the printer API,
from uploads and OctoPrint, and from the queue. It reads `printer.cfg` and `mod_data/variables.cfg`
in the config root each time. Tests cover the choice of the macro and the escaping. PanelDue keeps
the translation of its protocol. No real print command was sent.

### Hidden objects

Forge-X removes configured objects from `objects/list`. Its paths for queries and subscriptions stay
proxies to Klippy.

phobos filters lists in both profiles. A query leaves out hidden objects in the default profile and
returns them in the Forge-X profile. Tests check both. Subscriptions over WebSocket stay a proxy.

### Excluded files

Forge-X removes configured `root/relative` entries from listings of directories and from recursive
listings.

phobos does this with `[file_manager] excludes`, also for everything below an excluded directory.
Tests cover lists, ZIP archives and ownership. Excludes only change listings. The checks of roots
and paths are separate.

### Service permissions

[`moonraker.asvc`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker.asvc)
allows `forge-x` and `guppyscreen`. Moonraker loads the list from the data path.

phobos loads `<data>/moonraker.asvc` in both profiles, removes the suffix `.service` and checks
names and their length. Without the file, the defaults stay. An invalid new list does not replace
the old one. Tests with failing allocations and random input cover the ownership of memory.

### Simple service provider

Forge-X runs `<script_path>/<service> <action>` with a configurable time limit.

phobos does the same with its bounded runner, for allowed services only. The internal action
`verify` is separate from the public start, stop and restart. The tests replace the commands. No
restart script of a printer was run.

### Check before an update

[`git_deploy.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/update_manager/git_deploy.py)
calls `verify` for the first managed service before it pulls. If that fails, the update stops.

phobos does this in the Forge-X profile before git changes anything. Tests with a local repository
cover a refusal before git runs, and the order of verification and restart after a success.

### Skipped automatic refresh

`base_deploy.py` recognizes a stored `last_cfg_hash` of `***skip***` and then does not refresh.

In the Forge-X profile phobos does not refresh such a source automatically. A refresh by request
still works. Tests with SQLite cover the choice of the profile and a missing marker.

### Feather status

[`feather_updates.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/feather_updates.py)
refreshes the configured source before it answers a request for the status.

phobos refreshes that source for such requests too, keeps the tokens, and reports when the refresh
fails or is not allowed. The checks of version, revision and idle state apply.

### Feather progress

Forge-X passes the intermediate `update_manager:update_response` events, the details of failures and
conflicts, and the message about the restart on to Feather.

phobos passes on the progress of the active source and token, with the message about the restart.
The details of git failures have a limit, and each conflicting path appears once. Tests cover
tokens, errors while an update runs, failures at the end, and which progress is passed on.

### The field `exists` in the history

Forge-X only checks whether a file with that name is there. It does not compare the modification
time that the metadata recorded.

phobos compares it, as Moonraker does. A job whose file was replaced after the print therefore has
`exists: false`, where Forge-X says true. If the metadata has no modification time, the name
decides.

### ZIP recovery

In Forge-X `main` (`d8c38d6`, after 1.4.2), `machine.update.recover` installs a web or zip source
again from the latest release of the configured repository, even if the install is invalid or has
the same version. It refuses a path inside a git checkout.

phobos does this with `--compat forge-x` (`recoverNet`). The default profile recovers only git
sources, as Moonraker does. Tests of `update_net.zig` cover a new install over a missing
`release_info.json` and the refusal of a `.git` directory.

### ZIP installation

Forge-X checks that a ZIP file is not empty and that its CRC is right before it removes the current
install.

phobos extracts and checks an archive in a separate directory before it replaces an install. Keep
this stronger protection. Tests in `update_net.zig` cover archives and failures.

### Serial components

PanelDue and WLED differ a lot from the Moonraker of 2025-01-24. Forge-X uses older code for serial
ports and HTTP, and removes `utils/async_serial.py`.

Differences in the source alone do not prove that the devices would notice. Compare the commands and
errors that can be seen from outside before you add a branch to the profile. Tests with real
accessories are still missing.

### Dependencies and platform

Forge-X uses `dbus_next` and changes the options for pip and the handling of system dependencies.

These choices of a Python program do not belong in phobos. Take over only what an external program
is seen to need. The separate runners for each platform and the limits on package operations stay.

### External programs

External clients and Python components inside Moonraker need separate tests. No compatibility
profile can load Python components. A future WASM host can offer hooks for extensions, but that
alone does not bring Obico, OctoEverywhere, Telegram Bot or other integrations to phobos.

## Startup profile

`--compat forge-x` turns on packaged G-code, the print macros of the stock firmware, queries that
return hidden objects, the check before an update, the marker that skips an automatic refresh, and
ZIP recovery. `--compat moonraker` is the default. The API dump names the selected profile.

Timelapse and Feather load in either profile if the configuration has the sections `[timelapse]` and
`[feather_updates]`. Both profiles load `moonraker.asvc`. Keep Forge-X's
`[file_manager] file_system_observer: none` on printers whose kernel has no inotify. The profile
does not override what the configuration says about a component.

Run phobos inside the Forge-X chroot for updates that use the scripts of Forge-X to verify and
restart services. See [service verification](../UPDATES.md#forge-x-service-verification).

These things are the same in both profiles. They are choices of phobos and, like its optional
components, no bugs of Forge-X:

- Path checks, archive limits, authorization, and the checks for a running print or update stay
  active.
- Reboot and shutdown of the host do nothing.
- phobos names itself `phobos` with the API version 1.5.0 and a placeholder for the Python version.
- If CAN is not available, the answer is an empty list.

## Checking again

Set `FORGE_X_SOURCE` to `.root/moonraker` in the Forge-X source that you check, and check its
revision yourself. These commands neither import Moonraker nor contact a printer:

```sh
PYTHONPATH=tools uv run --locked python -m api_scanner diff \
  --source "$FORGE_X_SOURCE" --baseline api/forge_x_surface.json
mkdir -p .scratch
zig-out/bin/phobos --compat forge-x -d "$PWD/.scratch/forge-x-api-data" --dump-api > .scratch/forge-x-api.json
PYTHONPATH=tools uv run --locked python -m api_scanner coverage \
  --baseline api/forge_x_surface.json --phobos .scratch/forge-x-api.json
```

`diff` returns 0 for the source at `f2c3f27`, and both coverage gates return 0. Review the behavior
and where the source comes from before you accept a new baseline.

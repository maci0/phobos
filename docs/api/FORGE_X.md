# Forge-X compatibility tracker

Tracks how Forge-X's modified Moonraker diverges from upstream Moonraker and how phobos handles each difference (most require `--compat forge-x`, see [Startup profile](#startup-profile)).

Forge-X has its own baseline [`api/forge_x_surface.json`](../../api/forge_x_surface.json) alongside upstream [`api/api_surface.json`](../../api/api_surface.json) (both must stay 100% name-covered; neither proves behavioral parity).

## Compared revisions

Initial comparison: 2026-10-24 against phobos v0.2.3 (`0f21ca77c7c1e8375c97cc5872a451b68b6a23c6`); features below ship since v0.3.0.

| Source | Revision | Scope |
| --- | --- | --- |
| Upstream Moonraker | [`9008485843740c93e0154ccbdac1fc2b02b03aaa`](https://github.com/Arksine/moonraker/tree/9008485843740c93e0154ccbdac1fc2b02b03aaa/moonraker) | Tracked upstream at comparison time (API 1.5.0). |
| Forge-X | [`f2c3f272d6e27400818a514d9d31d754eeb1b5e3`](https://github.com/DrA1ex/ff5m/tree/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker) | `1.4.2` branch `.root/moonraker` (API 1.4.0; `main` is a separate line). |
| Historical upstream ref | [`d4d2074466c834532b46c965beb233f6341e493a`](https://github.com/Arksine/moonraker/tree/d4d2074466c834532b46c965beb233f6341e493a/moonraker) | Upstream on 2025-01-24 (date Forge-X first tracked `.root/moonraker/server.py`; dated ref, not proven fork point). |

### Check of 2026-12-12

- Forge-X `1.4.2` at [`3e379e2aeba306d73ec208999a9a660f47a26eb0`](https://github.com/DrA1ex/ff5m/tree/3e379e2aeba306d73ec208999a9a660f47a26eb0/.root/moonraker) (SHA256 `6134119e29b004586cf7928b576ce1cd846ab4230c8120c7ba66ad1e8a46236b`, identical `.root/moonraker` to `1.4.2` tag [`daa334b`](https://github.com/DrA1ex/ff5m/tree/daa334babe10005cdba9eeecfbf3fce5f7fd69ec/.root/moonraker)): only changed `metadata.py` (line-start estimated-time match, already in phobos). Zero `api_scanner diff`, so baseline stays at `f2c3f27`. phobos tracks upstream `73e8d797660c`.
- Unreleased `main` at [`0a37a1a`](https://github.com/DrA1ex/ff5m/tree/0a37a1a305f38d443376eb08b610207796499774/.root/moonraker) (SHA256 `ef7bc4d1dab782e52665d2ab059f353849c9f9d615a47080454f6d040149ce97`): `update_manager.py`/`zip_deploy.py` (`d8c38d6`) added [ZIP recovery](#zip-recovery); zero `api_scanner diff`.

### Check of 2026-12-26

- Forge-X `main` at [`ef6988b861`](https://github.com/DrA1ex/ff5m/tree/ef6988b8619adceb19d7a506d1c3926119fbf65a) (also verified live on AD5M `192.168.0.150`): no `.root/moonraker` changes after `d8c38d6` (zero `api_scanner diff`).
- Forge-X `63e9dee312` added `moonraker_api=USER_DEFINED` alongside `MOONRAKER` and `DISABLED`, while continuing to invoke `/etc/init.d/S*` in every mode and requiring `S* stop` to finish before offline DB migrations in `.root/stop.sh`. `site/install.sh` and the manual `S90phobos` script now gate `start` on `USER_DEFINED`/`DISABLED` (or legacy `disable_moonraker=1`), wait up to 30 s for exit on `stop`, support `force-start`/`restart`/`try-restart`, and rotate `/data/logFiles/phobos.log` to `phobos.log.1` at 2 MiB.

### Archives and diff scope

`codeload.github.com` archives: Forge-X `9816949151eac0b7ae69843a8000dc3ea73950337bde6e7d58747fdaf828f75a`, historical upstream `0d4db0005107ec1f76f0032dadfd47aade95bb19f0075ddcd4de504de188257a`. Baseline commit was set explicitly because extracted archives inside another git repo would inherit the outer commit. Local checkout `95d1771d8161df5e93eacdf3ec501861e607e202` (`1.4.2-beta-4`) lacked later 3MF/error dialogs and was not used alone.

Excluding bytecode, caches, and `__version__.py`: 55/74 vs 73 files differ against `9008485` (mostly upstream drift); 19/71 vs 73 differ against 2025-01-24. Check history before treating older serial/dep code as Forge-X API features.

## Registered API differences

Forge-X scan (all components): 123 endpoints (121 literal + 2 dynamic), 129 RPC methods, 21 remote methods, 28 notifications, 5 router routes (4 literal), 6 static/upload routes.

Added endpoints:

| Added HTTP path | Requests | Added RPC names |
| --- | --- | --- |
| `/machine/timelapse/render` | POST | `machine.timelapse.render` |
| `/machine/timelapse/saveframes` | POST | `machine.timelapse.saveframes` |
| `/machine/timelapse/settings` | GET, POST | `machine.timelapse.get_settings`, `machine.timelapse.post_settings` |
| `/machine/timelapse/lastframeinfo` | GET | `machine.timelapse.lastframeinfo` |

Forge-X also registers `objects/list` directly (`/printer/objects/list`, `printer.objects.list`; changes ownership/filtering, not path; phobos registers it too), adds `notify_timelapse_event`, and adds 7 Klipper remote methods (all implemented in phobos; excluded from coverage gate): `feather_request_forge_x_update_status`, `feather_start_forge_x_update`, `feather_reset_forge_x_update`, `timelapse_newframe`, `timelapse_saveFrames`, `timelapse_render`, `timelapse_cancel_render`.

Forge-X omits newer upstream routes (`/server/analysis/*`, `/machine/td1/*`, `/machine/update/upgrade`); phobos retains them in both profiles.

Coverage (name registration only, checked separately in CI): 121/121 paths, 129/129 RPCs, 28/28 notifications (Forge-X); 123/123 paths, 130/130 RPCs, 27/27 notifications (upstream); 4/4 literal router routes.

## Behavior tracker

Links point to Forge-X `f2c3f27`. Verification uses Zig tests, loopback, temp files, and mocks; real print macros, camera captures, and printer service/update scripts remain unverified on hardware.

- **Timelapse** ([`timelapse.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/timelapse.py)): native `timelapse.zig` covers capture, limits, frame restore, print completion, cancel, macro confirmations, ZIP export, settings, non-clobbering filenames, and real-FFmpeg MP4/rotated-preview tests ([TIMELAPSE.md](../TIMELAPSE.md)).
- **Packaged G-code** ([`gcode_3mf.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/file_manager/gcode_3mf.py)): under `--compat forge-x`, streams stored/deflated `.gcode.3mf` (`Metadata/plate_N.gcode` via `plateindex`), checks CRC/MD5/plate before atomic replace ([FILE_MANAGEMENT.md](../FILE_MANAGEMENT.md)).
- **Upload dialogs** ([`GCode3MFUploadPrompt`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/file_manager/file_manager.py#L66)): sends sanitized quiet Klippy prompts (omitted from command history) for extract/process/start/error; closes before print start; prompt failure never fails upload (real screen rendering unverified).
- **Stock-firmware print start** ([`klippy_apis.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/klippy_apis.py)): under `--compat forge-x`, reads `printer.cfg` + `mod_data/variables.cfg` per start across printer API, uploads, OctoPrint, and queue to select `LEVELING_PRINT_FILE`, `NOLEVELING_PRINT_FILE`, or `SDCARD_PRINT_FILE` (PanelDue keeps its own translation; untested on real print).
- **Hidden objects**: filtered from `objects/list` in both profiles; queries exclude them in default profile and return them in Forge-X profile; WS subscriptions stay proxied.
- **Excluded files**: `[file_manager] excludes` filters configured `root/relative` entries and subtrees from listings and ZIPs (separate from root/path security checks).
- **Service permissions** ([`moonraker.asvc`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker.asvc)): both profiles load `<data>/moonraker.asvc` (allowing `forge-x`, `guppyscreen`), strip `.service`, validate names/lengths, keep defaults if absent, and never overwrite on invalid reload.
- **Simple service provider**: runs `<script_path>/<service> <action>` via bounded runner for allowed services only; internal `verify` separated from public start/stop/restart (mocked in tests; real printer scripts untested).
- **Pre-update verify** ([`git_deploy.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/update_manager/git_deploy.py)): `--compat forge-x` runs `verify` on the first managed service before `git` mutates anything, aborting on failure.
- **Skipped auto-refresh** (`base_deploy.py`): `--compat forge-x` skips automatic refresh when stored `last_cfg_hash == "***skip***"` (explicit refresh still runs).
- **Feather status & progress** ([`feather_updates.py`](https://github.com/DrA1ex/ff5m/blob/f2c3f272d6e27400818a514d9d31d754eeb1b5e3/.root/moonraker/components/feather_updates.py)): refreshes configured source on status request, preserves tokens, reports errors/disallowed refreshes, and forwards active-source `update_response` progress, bounded git failure/unique-conflict details, and restart messages.
- **History `exists` field**: phobos compares metadata mtime (matching upstream Moonraker, returning `exists: false` if file changed; Forge-X checks filename only; falls back to filename if metadata lacks mtime).
- **ZIP recovery** (`main` `d8c38d6`): `--compat forge-x` (`recoverNet`) reinstalls web/ZIP sources from latest release ignoring cached/local metadata while still refusing `.git` dirs (default profile recovers Git only).
- **ZIP installation & self-update**: phobos keeps stricter staging/CRC validation in a temp dir before replacement (`update_net.zig`). `[update_manager phobos]` (`type: zip`, `repo: maci0/phobos`, `path: /data/phobos`) defaults `managed_services` to `phobos` (unless `is_system_service: false`) and triggers delayed in-place `std.process.replace` self-restart after update/recover/rollback.
- **Serial components**: PanelDue/WLED source diffs vs 2025-01-24 reflect older Forge-X code; check observable wire behavior before adding profile branches (real accessories untested).
- **Dependencies/platform & external programs**: Python-specific `dbus_next`/pip changes are omitted; take over only what an external program is seen to need. Per-platform runners and package-operation limits stay. No profile loads Python Moonraker components; future WASM hooks alone will not run Obico/OctoEverywhere/Telegram Bot.

## Startup profile

`--compat forge-x` enables `.gcode.3mf`, stock print macros, hidden-object queries, pre-update `verify`, `***skip***` auto-refresh skip, and ZIP recovery (`--compat moonraker` default; reported in `--dump-api`).

`[timelapse]`, `[feather_updates]`, and `moonraker.asvc` load in either profile per config. Keep `[file_manager] file_system_observer: none` on kernels without inotify. Run inside Forge-X chroot for Forge-X update verify/restart scripts ([UPDATES.md](../UPDATES.md#forge-x-service-verification)).

Invariant across profiles: path/archive/auth/active-print/update guards; no-op host reboot/shutdown; `phobos` name, API `1.5.0`, placeholder Python version; empty CAN list when unavailable.

## Checking again

Set `FORGE_X_SOURCE` to `.root/moonraker` (verify revision manually; contacts neither Moonraker nor a printer):

```sh
PYTHONPATH=tools uv run --locked python -m api_scanner diff \
  --source "$FORGE_X_SOURCE" --baseline api/forge_x_surface.json
mkdir -p .scratch
zig-out/bin/phobos --compat forge-x -d "$PWD/.scratch/forge-x-api-data" --dump-api > .scratch/forge-x-api.json
PYTHONPATH=tools uv run --locked python -m api_scanner coverage \
  --baseline api/forge_x_surface.json --phobos .scratch/forge-x-api.json
```

`diff` exits 0 at `f2c3f27`; both coverage gates exit 0. Review behavior and provenance before accepting a new baseline.

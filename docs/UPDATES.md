# Software updates

Updates Git repos, web clients (Fluidd/Mainsail), and ZIP apps configured via `[update_manager <name>]`.

Refuses updates, recoveries, rollbacks, and refreshes during prints. Otherwise updates/recoveries/rollbacks serialize FIFO with <=8 queued (9th returns 503; duplicate active-target updates and refreshes during active mutations also return 503). Status calls never block (return cached status + `busy`). All fetches/commands have deadlines and run off Core.

## Updating phobos itself

Read [upgrade notes](../README.md#upgrading), then [download](../README.md#download-the-ad5m-binary), copy, stop old server, back up, and update `DAEMON` in boot script/launcher (keeping old binary for [rollback](../README.md#roll-back)).

ZIP-installed phobos in its own directory (e.g. `/data/phobos`, as created by `install.sh`) supports one-click Fluidd/Mainsail self-updates via `[update_manager phobos]` (`type: zip`, `repo: maci0/phobos`, `path: /data/phobos`; [BUILDS.md#moonraker-zip-packages](BUILDS.md#moonraker-zip-packages)). After v0.16.0, unless `is_system_service: false` is set, `[update_manager phobos]` defaults `managed_services` to `phobos` and schedules an in-place daemon self-restart (`server.restart` / `std.process.replace`, preserving its PID) once the update, recovery, or rollback finishes (after all sources complete during a full update).

## Git sources

### Update & rollback

Matches Moonraker checks; refuses (leaving untouched) detached HEAD, local commits absent from `origin/<branch>`, or modified tracked files. Otherwise fetches and fast-forwards (or hard-resets on rewritten remote history); stops if an untracked file would be overwritten. Deadlines: 300 s/Git step, 60 s refresh fetch. Final output line is Git's message.

Saves replaced commit/branch/version in `phobos_update_cache`; rollback checks out branch and runs `git reset --hard` (falls back to Moonraker's cached rollback state, else returns "Rollback not performed").

### Version selection

- `channel`: `dev` (default, branch tip), `stable` (newest final release tag), `beta` (newest non-alpha release tag). `stable`/`beta` consider only tags on the branch containing HEAD.
- `pinned_commit` (>=8 hex chars): overrides channel and stops updates at that commit (missing commit flags an anomaly). Neither channel nor pin downgrades.

### Status

Starts from Moonraker's cached `update_manager` DB record (never rewritten by phobos) and refreshes live from readable repos: branch, versions, hashes, commits behind, dirty/detached flags, `repo_detected`, `is_valid`, `warnings`, `anomalies` (`rollback_version` from stored rollback state).

Configured path must be the work-tree root (else warns "No git repo detected at configured path"). Matching Moonraker:
- `is_dirty`: tracked modifications (`git describe --dirty`).
- `is_valid`: detected repo, known branch + upstream, not dirty/detached/diverged (`HEAD` ancestor of tracked remote).
- Dirty/detached adds a warning; divergence, non-`primary_branch`, non-`origin` remote URL, or untracked `.py`/`.c`/`.cpp` files add anomalies (`report_anomalies: false` suppresses).
- Any untracked file clears `pristine`.
- Displayed URLs strip credentials/tokens.

## Pathless or invalid sources

`klipper` and `moonraker` lack paths (treated as unidentifiable): status `{}`, single update returns `ok` no-op, full update skips them, recover/rollback refused.

Sections missing `path` or with invalid options (e.g. malformed `pinned_commit`) log + warn in `server.info` and are dropped completely (never falling back to a built-in source past a rejected pin). An invalid option in `[update_manager]` disables all updates.

## Managed services

Git/ZIP sources read `managed_services` (accepts own name, `klipper`, `moonraker`; defaults to own service if allowed unless `is_system_service: false`, including `phobos` for `[update_manager phobos]` ZIP sources). Web clients have no services. Successful Git/ZIP changes, recoveries, or rollbacks restart managed services via machine provider (no-op Git updates skip restarts; provider failure returns error). When `"phobos"` is in `managed_services`, phobos routes that restart through its own delayed in-place `server.restart` (`std.process.replace`) instead of the external service provider, running it after all other sources finish in full updates so the final completion notification and HTTP response flush first.

## Forge-X paths and service verification

If an absolute path is absent on the host, phobos checks `/data/.mod/.forge-x<path>` (resolving chroot paths like `/root/www` and `/root/guppyscreen`; existing host paths win).

Full Forge-X self-updates require running inside the Forge-X chroot (`--compat forge-x` falls back to chroot Git since v0.5.0, but Forge-X's own service scripts need chroot Git/curl to verify OTA fit; successful update reboots printer). If UI stalls at **Verifying service forge-x...**, inspect `/machine/update/status` (`busy: false` + pending commits = idle) and test outside chroot:

```sh
chroot /data/.mod/.forge-x /opt/config/mod/.root/forge-x verify
```

If that passes while phobos ran on the host, switch to running inside the chroot ([README](../README.md#run-on-a-forge-x-printer)).

## Web and ZIP packages

### Version selection

Reads installed `release_info.json` (Fluidd/Mainsail may use `.version` + manifest); configured repo must match package repo. Refresh queries GitHub Releases for a matching ZIP (honoring `asset_name`); `remote_version` = `tag_name` or `name`; `channel: beta` includes prereleases (`stable`/`dev` take latest stable). Updates reuse Moonraker's cached `remote_version`/`dl_info` when present; new cache writes go to `phobos_update_cache` under hex-encoded source names (preventing dotted-name path collisions) while still reading valid legacy Moonraker records.

### Download and unpacking

Downloads to a private sibling dir (120 s timeout, <=128 MiB compressed). Unpacks via `std.zip`, checking every CRC32 (<=512 MiB unpacked, <=16,384 entries); rejects absolute/escaping paths, backslashes, `.git`, duplicates, symlinks, and special files; preserves executable bit, strips special bits.

`persistent_files` (newline- or comma-separated; spaces are part of paths) copies existing files/dirs without following symlinks into the new install (absent paths keep new package files; release metadata cannot be persisted).

### Recovery

Upstream parity: Git-only (`soft` restores tracked files, checks out `primary_branch`, resets to `origin/<branch>` if HEAD not contained; `hard` runs `git reset --hard HEAD && git clean -fd`, no re-clone). Under `--compat forge-x`, web/ZIP sources also recover by fetching and installing the latest GitHub release ignoring cached/local metadata (still refuses dirs containing `.git`).

### Installation, rollback, and crash repair

Replaces install dir via same-parent renames, keeping prior version at `.<dir>.phobos-rollback`. Rollback validates and swaps both offline (no GitHub contact). Failed swap restores both; failed service restart leaves new version + backup and returns error.

Because multi-rename replacement is non-atomic, startup and every status/refresh/update/rollback auto-repairs interrupted swaps: restores missing target from rollback, moves staged rollback back to `.<dir>.phobos-rollback`, cleans `.phobos-update-*` (preserving dirs holding another source's install or v0.11.0-and-older displaced installs), and finishes interrupted rollbacks. Manual web-client removal must also delete `.<dir>.phobos-rollback`.

## Limits and tests

No package runner (`apt`/`pip` require an injected runner; never invoked by default). Auto-refresh windows use host timezone + future DST via C `localtime_r` ([STDLIB.md](STDLIB.md)). Automated tests use loopback HTTP, temp dirs, temp Git repos, and injected callbacks (`builtin.is_test` blocks real host reboot/shutdown).

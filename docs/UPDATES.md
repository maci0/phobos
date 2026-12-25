# Software updates

Update commands run off Core, serialized by the command mutex. Printing or an active update rejects new mutations. All Git/local commands carry full deadlines.

- **Managed services**: Git/ZIP sources read `managed_services` (own name, `klipper`, `moonraker`; defaults to allowed own service unless `is_system_service: false`). Web clients manage none. Successful Git/ZIP changes, recovery, and rollback restart managed services after releasing the command mutex (unchanged Git updates skip restarts). Provider failures propagate.
- **Git updates**: follows Moonraker checks (refuses detached HEAD, unpushed local commits, dirty tracked files, or overwriting untracked files). Fetches and fast-forwards checked-out branch (hard-resets rewritten remotes). Timeouts: 300 s/step, 60 s refresh fetch. Rollback stores replaced commit/branch/version in `phobos_update_cache` (falls back to Moonraker cached record, else `"Rollback not performed"`).
- **Channels & pins**: `channel` = `dev` (default, branch tip), `stable` (final release tags), or `beta` (all tags except alphas). `pinned_commit` (≥8 hex digits) overrides channel and stops updates at that commit (missing commit adds anomaly). Neither moves backwards.
- **Git status**: starts from Moonraker cached `update_manager` record (never rewritten), overlays live repo state (branch, versions, hashes, dirty/detached, commits behind, `repo_detected`, `is_valid`, `warnings`, `anomalies`; work-tree top must match path). `is_dirty` = tracked changes (`git describe --dirty`); `is_valid` requires detected repo, known branch/upstream, not dirty/detached/diverged. Dirty/detached warn; divergence, non-`primary_branch`, non-`origin` URL, and untracked `.py`/`.c`/`.cpp` add anomalies (untracked clears `pristine`; `report_anomalies: false` empties list). Credentials stripped from URLs.
- **Invalid/missing entries**: `klipper`/`moonraker` without path return `{}` status, no-op `ok` update, skipped in full update, refused on recover/rollback. An `[update_manager <name>]` missing `path` or with bad options (e.g. malformed `pinned_commit`) is omitted with warning in log/`server.info` (no built-in fallback). Bad option in `[update_manager]` disables all updates.
- **Queueing & status**: while busy, status returns last payload + current `busy` flag. Updates/recoveries/rollbacks run FIFO (queue ≤8; overflow, duplicate active item, or refresh while busy returns 503).
- **Forge-X chroot path fallback**: missing absolute paths fall back to `/data/.mod/.forge-x<path>` (existing host paths unchanged).

## Forge-X service verification

Under `--compat forge-x`, Git falls back to chroot Git if missing on host; service scripts still run in the daemon environment, so run Phobos inside the Forge-X chroot for full OTA updates (`forge-x` runs `verify` via Git/curl before pulling, and reboots on restart). If UI stalls at **Verifying service forge-x...**, check `/machine/update/status` (`busy: false` with pending commits means no active update) and test:
```sh
chroot /data/.mod/.forge-x /opt/config/mod/.root/forge-x verify
```
If it succeeds and Phobos ran on the host, switch to the chroot launcher ([Forge-X guide](../README.md#run-on-a-forge-x-printer)).

## Web and ZIP packages

Reads `release_info.json` (or `.version` + manifest for Fluidd/Mainsail); configured repo must match bundle identity. Refresh picks GitHub release ZIP (honoring `asset_name`; `remote_version` from `tag_name` or `name`; `channel: beta` includes prereleases; `stable`/`dev` take latest stable). Updates check Moonraker's cached `remote_version`/`dl_info` first. New records live in `phobos_update_cache` under hex source-name keys (avoids dotted-path collisions; legacy Moonraker records remain read fallback).

Downloads stream to private sibling dir (2 min deadline, 128 MiB compressed limit). `std.zip` extraction checks CRC32, ≤512 MiB output, ≤16,384 entries; rejects absolute paths, traversal, backslashes, `.git`, duplicates, links, special files; keeps exec bit, drops special bits. `persistent_files` (newline/comma-separated; spaces preserved) copies existing files/dirs without following links (never overwrites release metadata).

Recovery is git-only (soft: restore modified, checkout `primary_branch`, keep if on `origin/<branch>` else reset; hard: `git reset --hard HEAD && git clean -fd`, no re-clone). Under `--compat forge-x`, web/zip sources also recover by fetching/staging the repo's latest release (ignoring cache/metadata; refuses `.git` dirs).

Staged dir replaces install via same-parent renames (previous install kept at `.<dir>.phobos-rollback`; rollback swaps without downloading; service failure preserves both and returns error). Because replacement is 2–3 renames, startup and every status/refresh/update/rollback repairs interrupted states (restores rollback to missing path, moves staged copy to rollback path, cleans `.phobos-update-*`, finishes interrupted rollback). Staging dirs holding another source's install or pre-v0.12 displaced installs are preserved.

Tests use loopback HTTP, temp dirs/repos, or injected callbacks. No package runner installed (`apt`/`pip` require injected runner). Reboot/shutdown remain no-ops. Auto-refresh windows use host local timezone + DST via C `localtime_r` ([STDLIB.md](STDLIB.md)).

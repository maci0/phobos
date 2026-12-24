# Software updates

Update commands run outside Core and serialize through the update manager's
command mutex. Printing or an existing update rejects a new mutation. Git fetches
and local commands have complete process deadlines.

Git and zip sources read `managed_services`; accepted values are the updater's
own name, `klipper`, and `moonraker`. Without that option, an allowed own service
is managed unless `is_system_service: false`. Web clients manage no services.
Successful Git or ZIP changes, recovery and rollback restart managed services through
the machine provider after releasing the command mutex. An unchanged Git update
does not restart services. Provider failures reach the update caller.

A Git update follows Moonraker's checks. It refuses a detached HEAD, local
commits that `origin/<branch>` lacks, and modified tracked files, leaving the
checkout as it is. Otherwise it fetches and fast-forwards the checked-out branch;
a remote whose history was rewritten is followed with a hard reset. An untracked
file that the update would overwrite stops it. Each Git step may take 300 seconds,
a refresh fetch 60. The completion line carries Git's message. The replaced
commit, its branch and version are stored in `phobos_update_cache`; rollback
checks out that branch and hard-resets it to that commit. Without a Phobos record
it uses the rollback state in Moonraker's cached record, and with neither it
reports "Rollback not performed".

`channel` decides what a Git source follows. `dev`, the default, takes the branch
tip. `stable` and `beta` take the newest release tag on the branch that contains
the current commit: `stable` only final versions, `beta` everything but alphas.
`pinned_commit` (8 or more hex digits) replaces the channel and stops updates at
that commit; one that is not in the repository adds an anomaly to the status.
Neither moves a checkout backwards.

Git status starts from Moonraker's cached `update_manager` database record when
one exists. Phobos never rewrites that record, so for a readable repository the
branch, versions, hashes, dirty and detached state and the commits-behind list
come from the repository on every status request, as do `repo_detected`,
`is_valid`, `warnings` and `anomalies`. A repo is detected only when the
configured path is its work-tree top; otherwise status warns "No git repo
detected at configured path". As in Moonraker, `is_dirty` means tracked changes
(`git describe --dirty`), and `is_valid` requires a detected repo with a known
branch and upstream commit that is not dirty, detached or diverged (HEAD not an
ancestor of the tracked remote branch). Dirty and detached trees add warnings;
divergence, a branch other than `primary_branch`, a remote URL other than
`origin`, and untracked `.py`/`.c`/`.cpp` files add anomalies, and untracked files
clear `pristine`. `report_anomalies: false` leaves the list empty. URLs are shown
without user names, passwords or tokens. `rollback_version` comes from the stored
rollback state; the remaining fields stay as cached.

`klipper` and `moonraker` have no path, so there is no repository to look at.
As in Moonraker for an installation it cannot identify, their status is `{}`, an
update answers `ok` without doing anything, a full update leaves them out, and
recover and rollback are refused. An `[update_manager <name>]` section without
`path` or with a bad option, such as a malformed `pinned_commit`, is left out with
a warning in the log and in `server.info`. No source of that name remains, not even
a built-in one, so nothing is updated past a pin that was refused. A bad option in
`[update_manager]` turns off all updates.

While an update, rollback or refresh runs, a status request returns the last
payload with the current `busy` flag instead of waiting for the end.

Updates, recoveries and rollbacks run one at a time, in the order requested, and
up to 8 wait. One more is refused with 503, and so are a second update of an item
that is being updated and a refresh while any of them runs.

An absolute path that is missing on the host is read from the same path under
`/data/.mod/.forge-x`. Forge-X names `/root/www` and `/root/guppyscreen` from
inside that chroot, and a host-started daemon does not see them. A path that
exists on the host is unchanged.

## Forge-X service verification

In v0.5.0, Git commands in Forge-X compatibility mode fall back to the
chroot's Git when Phobos cannot find Git on the host. Forge-X's separate
service scripts still run in the daemon's environment. Run Phobos inside the
Forge-X chroot for the complete update workflow. The `forge-x` service
uses Git and curl to verify OTA compatibility before the updater changes
the checkout. Its restart action reboots the printer after a successful update.

If the UI stops at **Verifying service forge-x...**, check
`/machine/update/status`. If `busy` is `false` and commits are still pending,
there is no active update. Run the version check from the printer's host shell
to see its output.

```sh
chroot /data/.mod/.forge-x /opt/config/mod/.root/forge-x verify
```

If this succeeds and Phobos was started on the host, switch to the chroot
launcher before retrying the update. See the [Forge-X installation guide](../README.md#run-on-a-forge-x-printer).

## Web and ZIP packages

Web and ZIP sources read their installed `release_info.json`. Fluidd and Mainsail
web installs can instead use `.version` with their manifest. The configured repo
must match the bundle identity. Refresh selects a GitHub release ZIP, respecting
the installed `asset_name` when present; `remote_version` is the release
`tag_name`, or its `name` when the tag field is absent. `channel: beta` also
takes prereleases; `stable`, the default, and `dev` follow the latest stable
release. Updates first use Moonraker's cached
`remote_version` and `dl_info`, so an existing cached asset needs no API refresh.
New client records use the `phobos_update_cache` database namespace with hex
source-name keys. This keeps `foo.bar` separate from `foo` despite the database's
dotted-path string API. Valid legacy Moonraker records remain a read fallback.

Downloads stream to a private sibling directory with a two-minute deadline and
a 128 MiB compressed-size limit. Extraction uses `std.zip`, verifies CRC32, and
limits output to 512 MiB and 16,384 entries. Absolute paths, traversal, backslashes,
Git directories, duplicate files, links and special file types are rejected.
Regular-file permission bits retain executability and discard special bits.
`persistent_files` lists paths relative to the install, one per line or separated
by commas; a space belongs to the path. Existing regular files and directories
are copied without following links. Release metadata cannot be preserved over
the new bundle. Missing persistent files keep the bundle's defaults.

Recovery is git-only, as in Moonraker. A soft recovery restores modified files,
checks out `primary_branch` and keeps the current commit when `origin/<branch>`
contains it, else resets to that branch. A hard one runs `git reset --hard HEAD`
and `git clean -fd`; Phobos does not clone again. Under `--compat forge-x` a web or zip
source also recovers: the configured repository's latest release is fetched
from the release API (the cached release and the installed metadata are not
used) and installed through the same staging, even over an invalid install or
the same version. An install directory containing `.git` is still refused.

The complete staged directory replaces the installed directory with same-parent
renames. A failed publish restores the current install and its prior backup.
The previous install remains at `.<directory>.phobos-rollback`; rollback swaps
the two validated versions without downloading or contacting GitHub. Service
failure leaves the installed version and backup available and returns an error.
The replacement is two or three renames, not one transaction. A crash, a power
loss or a failed rename between them can leave the path missing or the rollback
copy inside a staging directory. The daemon repairs that at startup, and every
status, refresh, update or rollback of the source repairs it too: the rollback
copy returns to a missing path, a copy in staging returns to
`.<directory>.phobos-rollback`, and `.phobos-update-*` directories are removed. A
rollback that was cut short is completed. So removing a web client by hand means
removing its rollback copy as well. A staging directory that holds the install of
another source, or one from v0.11.0 or older with a displaced install, stays.

Automated download, extraction, install, rollback and service tests use loopback
HTTP, owned temporary directories, temporary Git repositories, or injected callbacks.

The daemon installs no package runner. Apt and pip commands require an injected
runner and are never executed by default. Machine reboot and shutdown remain
deliberate no-ops. Managed services can perform their own restart actions.

Automatic refresh windows use the host's local timezone, including DST rules
beyond the final TZif transition. The C `localtime_r` adapter owns the platform
time types; see [standard library choices](STDLIB.md).

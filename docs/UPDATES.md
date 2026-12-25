# Software updates

phobos can update Git checkouts, web clients such as Fluidd and Mainsail, and programs that come as a
ZIP file. Each one has an `[update_manager <name>]` section in the configuration. Web interfaces show
the updates and start them.

During a print, phobos refuses updates, recoveries, rollbacks and refreshes (checks for new versions).
Otherwise updates, recoveries and rollbacks run one at a time, in the order requested, and up to 8
wait. One more is refused with 503. So are a second update of an item that is being updated, and a
refresh while any of them runs. A status request does not wait: it returns the last status with the
current `busy` flag.

Every fetch and every local command has a deadline. The work does not hold the lock that other
requests need, so phobos still answers them.

## Updating phobos itself

Read the [upgrade notes](../README.md#upgrading), then install the new release in the same way as the
first one. On Forge-X that means: [download it](../README.md#download-the-ad5m-binary), copy it to the
printer, stop the old server, make a backup, and write the new path into the boot script or launcher,
because the path contains the version. The old executable stays in place for a
[rollback](../README.md#roll-back).

A phobos that was unpacked from its ZIP package into a directory of its own, such as `/data/phobos`,
can also have an `[update_manager]` entry. The [build guide](BUILDS.md#moonraker-zip-packages) describes
the package.

## Git sources

### What an update does

A Git update follows Moonraker's checks. It refuses these checkouts and leaves them as they are:

- one with a detached HEAD
- one with local commits that `origin/<branch>` lacks
- one with modified tracked files

Otherwise it fetches and fast-forwards the branch that is checked out. If the history on the remote
was rewritten, it follows with a hard reset. An untracked file that the update would overwrite stops
it. Each Git step may take 300 seconds, and the fetch of a refresh 60. The last line of the output
has Git's own message.

phobos stores the replaced commit with its branch and version in `phobos_update_cache`. A rollback
checks out that branch and resets it to that commit with `git reset --hard`. Without a record of its
own, phobos uses the rollback state in Moonraker's cached record. With neither, it reports "Rollback
not performed".

### Which version it takes

`channel` decides what a Git source follows:

- `dev`, the default, takes the tip of the branch.
- `stable` takes the newest release tag of a final version.
- `beta` takes the newest release tag of any version except alphas.

`stable` and `beta` look only at tags on the branch that contain the current commit.

`pinned_commit` replaces the channel and stops updates at that commit. It needs 8 or more hex digits.
If the commit is not in the repository, the status shows an anomaly. Neither a channel nor a pin
moves a checkout backwards.

### Status

The status starts from Moonraker's cached `update_manager` record in the database, if there is one.
phobos never rewrites that record. As long as the repository is readable, these come from the
repository at every request:

- the branch, the versions, the hashes and the list of commits behind
- whether the checkout is dirty or detached
- `repo_detected`, `is_valid`, `warnings` and `anomalies`

`rollback_version` comes from the stored rollback state. The other fields stay as cached.

The configured path must be the top of the work tree. Otherwise no repository counts as detected, and
the status warns "No git repo detected at configured path". As in Moonraker:

- `is_dirty` means changes to tracked files (`git describe --dirty`).
- `is_valid` needs a detected repository with a known branch and upstream commit. The checkout must
  not be dirty, detached or diverged. Diverged means that HEAD is not an ancestor of the remote
  branch it tracks.
- A dirty or detached checkout adds a warning.
- These add an anomaly: divergence, a branch other than `primary_branch`, a remote URL other than
  `origin`, and untracked `.py`, `.c` or `.cpp` files.
- Untracked files clear `pristine`.
- `report_anomalies: false` leaves the list of anomalies empty.

URLs are shown without user names, passwords or tokens.

## Sources without a path or with a bad option

`klipper` and `moonraker` have no path, so there is no repository to look at. phobos treats them
as Moonraker treats an installation that it cannot identify. The status is `{}`, an update answers
`ok` and does nothing, and a full update leaves them out. Recover and rollback are refused.

An `[update_manager <name>]` section without `path`, or with a bad option such as a malformed
`pinned_commit`, is left out. The log and `server.info` show a warning. No source of that name
remains, not even a built-in one, so nothing is updated past a pin that was refused. A bad option in
`[update_manager]` itself turns off all updates.

## Services that restart after an update

Git and ZIP sources read `managed_services`. It accepts the updater's own name, `klipper` and
`moonraker`. Without the option, phobos manages the source's own service if that service is allowed,
unless `is_system_service: false` is set. Web clients have no services.

A successful Git or ZIP change, recovery or rollback restarts these services through the machine
provider. A Git update that changed nothing restarts nothing. If the provider fails, the caller of
the update gets the error.

## Forge-X paths

If an absolute path is missing on the host, phobos reads the same path under `/data/.mod/.forge-x`.
Forge-X names `/root/www` and `/root/guppyscreen` as they appear inside that chroot, and a phobos
started on the host does not see them there. A path that exists on the host is used as it is.

## Forge-X service verification

Updates of Forge-X itself work completely only when phobos runs inside the Forge-X chroot. Since
v0.5.0, with `--compat forge-x`, phobos uses the Git of the chroot when it finds none on the host.
Forge-X's own service scripts run in the environment that phobos was started in. The `forge-x`
service needs Git and curl there, to check that an over-the-air (OTA) update fits before the checkout
is changed. After a successful update its restart action reboots the printer.

If the web interface stops at **Verifying service forge-x...**, look at `/machine/update/status`. No
update is running if `busy` is `false` and commits are still pending. Run the check yourself in a
shell on the printer, outside the chroot, to see its output:

```sh
chroot /data/.mod/.forge-x /opt/config/mod/.root/forge-x verify
```

If the check succeeds and phobos was started on the host, start it from the chroot instead and try
the update again. The [Forge-X installation guide](../README.md#run-on-a-forge-x-printer) shows how.

## Web and ZIP packages

### Which release it takes

Web and ZIP sources read the `release_info.json` of the installed package. Fluidd and Mainsail
installations can use `.version` with their manifest instead. The configured repository must match
the one that the package names.

A refresh looks for a ZIP in the GitHub releases of that repository and takes the installed
`asset_name` into account when there is one. `remote_version` is the `tag_name` of the release, or
its `name` when there is no tag. With `channel: beta`, prereleases count too. `stable`, the default,
and `dev` take the latest stable release.

An update first uses the `remote_version` and `dl_info` that Moonraker cached, so it needs no refresh
when they are there. New records go to the database namespace `phobos_update_cache`, under the source
name in hex. That keeps `foo.bar` apart from `foo`, because the database reads dots in a key as a
path. phobos still reads valid older records of Moonraker.

### Download and unpacking

A download goes to a private directory beside the installation. It has a deadline of two minutes and
may have 128 MiB compressed. Unpacking uses `std.zip`, checks the CRC32 of every file and stops at
512 MiB or 16,384 entries. phobos refuses an archive that contains absolute paths, paths that lead out
of the directory, backslashes, Git directories, duplicate files, links or special files. Files keep
their permission to execute and lose special permission bits.

`persistent_files` lists paths inside the installation that survive the update. Write one per line,
or separate them with commas; a space belongs to the path. phobos copies existing files and
directories into the new version and does not follow links. A path that does not exist keeps what the
new package brings. The release metadata cannot be kept this way.

### Recovery

As in Moonraker, only Git sources recover:

- A soft recovery restores modified files and checks out `primary_branch`. It keeps the current
  commit if `origin/<branch>` contains it, and otherwise resets to that branch.
- A hard recovery runs `git reset --hard HEAD` and `git clean -fd`. phobos does not clone again.

With `--compat forge-x`, a web or ZIP source recovers too. phobos asks the release API for the latest
release of the configured repository and installs it in the same way as an update. It ignores the
cached release and the installed metadata, so this also works over an invalid installation or the
same version. A directory that contains `.git` is still refused.

### Installation and rollback

The unpacked directory takes the place of the installed one by renames in the same parent directory.
The previous version stays at `.<directory>.phobos-rollback`. A rollback swaps the two versions after
checking both. It downloads nothing and does not contact GitHub. If the new version cannot be put in
place, the current installation and its older backup are put back. If a service fails to restart, the
new version and the backup both stay and the update returns an error.

The replacement takes two or three renames and is not one transaction. A crash, a power loss or a
failed rename in between can leave the path missing, or the rollback copy inside a staging directory.
phobos repairs that at startup, and also at every status, refresh, update or rollback of the source:

- The rollback copy returns to a missing path.
- A copy in a staging directory returns to `.<directory>.phobos-rollback`.
- Directories named `.phobos-update-*` are removed. One that holds the installation of another
  source stays, and so does one from v0.11.0 or older with a displaced installation.
- A rollback that was cut short is completed.

To remove a web client by hand, therefore remove its rollback copy as well.

## Limits and tests

phobos includes no runner for packages. `apt` and `pip` commands need an injected runner and are never
run by default. Rebooting and shutting down the machine do nothing on purpose. Managed services can
have restart actions of their own.

Automatic refresh windows use the local timezone of the host, including rules for daylight saving
time beyond the last transition in the timezone file (TZif). The C function `localtime_r` supplies
them; see [standard library choices](STDLIB.md).

The automated tests of download, unpacking, installation, rollback and services use HTTP on loopback,
their own temporary directories, temporary Git repositories or injected callbacks.

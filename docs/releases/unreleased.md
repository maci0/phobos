# phobos, changes since v0.11.0

These changes are on `main` and in no release. They were tested with simulated
devices and Klippy fixtures on virtual machines, not on a printer.

## Upgrade notes

- `[update_manager]` clients of type `web` and `zip` with `channel: dev` no longer
  take prereleases. `channel: beta` does.
- `persistent_files` takes one path per line, or a comma-separated list. A path that
  does not exist and looks like several names logs a warning.
- An `[update_manager <name>]` section without `path` is skipped with a warning.
  `klipper` and `moonraker` without a path report an empty status and are not updated.
- Git updates refuse a checkout that is modified, detached or diverged. They no
  longer reset it. `channel` and `pinned_commit` are followed for git sources.
- `/machine/device_power/on` and `/off` with several devices fail at the first device
  that cannot be switched. Before, the failure was hidden.
- A power device with a blank or zero `timer` is loaded. v0.11.0 skipped it.
- `DELETE /server/job_queue/job` without ids, and a jump to an unknown job, answer
  400.
- A move into a directory that already holds that name, a copy of a directory onto an
  existing one, and requests into `.git` directories are refused.
- `server.info` names the component of every configured section. Mainsail and Fluidd
  therefore show power devices, sensors and Spoolman, which they hid before. Sections
  that phobos does not support, and misspelled ones, appear in `failed_components`,
  which both clients show as a message.
- A bad option in an optional section (`[spoolman]`, `[paneldue]`, `[td1]`,
  `[analysis]`, `[timelapse]`, `[octoprint_compat]`, `[update_manager]` and others) no
  longer stops the start. The component is off, its endpoints answer 404, and
  `server.info` lists it with a warning that names the section and the option.
  A bad option in `[server]` or `[authorization]` still stops the start.
- A missing or unknown power `type` turns off all power devices, as in Moonraker.
  MQTT power devices and sensors need an `[mqtt]` section.
- An unknown `channel` in `[update_manager <name>]` turns that entry off, including
  the built-in entry of the same name.
- `server.info` fills `warnings` with problems found in the configuration, and
  `missing_klippy_requirements` with `virtual_sdcard`, `display_status` or
  `pause_resume` when `printer.cfg` lacks them.
- Clients get `notify_user_created`, `notify_user_deleted` and
  `notify_user_logged_out`, which were never sent before.
- `/klippysocket` connections count towards `max_websocket_connections`.
- `server.restart` restarts phobos under the same process id. Before, it answered `ok`
  and did nothing. During a print, also a paused one, it answers 409, and while an
  update runs 503. It starts the file that phobos was started from, so a binary
  replaced at that path takes effect.

## Security

- Logout and deletion of a user end the `/klippysocket` connections that the user
  opened. Until this change is installed, restart phobos after deleting a user.
- `server.config` redacts whole URL passwords and every credential in a query.
- A JWT is accepted only from the `Bearer` scheme. Ambiguous HTTP framing is refused.
- Downloads for updates refuse a redirect from https to http.

## Data loss and lost prints

- A folder move between filesystems that could not finish deleted files that were
  not copied yet. The copy is now complete before anything is deleted, and is kept
  when the source cannot be removed.
- With `queue_gcode_uploads`, a file uploaded again after its first job had been
  printed was reported as queued and was not.
- An upload that arrived during a move of its folder was answered with success and
  then deleted.
- A pause while a queued job was starting could print it twice.
- An HTTP body or upload that ends early is an error, not a complete file.
- A web or zip installation that was interrupted between its two renames is repaired.
- An update stopped by a shutdown or a timeout no longer leaves `.git/index.lock`,
  which made every later update fail.

## Requests, stops and shutdown

- `printer.emergency_stop` overtakes pending requests, also when all connections are
  in use. See the measurements in the [ledger](../PROVENANCE.md).
- Requests of one WebSocket start in the order sent. File changes of all clients run
  one at a time in the order requested, as in Moonraker. Uploads and rescans do not
  hold up other changes while the estimator runs.
- Pending WebSocket requests share a memory limit of 2 MiB.
- `SIGTERM` records the running job. Connections still open after 2 s no longer hold
  the exit.

## History

- The running job is in the history list and can be deleted. Auxiliary totals survive
  a restart. A job keeps the metadata of its file.

Known limits are in [TODO.md](../../TODO.md).

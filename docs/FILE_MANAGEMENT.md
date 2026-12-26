# File management

Every file access goes through a checked handle of its registered root (`Resolved`); root escapes (including via thumbnail symlinks) are refused. `.git` access returns 403, listings show empty permissions for `.git`, and flat file lists omit its contents. Uploads and generated files fsync before atomic replacement.

## Uploads

Single file per upload; form fields may precede or follow the file. `checksum` (hex SHA-256) mismatch returns 422 and publishes nothing. Staging stays private until the full form validates (truncated uploads or failed conversions preserve existing files); matching final names stage once.

Success returns 201 with `Location` header and bare `{item, action}`, plus `print_started` and `print_queued` for `gcodes` uploads (both `false` unless printing requested; `/api/files/local` matches). Every upload emits `create_file` (even on overwrite).

### Print after an upload

`print=true` starts printing if Klippy is ready and idle. With `[file_manager] queue_gcode_uploads: true` (default `false`), unstartable/refused prints enqueue instead; OctoPrint select-to-print shares the queue (204 started/queued, 409 otherwise).

Metadata scan and print start run after publish (failure does not revert the file). Before making new data visible, phobos re-verifies under Core that no print has the file loaded.

### Forge-X `.gcode.3mf` files

Under `--compat forge-x`, `.gcode.3mf` uploads to `gcodes` unpack `Metadata/plate_N.gcode` to `.gcode` (multi-plate archives require `plateindex`).

Supports stored and deflated entries; verifies plate selection, CRC32, and optional MD5 sidecar before replacing the target (MD5 sidecar prepends `; MD5:`). Rejects symlinks/special entries, duplicate selected plates, corrupt archives, and MD5 mismatches. Limits: 2 GiB archive, 2 GiB selected G-code, 4,096 entries.

Emits sanitized Klipper prompts (excluded from command history) during unpack/process/start and on failure; prompt delivery failures do not abort upload, and prompts close before print macros run ([FORGE_X.md](api/FORGE_X.md)).

## Thumbnails

Decodes `thumbnail` (PNG) and `thumbnail_JPG` blocks into `<gcode dir>/.thumbs/<stem>-<width>x<height>.<png|jpg>`. Metadata returns `width`, `height`, decoded `size`, and `relative_path`; `server.files.thumbnails` returns `thumbnail_path` relative to `gcodes` (served via `/server/files/gcodes/...`).

Deleting or moving G-code removes its thumbnails (re-created on next metadata request after move). Invalid base64, mismatched sizes, or zero dimensions are skipped. QOI conversion and auto-generated 32x32 thumbnails are omitted (no image codec).

## Metadata

Follows Moonraker slicer rules (`gcode_metadata.zig`): the slicer identified in the header determines parsed comment fields; unsupported fields are omitted.

Reads 256 KiB from each end (up to 1 MiB from start if needed to avoid cutting a thumbnail; Moonraker reads 1 MiB at each end). Lists >100 entries or text >10 KiB drop the field and append `{field, message}` to `parsing_errors`. Estimated time must begin a comment line (skips OrcaSlicer embedded unresolved templates).

`print_start_time` and `job_id` come from `gcode_metadata` for the latest job printing this file version; records follow moves/deletes except while phobos is stopped. `file_processors` is always empty.

Parsing and thumbnail decoding use per-file allocations from the file manager's long-lived allocator; only result fields enter the request and metadata cache (thumbnails remain on disk, not in cached JSON).

## Listings, moves and copies

Listings skip excluded directories. Listings, metadata, copies, and archives run off Core; moves, copies, and archives serialize one at a time.

Cross-filesystem moves copy then delete source (copy failure discards temp; delete failure keeps copy and returns 500). Completed uploads wait for any active move/copy/archive before publishing. Failed operations preserve existing destinations and remove temp files.

## ZIP archives

`server.files.zip` atomically writes ZIP32 (DEFLATE, or stored if `store_only: true`), preserving root name, CRC32, and Unix permissions.

Selected directories include direct child files (matching pinned Moonraker), excluding configured excludes and `.git`; duplicate paths are stored once. Root-escaping symlinks fail if selected directly, or are skipped inside selected directories.

Limits: <=4,096 files, <=1 MiB path names, <=65,536 examined directory entries; ZIP64 refused. Re-checks under Core that no active print holds the target before replacing; emits `create_file` on completion.

## Logs and downloads

Unrooted read-only log endpoints (cannot be deleted):
- `/server/files/klippy.log`: Klipper-reported log path, or `/tmp/klippy.log` before reported.
- `/server/files/moonraker.log`: phobos output file (404 when logging to journal).

Downloads set MIME types for images, text, CSS, JSON, video, and ZIP; HTML and JS stay `application/octet-stream`.

## Watching for changes by other programs

Uses Linux inotify (`CONFIG_INOTIFY_USER` required; default `file_system_observer: inotify` fails startup with `ObserverUnavailable` if absent — set `none` on kernels without it). External creates, writes, renames, and deletes notify clients and invalidate cached metadata; `none` reports API mutations only.

Coalesces multiple writes and atomic replacements into one event. Read-only roots report on close-write (prevents churn on open logs). Excludes `.thumbs`, `.git`, and configured excludes.

Limits: 512 watched dirs, 128 pending changes, 128 KiB names. Queue overflow, full change table, or external root replacement rebuilds watches and emits `root_update` without blocking requests. Roots exceeding 512 dirs warn and drop watches (API changes still reported; other roots stay watched). Other failures stop watching until restart. Shutdown stops and joins the observer before freeing roots and connections.

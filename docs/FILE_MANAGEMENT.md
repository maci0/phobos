# File management

phobos opens every file through a checked handle of its registered root (`Resolved`). A path that leads
out of the root is refused, also when a thumbnail directory is a symlink. Requests into a `.git`
directory answer 403. Listings show such a directory with empty permissions, and the flat file list
leaves out its contents. Uploads and generated files are synced to disk first and then replace the old
file atomically.

## Uploads

An upload has one file. The fields of the form may come before or after it. A `checksum` field must
hold the SHA-256 of the uploaded bytes in hex. If it does not match, the answer is 422 and nothing is
published. The upload stays private until the whole form is valid, so a truncated upload or a failed
conversion leaves the existing file as it was. When the final file name is the one given, the file is
only staged once.

An upload answers 201 with a `Location` header and the bare object `{item, action}`, plus
`print_started` and `print_queued` for G-code in the `gcodes` root. Both are false without a print
request. `/api/files/local` gives the same reply. Every upload sends the event `create_file`,
also when it replaces a file.

### Print after an upload

With `print=true`, a print starts if Klippy is ready and no other print is active.
`[file_manager] queue_gcode_uploads` is false by default. When it is on, phobos puts the job in the
queue if it cannot start, or if the start is refused. The select-to-print of OctoPrint uses the same
queue. It returns 204 after the job was started or queued, and 409 when neither is possible.

Reading the metadata and starting the print come after the file is published. If one of them fails, the
previous file does not come back. Before new data becomes visible, phobos checks again under Core that
no print has the file loaded.

### Forge-X `.gcode.3mf` files

With `--compat forge-x`, an upload to `gcodes` that ends in `.gcode.3mf` is unpacked:
`Metadata/plate_N.gcode` becomes a `.gcode` file. If the archive has several plates, the form must name
one in `plateindex`.

Stored and deflated entries work. phobos checks the selection, the CRC32 and an MD5, if there is one,
before it replaces a file. An MD5 file in the archive adds Forge-X's `; MD5:` line at the top. phobos
refuses links and special entries, a selected plate that occurs twice, damaged archives and a wrong
MD5. The archive and the selected G-code may have 2 GiB each, and the archive 4,096 entries.

phobos shows prompts while it unpacks, processes and starts the file, and when that fails. Their text
is sanitized and does not appear in the command history. A prompt may fail to arrive, which does not
stop the upload. It closes before the print macros take over. See
[Forge-X compatibility](api/FORGE_X.md).

## Thumbnails

phobos decodes the `thumbnail` (PNG) and `thumbnail_JPG` blocks in a G-code file into
`<gcode directory>/.thumbs/<gcode stem>-<width>x<height>.<png|jpg>`. The metadata gives `width`,
`height`, the decoded `size` and `relative_path`. `server.files.thumbnails` gives `thumbnail_path`
relative to the gcodes root. Clients download these paths through `/server/files/gcodes/...`.

When a G-code file is deleted or moved, its images are removed. The next metadata request for a moved
file writes them again. An image with invalid base64, a wrong size or a zero dimension is left out.
Moonraker also converts QOI blocks and adds a 32x32 image. phobos does neither, because it contains no
image codec.

## Metadata

phobos follows Moonraker's rules for slicers (`gcode_metadata.zig`). The slicer named in the header
decides which comments fill each field, and a field that this slicer does not write is absent.

phobos reads 256 KiB at each end of the file. It reads up to 1 MiB at the start if a thumbnail would be
cut otherwise. Moonraker reads 1 MiB at each end. A list with more than 100 entries or a text over
10 KiB drops its field and adds `{field, message}` to `parsing_errors`. The estimated time must be a
comment at the start of a line. That skips the unresolved templates in the settings that OrcaSlicer
embeds.

`print_start_time` and `job_id` belong to the last job that printed this version of the file. They come
from the `gcode_metadata` namespace. Its records move with their file or directory and are deleted with
it, except when that happens while phobos is stopped. `file_processors` is empty, because phobos runs
no processors.

Reading a file and decoding its images use memory that belongs to that file and is taken from the
file manager's lasting allocator. Only the resulting fields go to the request and the metadata cache.
The images stay on disk and are not kept in the cached JSON.

## Listings, moves and copies

A listing does not enter excluded directories. Listings, metadata, copies and archives run outside
Core. Moves, copies and archives run one at a time.

A move to another filesystem copies first and then deletes the source. If the copy fails, it is thrown
away. If the copy is complete but the source cannot be removed, the copy stays and the answer is 500. A
finished upload waits for a running move, copy or archive before it appears.

A failed request keeps an existing destination and removes its temporary file.

## ZIP archives

`server.files.zip` writes a ZIP32 archive atomically. It compresses with DEFLATE, or stores the files
as they are when `store_only` is true. Entries keep the name of their root, their CRC32 and the ordinary
Unix permissions.

A selected directory adds the files directly inside it, as in the pinned version of Moonraker. Excluded
paths and `.git` are left out, and a file that is reached by two names is stored once. A link that leads
out of the root is refused if you selected it, and left out if it is in a selected directory.

An archive may have 4096 files and 1 MiB of path names, and phobos examines at most 65536 directory
entries for it. Archives that would need ZIP64 are refused.

Before the archive replaces a file, phobos checks again under Core that no print has that file loaded.
A finished archive sends the event `create_file`.

## Logs and downloads

Two logs are served without a root, as in Moonraker, and cannot be deleted there:

- `/server/files/klippy.log` is the log file that Klipper reports, or `/tmp/klippy.log` until it has
  reported one.
- `/server/files/moonraker.log` is the file that receives the output of phobos. It answers 404 when
  the output goes to the journal.

A download names the type of images, text, CSS, JSON, video and ZIP files. HTML and JavaScript stay
`application/octet-stream`.

## Watching for changes by other programs

phobos watches the file roots with inotify. When another program creates, writes, renames or deletes a
file, clients are told and the cached metadata is dropped. With `file_system_observer: none`, they
only hear of changes made through the API.

The kernel must be built with `CONFIG_INOTIFY_USER`. On a kernel without it, choose `none`. With
`inotify`, the default, phobos then fails to start with `ObserverUnavailable`.

Several writes, or an atomic replacement, are reported once. In a read-only root, a file is reported
when the program that wrote it closes it, so that an open log does not cause constant work. `.thumbs`,
`.git` and configured excludes are not reported.

phobos watches up to 512 directories and keeps up to 128 pending changes and 128 KiB of names. If the
queue overflows, the table of changes is full or a root is replaced from outside, it sets up the watches
again and sends `root_update`. If that fails, for example with more than 512 directories, it stops
watching with a warning until the next restart, and only changes through the API are reported. A
directory tree that is too large already at startup is served without watching, also with a warning.

On exit phobos stops the observer and waits for it before it frees the roots and connections.

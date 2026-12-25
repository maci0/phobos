# File management

File operations open registered roots through `Resolved` checked directory
handles. Root escapes, including symlinked thumbnail directories, are rejected.
Requests into a `.git` directory answer 403; listings show it with empty
permissions and the flat file list omits its contents.
Uploads and generated files use atomic replacement after syncing the data.

With `--compat forge-x`, uploads to `gcodes` ending in `.gcode.3mf` extract
`Metadata/plate_N.gcode` to a `.gcode` destination. A multi-plate archive requires
the multipart `plateindex` field. Stored and deflated entries are supported;
selection, CRC32 and optional MD5 are validated before replacement. An MD5
sidecar adds the Forge-X `; MD5:` header. Linked/special entries, duplicate
selected plates, malformed archives and invalid MD5 are rejected. The archive
and selected G-code are limited to 2 GiB and the directory to 4,096 entries.

Uploads accept one file. A multipart `checksum` field must hold the SHA-256 hex
digest of the uploaded bytes; a mismatch answers 422 and publishes nothing.
Multipart fields may follow the file. Staging remains private until the full
form is valid; truncated bodies and failed conversions preserve the existing
destination. Ordinary uploads keep the single-file staging path when the final
destination is unchanged. Metadata, file events and optional print/queue handling
use the existing upload flow. Extraction/processing/start/error prompts are
sanitized and best effort, without command history. Preparation closes its prompt
before handing control to print macros. Metadata and print handling run after
publication, so a later failure does not restore the previous file. See
[Forge-X compatibility](api/FORGE_X.md).

Embedded `thumbnail` (PNG) and `thumbnail_JPG` blocks are decoded into
`<gcode directory>/.thumbs/<gcode stem>-<width>x<height>.<png|jpg>`. Metadata
returns `width`, `height`, decoded `size` and `relative_path`;
`server.files.thumbnails` returns `thumbnail_path` relative to the gcodes root.
Clients download those paths through `/server/files/gcodes/...`. Deleting or
moving a G-code file removes its images; the next metadata request for the moved
file stores them again. Invalid base64, size mismatches and zero dimensions are
omitted. Moonraker also converts QOI blocks and adds a 32x32 image; phobos has no
image codec and does neither.

G-code metadata uses Moonraker's slicer rules (`gcode_metadata.zig`): the slicer
named in the header selects which comments fill each field, and a field that
slicer does not write is absent. Files are read at both ends, 256 KiB each, and
the start is extended to 1 MiB when a thumbnail block would be cut. Moonraker
reads 1 MiB at each end. Lists over 100 entries and strings over 10 KiB omit
their field and add `{field, message}` to `parsing_errors`. The estimated time
must be a comment at the start of its line, which skips the unresolved templates
in OrcaSlicer's embedded settings. `print_start_time` and `job_id` name the last
job that printed this version of the file. They come from the `gcode_metadata`
namespace, whose records move with their file or directory and are deleted with
it, except when that happens while phobos is stopped. `file_processors` is empty
because phobos runs no processors.

Parsing and image decoding use a per-file scratch arena backed by the stable
file-manager allocator. Only result fields reach the request arena and metadata
cache. Thumbnail bytes stay on disk rather than in cached JSON.

`server.files.zip` writes an atomic ZIP32 archive, with DEFLATE by default and
stored entries when `store_only` is true. Entries retain the root prefix, CRC32
and ordinary Unix permissions. Selected directories include their immediate
files, matching the pinned Moonraker version. Excluded paths and `.git` are
omitted; canonical file aliases deduplicate. Escaping links are rejected for
explicit selections and omitted while listing a selected directory.

Two logs are served without a root, as in Moonraker. `/server/files/klippy.log` is
the log file Klipper reports, `/tmp/klippy.log` until it has reported one.
`/server/files/moonraker.log` is the file that receives phobos's own output; it is
404 when the output goes to the journal. Neither can be deleted there. Downloads
name the type of images, text, CSS, JSON, video and ZIP files; HTML and JavaScript
stay `application/octet-stream`.

A listing does not enter excluded directories.

Listings, metadata parsing, copies and archives run outside Core. Moves, copies
and archives run one at a time. A move between filesystems copies first and then
deletes the source. When the copy fails it is discarded; once it is complete it
stays, and a source that cannot be removed answers 500. A finished upload waits
for a running move, copy or archive before it appears. The archive source list is
bounded to 4096 files, 1 MiB of retained paths and 65536 examined directory
entries; ZIP64 extents are rejected. Failed requests preserve an existing
destination and remove the temporary file. The loaded-file guard is checked
again under Core before replacement. Successful creation emits `create_file`.

`[file_manager] queue_gcode_uploads` defaults to false. A gcode upload with
`print=true` starts when Klippy is ready and no print is active; otherwise, or
after a rejected start, it joins the job queue when this option is enabled.
Multipart `print` fields may precede or follow the file. An upload answers
201 with a `Location` header and the bare object `{item, action}`, plus
`print_started` and `print_queued` for G-code in the `gcodes` root; both are false
without a print request. `/api/files/local` gives the same reply.
OctoPrint select-to-print uses the same queue and returns 204 after starting or
queueing, or 409 when neither is possible. Upload replacement rechecks the
loaded-file guard under Core after streaming, before the new data is visible.

The daemon starts native inotify observation by default. Set
`file_system_observer: none` to use API mutation notifications only. External
creates, writes, renames and deletes emit file-list changes and invalidate
metadata. In read-only roots a written file is reported when its writer closes
it, so an open log does not wake the server. Writes and atomic replacements
coalesce before notification; `.thumbs`,
`.git` and configured excludes do not produce events. Watch state is bounded to
512 directories, 128 pending changes and 128 KiB of names. After a queue
overflow, a full pending table or an externally replaced root, the watches are
rebuilt and clients get `root_update`. When that fails, for example with more
than 512 directories, observation stops with a warning until restart and API
mutation notifications resume. A tree already over a bound at startup is served
without observation, also with a warning. Shutdown cancels and joins the
observer before freeing roots or connection state.

Inotify requires a kernel built with `CONFIG_INOTIFY_USER`. On kernels without
it, select `none`; selecting `inotify` fails startup with `ObserverUnavailable`.

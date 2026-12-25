# Standard library choices

Use the installed Zig 0.17.1 sources when choosing an API. Prefer `std.Io` for I/O,
standard containers and codecs for primitives, and builtins for typed conversions and
memory operations. Keep Moonraker protocol rules at their callers. These choices apply
to first-party Zig modules, build code and `disk_usage.c`; vendored libraries keep
their upstream implementations.

## API for each operation

| Operation | Implementation |
| --- | --- |
| Files, directories, copies, atomic replacement | `std.Io.File` and `std.Io.Dir` |
| Root-contained paths and symlinks | `Dir.realPathFile` for link resolution, followed by directory-relative opens with `follow_symlinks = false` |
| Virtual files with a zero stat size | `File.readerStreaming` and bounded `Reader.allocRemaining` |
| TCP, Unix sockets, DNS, peer addresses | `std.Io.net` |
| HTTP and server WebSockets | `std.http` |
| TLS and certificate validation | `std.crypto.tls.Client` and `std.crypto.Certificate.Bundle` |
| Clocks, deadlines and cancellation | `std.Io.Clock`, `Event`, `Future`, `operateTimeout` |
| Secret entropy and cryptography | `io.randomSecure`, `std.crypto` |
| Process arguments and execution | `std.mem.concat`, `util/process.zig` `run` over `std.process.spawn` with `std.Io.Select` cancellation, without shell interpolation |
| Bounded temperature and G-code stores | `std.Deque.initCapacity` with eviction before `pushBackAssumeCapacity` |
| Klippy message delimiters | `Reader.streamDelimiterLimit` and `Writer.writeByte` |
| MQTT remaining lengths | `Reader.takeLeb128` and `Writer.writeLeb128`, with the four-byte MQTT limit |
| HTTP percent decoding | `std.Uri.Component.toRawMaybeAlloc`; form queries also replace `+` with a space |
| Calendar rules and UTC formatting | `std.time.epoch` and `std.fmt` |
| JSON parsing and serialization | `std.json` |
| Release archives | `std.zip.Iterator` and `Entry.extractTo`, with `Writer.hashed(Crc32)` verification and checked staging directories |
| Request arguments | `json/params.zig` over standard numeric parsers and ASCII helpers |
| Text searches, case conversion, hex and Base64 | `std.mem`, `std.ascii`, `std.fmt`, `std.base64` |
| Test directories and allocation failures | `std.testing.tmpDir` and `checkAllAllocationFailures` |
| ZIP archives | Native `std.zip` headers and readers, `std.compress.flate.Compress`, `std.hash.Crc32` and `std.Io.File.Writer` |

## Readers and writers

The installed `std.zip` module reads and extracts archives, but does not write them.
`zip_writer.zig` writes bounded ZIP32 streams with those native structures and codecs,
so it needs no filesystem-stat ABI and no compression adapter. Large source files
stream through one reusable DEFLATE workspace.

An I/O reader's internal buffer must not alias the output buffer of a read. Use
`File.readStreaming` for a one-shot byte read. Keep persistent network readers alive
across messages so pipelined bytes remain available.

`File.reader` defaults to positional reads. An allocating writer can use the file's
stat size, so it can mistake `/proc` or `/sys` content for an empty file.
`readerStreaming` explicitly disables that size assumption. Bound the read and return
an owned slice rather than returning an `ArrayList.items` allocation.

The standard LEB128 reader permits extended encodings. MQTT restricts a remaining
length to four bytes. The limited reader looks one byte ahead, so it cannot consume
packet data into a temporary buffer that is then discarded.

## Processes and outbound requests

`std.process.run` applies its timeout while draining output, then waits for the child
without a deadline. `util/process.zig` cancels the whole operation at the deadline so
closing stdout and stderr cannot leave a service or Git command hung. On a deadline or
a cancellation the command's process group gets SIGTERM and up to one second to exit
before SIGKILL, so Git removes its lock files.

With systemd and supervisord, a service action requires a unit that phobos found. The
providers `simple` and `none` accept only fixed names. A request cannot add service
names or script paths. Failed commands and expired deadlines reach the service caller
before state or notifications change. The conversion of a timeout caps the native
duration at i64 nanoseconds, which leaves room in the timestamp for large finite
values from the configuration.

Device and snapshot HTTP requests use `Client.request`, native body writers and
response readers. `Client.fetch` assumes a failed body reader always has a specific
`bodyErr`, which can be null after cancellation. The shared `http_get.requestToWriter`
helper preserves a generic read failure in that case.

`Request.receiveHead` follows a redirect to whatever scheme it names. Where the body
is installed, `http_get.receiveHeadKeepingTls` replaces it and refuses a redirect from
https to http. Requests ask for identity encoding and reject encoded responses. The
future that owns a request joins before the client, the buffers or the request storage
are released.

## Platform adapters

These operations have no equivalent higher-level API in the installed library. Keep
their declarations local and typed. Replace them when a suitable standard API becomes
available and passes both host and ARM checks.

| Adapter | Reason |
| --- | --- |
| Serial configuration in `serial.zig` | `std.Io` has no termios configuration operation. Use `std.posix.tcgetattr` and `tcsetattr`, including Linux baud bits. Do not assume `ispeed`/`ospeed` fields exist on MIPS. |
| System identity in `machine.zig` | No higher-level uname or effective-UID operation. `process.getUserInfo` resolves names to IDs, not IDs to names. |
| V4L2 layouts in `machine.zig` and `video_modes.zig` | No standard V4L2 declarations. Typed local structures cover capabilities, formats and frame sizes; device control uses `std.Io.operate(.device_io_control)`. |
| SocketCAN setup in `canbus.zig` | No CAN address variant or socket constructor in `std.Io.net`. Typed libc socket/bind calls create the handle; transfers, deadlines and close use `std.Io`. |
| GPIO input layout in `gpio_input.zig` | No GPIO declaration. Local Linux ABI v1 structs and `std.os.linux.IOCTL.IOWR` provide edge requests and initial values through `io.operate(.device_io_control)`; event reads and cancellation use `std.Io.File`. |
| Disk capacity in `disk_usage.c` | No `std.Io` filesystem-capacity operation. ARM C translation produces an opaque `statvfs` type because its platform header has a bitfield. The C header owns its ABI. |
| Local refresh hours, PanelDue timestamps and timelapse output names in `local_time.c` | `std.Tz` parses TZif tables but does not evaluate POSIX footers or expose local-time conversion. `localtime_r` applies host timezone and future DST rules; C owns `struct tm` and `time_t`. PanelDue uses English ctime fields; timelapse uses bounded `strftime`. |
| Directory watches in `file_observer.zig` | No `std.Io` filesystem observer. The local adapter uses typed Linux inotify setup, masks and event layout; reads, deadlines, close and worker cancellation use `std.Io`. |
| SQLite bindings in `sqlite_c.zig` | No standard SQLite driver. Bound values stay valid until the bindings are cleared, so they bind with `SQLITE_STATIC` (a null destructor) and SQLite makes no copy. |
| Network address enumeration | `std.Io.net.Interface` maps names and indices but does not enumerate addresses. The `ip -json` fallback remains. |
| Deadline socket sends in `util/socket_deadline.zig` | `operateTimeout` applies its deadline to the wait for writability, then `std.Io.Threaded` sends in blocking mode. `net_send` sends without blocking but needs a peer address, which connected Unix sockets reject. `std.c.sendmsg` with `MSG_DONTWAIT` sends what fits; waiting, deadlines and cancellation use `std.Io`. |
| SIGTERM handler in `main.zig` | `std.Io` has no signal operation. `std.posix.sigaction` installs a handler that only calls `shutdown(2)` on the listening socket, which ends the accept loop; a second SIGTERM kills the process. `server.restart` ends the loop the same way and then uses `std.process.replace` with the process's own arguments. |
| WebSocket client frames | The standard server codec requires masked input and writes unmasked output. Client masking and bounded frame validation remain local. |

Zig 0.17.1 has `std.Build.addTranslateC` and no `@cImport`. Translation does not
remove the ARM header and sentinel limitations above.

## File observer

The file observer starts only in the daemon. `[file_manager] file_system_observer`
selects `inotify` (default) or `none`. Any other value fails startup. The watch paths
below `/proc/self/fd` come from checked directory handles, so a watch cannot be
installed outside a root. Core serializes watch-table changes, updates of registered
roots, cache invalidation and notifications. Native reads run outside Core. Shutdown
cancels and joins the read before freeing roots or connections.

Watches are bounded to 512 directories, pending actions to 128, owned relative names
to 128 KiB and each native read to 16 KiB. Completed writes and directory changes
coalesce for 250 ms, and unmatched moves become deletions after one second. Atomic
replacement reports the final file, and `.thumbs`, `.git` and configured excludes
produce no observer events. Inode aliases share their first installed watch.

A tree over these limits at startup is served unwatched with a warning. If the limits
are reached later, the kernel queue overflows or something else replaces a root,
observation stops with a warning and the API sends its notifications directly again.
Restart phobos to observe later external changes.

## File operations

File operations retain an open root handle and check every path component. Native
canonicalization handles nested links and `..`. A target inside the root is reopened
relative to the retained root without following unchecked links. Whether a regular
file exists is decided with `Resolved.stat`, also when its data cannot be read. The
checks of components and links and the returned file kind still govern the result, and
directory, missing and escaping paths report false.

The `resolve_beneath` option alone is insufficient because the installed Linux backend
ignores it. The private root walker uses `Dir.Iterator`: `Dir.Walker` reopens
directories with symlink following enabled and cannot accept a checked child handle.
The private walker follows checked in-root directory links. Listings visit each
canonical directory once; copies expand each alias and reject ancestor cycles and
links into the output tree. Traversal permits 4096 directory visits, including the
root, then returns a parameter error. Canonical paths do not identify bind-mount
aliases. Those remain subject to the visit limit because `File.Stat` exposes no device
ID.

Disk capacity uses `fstatvfs` on the checked directory handle. Unlink, rename and
atomic replacement operate on the final entry itself rather than following its link
target.

```mermaid
flowchart TD
    Root[Open configured root] --> Component[Check next component without following links]
    Component -->|directory| Open[Open directory without following links]
    Open --> Component
    Component -->|link| Resolve[Resolve with Dir.realPathFile]
    Resolve -->|outside root| Reject[Reject request]
    Resolve -->|inside root| Root
    Component -->|leaf| Operation[Read or mutate through checked parent]
```

Copies and uploads use `File.Atomic` replacement. Uploads accept one file and keep it
staged until the multipart form is parsed and the final destination and conversion are
validated. Fields may follow the file. A truncated form or a failed conversion
preserves the existing destination. `finishUpload` and `prepareUpload` call
`publishUpload` before returning, and `publishUpload` writes metadata after
`replaceUpload`. At that point the file is already published, so a metadata error is
logged and does not fail the upload. A later print-start error does not undo the
replacement either. Directory copies preserve completed entries if a later entry
fails.

A loaded G-code file is protected from mutation only while Klippy is ready and
`print_stats` is printing or paused. Listed linked files have read-only permissions.

Metadata parsing uses a per-file arena backed by the stable file-manager allocator,
then copies the resulting JSON into the response allocator. Extended directory
listings retain metadata and thumbnail data, but not the two buffers of 256 KiB in
which the start and the end of each file were read. A scratch arena backed by the
response arena would retain those buffers until the whole request ended.

## Protocol and ownership code

### Request arguments

HTTP query and JSON-RPC handlers share `json/params.zig`. Optional readers use
defaults only for absent keys. Present invalid values, including null, return 400.
Boolean arguments accept booleans or case-insensitive `true`/`false` strings. Numeric
arguments follow Moonraker's decimal conversions, including integer truncation and
boolean numbers. Text arguments require strings rather than Python representations of
objects. String lists accept arrays of strings or trimmed comma-separated text.
Handler-specific validation follows conversion.

Raw JSON readers preserve null, including database values and an optional read key. A
request over HTTP clears the spool by leaving out `spool_id`. An explicit null is a
conversion error there, while the Klipper remote method accepts an integer or null.
Usernames must be non-empty single DataStore keys without dots. Creating a username
with a dot returns 400 instead of writing a nested user record.

### Grammars and templates

Keep application grammars that have no standard implementation: Moonraker
configuration, RSS/XML and RFC 2822 syntax, G-code comments, multipart separators,
PanelDue checksums, the supported template language, and MQTT packet fields. Use
standard tokenizers, numeric parsers, searches, writers and calendar rules inside
those grammars. RSS input must be valid UTF-8 before any feed fields are captured.
Opaque ETag bytes that are not UTF-8 are omitted from the JSON-backed cache. Their
response body remains usable, and later requests fetch without that conditional tag.

Configuration globs support `*` and `?` through a local matcher, because `std.Io.Dir`
provides iteration but no glob operation. Template title casing keeps its own
word-start rules over `std.ascii`. Case-insensitive searches use
`std.ascii.findIgnoreCase`.

Sensor templates evaluate with `std.heap.FixedBufferAllocator`: temporary state uses
at most 64 KiB on the handler stack, and nested execution shares a 10,000-step budget.
Exceeding either limit fails the render without publishing partial measurements. Only
successful numeric results and their copied keys enter the caller's arena. Template
replacements check size growth with `std.math` before `std.mem.replaceOwned`, whose
size calculation can overflow on 32-bit targets.

Power batch responses copy each device's state before the next device request can
release Core and change that state.

### Serial ports, WLED and TD-1

Serial deadline reads and writes use `std.Io.Select` and join canceled operations
before returning their borrowed buffers. Pseudo-terminal tests cover silent reads and
a write that fills the peer's queue. Physical UART timing remains unverified.

WLED startup queries `{"v":true}` before its configured initial state. An owned worker
retries only pending strips every two seconds for 120 seconds, unless a request
reaches the strip first. It stops before context teardown. HTTP commands make at most
three attempts, with a 100 ms pause between failed attempts. Unsupported serial baud
rates fail when a strip is added.

Each serial strip owns a persistent port and a joined reader, which drains replies,
validates bounded JSON lines and wakes a pending state query. Commands serialize
through the strip's mutex while Core is released, and pinned connections survive
concurrent strip replacement. Klippy registers `set_wled` and `set_wled_state` through
App's existing remote queue. Protocol tests use loopback HTTP and pseudo-terminals,
not physical strips.

TD-1 discovery starts immediately and runs every five seconds. It owns at most 64
persistent readers, each stopped and joined outside Core before removal. A reader
retrieves `errors.txt` before exposing `td: null`, receives at most 4 KiB across 64
blocks, and acknowledges each block. Protocol reads and writes share absolute
five-second deadlines.

Continuous CSV updates and error text enter the device map under Core. External text
must be UTF-8. `[td1] baudrate` defaults to 115200 and rejects unsupported rates at
configuration load. Scan times match Moonraker's UTC `datetime.isoformat() + "Z"`,
including microseconds and offset. Device reboot is queued to its reader and waits
outside Core for the `change settings` / `RGB_Enabled = True` / `done` exchange. Board
and host reboot APIs remain deliberate no-ops. Protocol and teardown tests use
pseudo-terminals, and physical TD-1 timing remains unverified.

### Spoolman, announcements and notifiers

Spoolman HTTP requests race a native `Io.Select` timer, which cancels and joins the
request after ten seconds. Response data is copied out only after the task finishes.
Bodies, reason text and headers must be UTF-8. Invalid text returns the unavailable
response. External JSON passes the depth guard before serialization. The v1 proxy
preserves upstream status and HTTP reason text, and v2 prefers the JSON `message`
field.

WebSocket keepalive uses `Io.operateTimeout` on the underlying reader and writer,
including TLS, with a ping every twenty seconds and one interval to receive a matching
pong. Startup status emission takes Core. Changes of the active spool emit while Core
is held, and repeated selections do not emit.

Announcement refreshes check their stop event before starting the next feed download,
so shutdown does not wait through every configured feed timeout.

Notifier records validate ASCII word-character service URL prefixes and the
case-insensitive `text`, `html` and `markdown` body formats before registration.
Klipper's `notify` method resolves configured names through the notifier handler.
Delivery still fails with `AppriseNotAvailable`, because the transport and full
template rendering are not implemented.

### Updates and Git

Update, recovery, rollback and Feather Git commands serialize through an owned
`std.Io.Mutex` outside Core. An atomic busy flag rejects competing mutations and
refreshes, and the printing flag blocks both too. Status requests suppress requested
refreshes while busy or printing and throttle them to one per minute. Notifications
take Core only after releasing the command mutex.

The daemon copies its startup environment once for Git commands, excluding every
`GIT_*` override while retaining HOME, proxy and SSH-agent settings. Fixture Git
commands use an explicit empty environment. Inherited `GIT_DIR`, `GIT_WORK_TREE` and
index/config overrides cannot redirect a fixture command into another checkout. Git
text used in JSON must pass `std.unicode.utf8ValidateSlice`. Invalid version or log
output uses the existing unavailable-status fallback.

Update tests create native temporary repositories whose `origin` points to the same
local fixture. Refresh assertions check the resulting tracking ref, and the test suite
does not fetch the project's remote.

### Addresses and small codecs

Base32, UUID layout and CIDR prefix matching remain small local codecs. The standard
library has no matching complete API. Address comparison for trusted clients
intentionally ignores ports; `IpAddress.eql` also compares the port. Webcam UUID5
hashing streams the namespace, prefix and name through `std.crypto.hash.Sha1.update`.
Power URL credentials use `std.Uri.Component.formatEscaped`, and URL constructors free
partial results when a later allocation fails.

Webcam URL rewriting uses `std.Uri` to preserve encoded credentials, queries and
fragments. Native UDP connect selects the routed source address through
`socket.address` without sending a datagram. DNS runs with a joined deadline outside
Core. Linux TCP listener snapshots use bounded streaming file reads because the
installed library has no listener-enumeration API.

### JSON

Owned JSON snapshots still require a recursive copy and matching cleanup.
`std.json.Value.jsonParseFromValue` returns its source unchanged, so it cannot detach
a snapshot from a request arena. Inputs must pass the existing depth guard before
copying or serialization.

HTTP, JSON-RPC and notification payloads use `json/value.zig.StringifyValue`. Plain
ASCII uses vector comparisons and `@reduce`. Long valid UTF-8 strings use a 1 KiB
output buffer, and their 34 mandatory escapes are generated at compile time by
`std.json.Stringify.encodeJsonStringChars`. Vector masks, `@ctz` and fixed-width
copies process ordinary byte runs. Targets without byte vectors use a scalar loop.
Buffered writers receive escaped vectors directly through
`std.Io.Writer.writableSliceGreedy` and `advance`, while small and unbuffered writers
keep the 1 KiB staging path. Exact-size and draining-writer tests cover the edges of
reserving and flushing, and nested-value fuzzing exercises allocating and fixed
writers.

Other options and invalid UTF-8 use the standard encoder. Punctuation and scalar
formatting remain in `std.json.Stringify`. Differential tests cover every byte,
vector/buffer boundaries, Unicode, options and writer/allocation failures.

`json/parse.zig` adapts the standard token source for long ASCII string values. It
reserves their encoded-length bound once, decodes ordinary runs with portable vectors
and shrinks the owned token. Object keys, Unicode escapes, UTF-8, structure, numbers
and other tokens retain the standard scanner/parser. Simple ASCII escapes are
validated by the adapter. Its complete-input value transition uses the checked Zig
0.17 scanner fields. Differential byte, malformed-input and fuzz tests and tests of
decoded-length limits, ownership and allocation failures guard that coupling.

SQLite JSON records and history columns use its caller-arena entry point. Documents
shorter than the long-token threshold use the standard parser directly. Validated
plain strings bulk-copy once, and escaped strings retain the vector decoder.
Unicode-escape screening uses standard scalar searches with a preceding-byte check,
avoiding a generic substring search in the sampled config path.

Console snapshots iterate the standard deque directly and reserve the requested array
length. Their three-field JSON maps use public `ObjectMap.entries` capacity and
`reIndex` before `putAssumeCapacity`, avoiding geometric growth slack while preserving
the standard map's index invariants. Wrapped ordering, count slicing and allocation
failures retain request-arena ownership.

### Klippy connection

Klippy frames receive one complete `std.json` parse and depth check on the reader.
Response waiters retain the parsed arena, then copy the result into their caller's
allocator before releasing it. The reader uses a 64 KiB standard I/O buffer. Method
frames dispatch under Core, and present null methods are rejected. Handshake ID
matching uses a typed envelope. Tests cover owned replies, allocation failure, large
pipelined frames and continuous pushes during requests.

Each Klippy status update produces one notification per interested client, filtered by
its object and field subscriptions. Status frames are serialized after filtering, and
generic notifications share a prebuilt frame. Connection pins, Core ordering and the
existing per-frame write deadline remain in force.

Klippy requests release Core before they write and while they wait for a reply. Socket
writes use a stream writer with one absolute five-second deadline for the complete ETX
frame. Each bridge shuts down the client socket when its Klippy connection ends,
without waiting for the client's close response. Remote calls use a native `Io.Group`
with a semaphore limiting active tasks to 16, independently of the 16-request queue.
Each task owns its request until it finishes. Shutdown cancels and joins the group
before component teardown, then drains pending requests with `getOneUncancelable`,
including under cancellation and queue-mutex contention. Queues also drain when the
worker could not start.

### Allocators, threads and SQLite

The entry point uses `std.process.Init.gpa`. Zig 0.17 selects its checked allocator in
Debug and ReleaseSafe, and `std.heap.c_allocator` for this libc-linked program in
ReleaseFast and ReleaseSmall. Component and request allocators remain explicit. The
entry point does not override that choice.

The daemon owns its `std.Io.Threaded` backend on all targets. Its worker stacks use
the listener's 1 MiB bound. The backend receives the startup environment so child
processes retain PATH and other configured variables. A real child-process test checks
environment propagation, including generated values.

The SQLite store keeps the statements that run often prepared after their first use
(`Query` in `src/store/sqlite_store.zig`) and uses them under its operation mutex.
Results are never cached. Statements reset after reads and allocation failures, and
table-name bindings are cleared promptly. SQLite's `prepare_v2` schema invalidation
remains active, and teardown finalizes the statements before closing the database.
Tests check new namespaces, table creation/deletion, preparation counts and allocation
failures.

### HTTP server

TCP listeners set `TCP_NODELAY` and a 60 s `TCP_USER_TIMEOUT` through
`std.c.setsockopt`, because the installed `std.Io.net` exposes no socket-option
setter. The timeout drops a peer that stops reading a response or vanishes, which
would otherwise hold its handler. Linux inherits both options on accepted connections,
including WebSocket upgrades. Tests read them back on accepted IPv4 and IPv6 sockets
through the typed `std.c.getsockopt` binding. Transfers, deadlines, close and
cancellation still use `std.Io`.

HTTP and JSON-RPC serialize handler results before releasing Core, because results can
borrow mutable component strings. Transport screening runs after method, transport,
argument and authentication checks for each request, including batch items. A failed
upstream request can replace the reserved `_method` value with an owned status/message
object immediately before returning `UpstreamRequestFailed`. Reserved values that a
client supplies are always replaced.

### WebSocket sessions

WebSocket authentication state is initialized before registry insertion and published
atomically. Notification fan-out excludes unauthenticated sessions. Listener capacity
waits remain cancelable and close the accepted stream if canceled before a handler
starts.

WebSocket batches dispatch connection-bound methods per item. Status subscriptions
replace the connection's previous object/field map; initial responses and pushes are
pruned to it. Klippy's aggregate is rebuilt from active connections and internal
heater objects. Subscription requests serialize separately from Core and use a
twenty-second deadline. Handshake ids are read with the JSON parser, so whitespace and
nested unrelated `id` fields cannot change response matching.

Successful persisted logout and deletion revoke matching WebSocket sessions and
disconnect matching `/klippysocket` bridges. User strings remain owned by the serve
loop. Registry comparison and replacement hold its mutex, while the authentication
gate is atomic. Revoked callers expose no authenticated user. Upgrade authentication,
registry insertion and identify run under Core, ordered with credential changes.
Network writes happen afterward. Klippy method frames and parsed results pass the JSON
depth bound before they can reach handlers or serializers.

Clients of the local socket `comms/moonraker.sock` are sessions of the same kind.
`src/transport/local_socket.zig` listens through `std.Io.net.UnixAddress` and gives
the stream to `ws.serveTerminated`.

The frames of a `/websocket` session go through its queue in `src/server/outbox.zig`.
What the socket does not take at once waits there, and a client that takes nothing for
five seconds is disconnected. The upgrade response and the frames of a `/klippysocket`
bridge use one absolute five-second budget per complete frame instead.
`socket_deadline.write` sends buffered headers, payload vectors and repeated slices
without resetting that deadline or blocking past it, whether the peer stops reading or
reads slowly. A timeout shuts down both socket directions.

Inbound WebSocket frames use the native server codec with a lazily grown input buffer
capped at 10 MiB. The announced length is checked before allocation, and consuming a
large message restores the original small buffer when the remaining buffered input
fits. Pongs are discarded before checking the following frame's capacity because the
native reader otherwise skips them internally.

Fragmented messages share the same 10 MiB aggregate limit. The adapter validates
fragment sequencing and presents each fragment to the native complete-frame reader for
masking and payload decoding. Ping and pong frames may interrupt a message without
becoming part of it. Assembly storage grows geometrically within the limit and is
released before the next message. After a close or an allocation failure, session
cleanup releases partial storage.

Agent RPC waits use native semaphores with absolute deadlines outside Core. Connection
ids carry no pointers. Registry pins keep a selected connection alive across a write.
Response correlation checks the owning connection and copies the frame before waking
its waiter. Owned WebSocket task groups cancel and join before the session's writer
and registry entry are removed. Dynamic Klippy registrations use a separately locked
map and are replayed by the normal handshake.

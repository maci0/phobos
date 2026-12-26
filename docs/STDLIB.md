# Standard library choices

Consult installed Zig 0.17.1 sources when picking APIs. Prefer `std.Io` for I/O, stdlib containers/codecs for primitives, and builtins for typed conversions/memory ops; keep Moonraker protocol rules at callers. Applies to first-party Zig modules, build code, and `disk_usage.c` (vendored code stays upstream).

## API for each operation

| Operation | Implementation |
| --- | --- |
| Files, dirs, copies, atomic replace | `std.Io.File`, `std.Io.Dir` |
| Root-contained paths & symlinks | `Dir.realPathFile` + dir-relative opens (`follow_symlinks = false`) |
| Zero-stat virtual files (`/proc`, `/sys`) | `File.readerStreaming` + bounded `Reader.allocRemaining` |
| TCP, Unix sockets, DNS, peer addresses | `std.Io.net` |
| HTTP & server WebSockets | `std.http` |
| TLS & cert validation | `std.crypto.tls.Client`, `std.crypto.Certificate.Bundle` |
| Clocks, deadlines, cancellation | `std.Io.Clock`, `Event`, `Future`, `operateTimeout` |
| Entropy & crypto | `io.randomSecure`, `std.crypto` |
| Subprocesses | `std.mem.concat`, `util/process.zig` `run` over `std.process.spawn` + `std.Io.Select` cancel (no shell) |
| Bounded temp & G-code stores | `std.Deque.initCapacity` (evict before `pushBackAssumeCapacity`) |
| Klippy delimiters | `Reader.streamDelimiterLimit`, `Writer.writeByte` |
| MQTT remaining lengths | `Reader.takeLeb128`, `Writer.writeLeb128` (4-byte MQTT cap) |
| HTTP percent decoding | `std.Uri.Component.toRawMaybeAlloc` (+ `'+' -> ' '` for form queries) |
| Calendar & UTC formatting | `std.time.epoch`, `std.fmt` |
| JSON | `std.json` |
| Release archives | `std.zip.Iterator`, `Entry.extractTo`, `Writer.hashed(Crc32)`, checked staging dirs |
| Request params | `json/params.zig` over stdlib numeric parsers & ASCII helpers |
| Search, case, hex, Base64, sort | `std.mem`, `std.ascii`, `std.fmt`, `util/b64.zig` (zero-relocation comptime Base64), `util/sort.zig` (type-erased stable sort) |
| Test temp dirs & OOM tests | `std.testing.tmpDir`, `checkAllAllocationFailures` |
| ZIP archive writing | Native `std.zip` structs, `std.compress.flate.Compress`, `std.hash.Crc32`, `std.Io.File.Writer` |

## Readers and writers

- `std.zip` extracts but does not write; `zip_writer.zig` writes bounded ZIP32 streams using native headers/codecs (no stat ABI or compression adapter), streaming large files through one reusable DEFLATE workspace.
- Reader internal buffers must not alias output buffers. Use `File.readStreaming` for one-shot reads; keep persistent network readers alive across messages so pipelined bytes are not lost.
- `File.reader` uses positional reads and may trust stat size 0 on `/proc`/`/sys`; `readerStreaming` disables that assumption. Bound reads and return owned slices (not `ArrayList.items`).
- Standard LEB128 permits extended lengths; MQTT caps remaining length at 4 bytes. The bounded reader peeks 1 byte so packet payload is never consumed into a discarded temp buffer.

## Processes and outbound requests

- `std.process.run` only times out while draining pipes, then waits unboundedly for exit. `util/process.zig` cancels the whole wait at the deadline, sending `SIGTERM` to the process group with <=1 s grace before `SIGKILL` (allowing Git lock cleanup).
- Systemd/supervisord actions require discovered units; `simple`/`none` accept fixed names only (requests cannot inject names/scripts). Command failures and timeouts return before state/notifications update. Timeout conversion caps at `i64` nanoseconds to avoid timestamp overflow on large config values.
- Device/snapshot HTTP uses `Client.request` + native body writers/readers (`Client.fetch` assumes non-null `bodyErr` on failed body reads, which can be null after cancellation; `http_get.requestToWriter` preserves a generic read error).
- `Request.receiveHead` follows cross-scheme redirects; `http_get.receiveHeadKeepingTls` refuses `https -> http` downgrades where bodies are installed. Requests ask for identity encoding and reject encoded responses. Request-owning futures join before releasing client/buffers/storage.

## Platform adapters

Operations lacking a higher-level Zig 0.17.1 API stay local and typed; replace once stdlib support passes host + ARM checks.

| Adapter | Reason |
| --- | --- |
| Serial (`serial.zig`) | No `std.Io` termios; uses `std.posix.tcgetattr`/`tcsetattr` + Linux baud bits (do not assume `ispeed`/`ospeed` on MIPS). |
| System identity (`machine.zig`) | No uname/euid API (`process.getUserInfo` maps name->ID, not ID->name). |
| V4L2 (`machine.zig`, `video_modes.zig`) | No stdlib V4L2 structs; typed local layouts with `std.Io.operate(.device_io_control)`. |
| SocketCAN (`canbus.zig`) | No CAN addr/socket in `std.Io.net`; libc socket/bind only; I/O, deadlines, close via `std.Io`. |
| GPIO input (`gpio_input.zig`) | Local Linux ABI v1 structs + `std.os.linux.IOCTL.IOWR` via `io.operate(.device_io_control)`; reads/cancel via `std.Io.File`. |
| Disk capacity (`disk_usage.c`) | No `std.Io` statvfs; ARM C translation produces opaque `statvfs` due to header bitfields, so C owns the ABI. |
| Local time (`local_time.c`) | `std.Tz` skips POSIX TZif footers and local conversion; `localtime_r` handles host TZ/future DST (C owns `struct tm`/`time_t`; English ctime for PanelDue, bounded `strftime` for timelapse). |
| Dir watches (`file_observer.zig`) | No `std.Io` watcher; typed Linux inotify setup/masks/events, `std.Io` reads/deadlines/close/cancel. |
| SQLite (`sqlite_c.zig`) | No stdlib driver; bound values outlive bindings so `SQLITE_STATIC` avoids copies. |
| Network addresses | `std.Io.net.Interface` maps name/index only; keeps `ip -json` fallback. |
| Deadline socket sends (`util/socket_deadline.zig`) | `operateTimeout` only bounds writability wait before blocking send; `net_send` rejects connected Unix sockets needing peer addr; `std.c.sendmsg` (`MSG_DONTWAIT`) sends non-blockingly while `std.Io` handles waits/deadlines/cancel. |
| SIGTERM (`main.zig`) | No `std.Io` signals; `std.posix.sigaction` handler only calls `shutdown(2)` on listener to exit accept loop (second SIGTERM kills). `server.restart` exits identically then calls `std.process.replace`. |
| WebSocket client frames | Stdlib server codec expects masked input / unmasked output; client masking + bounded frame validation stay local. |

Zig 0.17.1 provides `std.Build.addTranslateC` (no `@cImport`), which does not solve the ARM header/sentinel issues above.

## File observer

Daemon-only; `[file_manager] file_system_observer` accepts `inotify` (default) or `none` (other values fail startup). Watches install via `/proc/self/fd` on checked dir handles (cannot escape root). Core serializes watch-table edits, root updates, cache invalidation, and emits; native reads run off Core; shutdown cancels/joins reads before freeing roots/connections.

Limits: 512 watched dirs, 128 pending actions, 128 KiB relative names, 16 KiB read buffer. Writes/dir changes coalesce 250 ms; unmatched moves become deletes after 1 s. Atomic replace reports final file; `.thumbs`/`.git`/excludes suppressed; inode aliases share first watch.

Oversized trees at startup run unwatched with a warning; runtime overflow/limit/root-replacement stops watching with a warning and falls back to API-only notifications until restart.

## File operations

Every op retains an open root handle and validates each component without following links (`Dir.realPathFile` resolves links/`..`, then reopens relative to root with `follow_symlinks = false`). `Resolved.stat` checks regular-file existence even when unreadable (dirs, missing, escaping -> false).

`resolve_beneath` alone is ignored by the installed Linux backend. Private root walker uses `Dir.Iterator` (`Dir.Walker` follows symlinks and cannot take checked child handles), follows checked in-root dir links, visits canonical dirs once for listings, expands aliases for copies while rejecting ancestor/output-tree cycles, and caps traversal at 4,096 dir visits incl. root (also bounds bind-mount aliases since `File.Stat` lacks device ID). Disk capacity uses `fstatvfs` on checked dir handle; unlink/rename/replace act on the final entry itself.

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

Copies and uploads use `File.Atomic`. Single-file uploads stay staged until full multipart parse, target validation, and conversion succeed (fields may follow file; failure keeps destination). `finishUpload`/`prepareUpload` call `publishUpload`, which writes metadata after `replaceUpload` (post-publish metadata/print-start errors log without reverting). Dir copies keep already-completed entries on later failure. Loaded G-code is write-protected only while Klippy is ready and `print_stats` is printing/paused. Linked listed files show read-only permissions.

Metadata parses in a per-file arena backed by the long-lived file-manager allocator, copying only resulting JSON into the response arena so extended listings never retain two 256 KiB read buffers per file.

## Protocol and ownership code

### Request arguments

HTTP query and JSON-RPC share `json/params.zig`. Absent keys take defaults; present invalid values (including `null`) return 400. Bools accept bools or case-insensitive `true`/`false`; numbers follow Moonraker decimal rules (int truncation, bool numbers); text requires strings; string lists accept string arrays or trimmed CSV. Raw JSON readers preserve `null` (DB values, optional read key). HTTP clears `spool_id` by omitting it (`null` errors; Klipper remote method accepts int or `null`). Usernames must be non-empty single keys without dots (dots return 400).

### Grammars and templates

Retain local grammars lacking stdlib support (Moonraker config, RSS/XML, RFC 2822, G-code comments, multipart boundaries, PanelDue checksums, templates, MQTT fields), backed by stdlib tokenizers/parsers/calendar/writers. RSS requires valid UTF-8; non-UTF-8 ETags are dropped from JSON cache while keeping body usable. Config globs (`*`/`?`) stay local (`std.Io.Dir` has no glob); template title casing keeps custom word-start rules; case-insensitive search uses `std.ascii.findIgnoreCase`.

Sensor templates evaluate in a 64 KiB stack `FixedBufferAllocator` with a 10,000-step shared budget (overflow fails render without partial writes; only successful numeric results/keys enter caller arena). Replacements overflow-check size via `std.math` before `std.mem.replaceOwned` (32-bit safety). Power batch responses copy each device's state before releasing Core for the next device.

### Serial ports, WLED and TD-1

- **Serial**: deadline reads/writes use `std.Io.Select` and join canceled ops before releasing borrowed buffers (PTY-tested; real UART timing unverified).
- **WLED**: startup queries `{"v":true}` before `initial_state`; owned worker retries pending strips every 2 s for 120 s (stops before teardown). HTTP commands: <=3 attempts, 100 ms backoff. Invalid serial baud fails on strip add. Serial strips own persistent port + joined reader (validates bounded JSON lines, wakes state queries); strip mutex serializes off Core; pinned connections survive strip replacement. Registers `set_wled`/`set_wled_state` via App remote queue (loopback/PTY-tested, no real hardware).
- **TD-1**: discovery runs immediately and every 5 s; <=64 persistent readers (stopped/joined off Core before removal). Fetches `errors.txt` before exposing `td: null` (<=4 KiB across 64 acked blocks; 5 s absolute deadlines). CSV updates/errors enter device map under Core (UTF-8 validated). `[td1] baudrate` defaults to 115200 (invalid fails config). Timestamps match Moonraker UTC `isoformat() + "Z"`. Device reboot queues to reader and waits off Core for `change settings` / `RGB_Enabled = True` / `done`; board/host reboots are no-ops (PTY-tested, real hardware unverified).

### Spoolman, announcements and notifiers

- **Spoolman**: HTTP races 10 s `Io.Select` timer (cancel + join before copying body); bodies/reasons/headers must be UTF-8 (invalid -> unavailable); external JSON depth-guarded; v1 preserves upstream status/reason, v2 prefers JSON `message`. WS keepalive uses `Io.operateTimeout` (incl. TLS): 20 s ping, 1 interval for matching pong. Startup emits under Core; active-spool changes emit under Core (duplicates suppressed).
- **Announcements**: refresh checks stop event between feeds so shutdown skips remaining feed timeouts.
- **Notifiers**: validates ASCII word-char service URL prefixes and case-insensitive `text`/`html`/`markdown` formats. Klipper `notify` resolves configured names; delivery returns `AppriseNotAvailable` (no transport/full templates).

### Updates and Git

Update/recover/rollback/Feather Git commands serialize on an owned `std.Io.Mutex` off Core; atomic busy + printing flags block competing mutations/refreshes. Status suppresses refreshes while busy/printing and throttles to 1/min; notifications acquire Core after releasing command mutex.

Daemon copies startup env once for Git, stripping `GIT_*` overrides while keeping `HOME`/proxy/SSH-agent; test fixtures use empty env so ambient `GIT_DIR`/`GIT_WORK_TREE` cannot redirect them. Git text in JSON validates UTF-8 (invalid falls back to unavailable status). Update tests use local temp repos pointing `origin` at local fixtures (never remote checkout).

### Addresses and small codecs

Base32, UUID layout, and CIDR prefix matching remain local. Trusted-client IP comparisons intentionally ignore ports (`IpAddress.eql` includes port). Webcam UUID5 streams namespace+prefix+name through `Sha1.update`; power URL credentials use `std.Uri.Component.formatEscaped` with `errdefer` cleanup. Webcam URL rewriting uses `std.Uri` (preserving creds/query/fragment); UDP connect picks routed source IP via `socket.address` without sending; DNS runs with joined deadline off Core; Linux TCP listener snapshots use bounded streaming reads.

### JSON

- Owned snapshots require deep copy + matching free (`Value.jsonParseFromValue` aliases input); depth-guard first.
- `json/value.zig.StringifyValue`: SIMD + `@reduce` for plain ASCII; long valid UTF-8 uses comptime-generated 34-escape table (`encodeJsonStringChars`), vector masks/`@ctz`/fixed copies (scalar fallback without byte vectors), writing directly via `Writer.writableSliceGreedy`+`advance` on buffered writers or 1 KiB stack staging on small/unbuffered writers; stdlib handles other options, invalid UTF-8, punctuation, and scalars (differential + fuzz tested).
- `json/parse.zig`: adapts stdlib token source for long ASCII string values (single encoded-length reservation, SIMD unescaped runs, shrink; plain strings bulk-copy, Unicode-escape screen uses scalar search + prev-byte check; keys/Unicode/structure/numbers/short docs stay stdlib). Complete-input value transition uses checked Zig 0.17 scanner fields (guarded by differential, malformed, limit, ownership, OOM, and fuzz tests). Used by SQLite JSON/history caller-arena decoding.
- Console snapshots iterate deque directly, reserving requested count and pre-sizing 3-field `ObjectMap.entries` + `reIndex` + `putAssumeCapacity` (no geometric slack, request-arena owned).

### Klippy connection

Frames read through a 16 KiB reader buffer (`readWithHint` avoids growth reallocs). Raw fast paths (`klippy-config`, `printer.objects.subscribe`) scan with 16-byte SIMD `src/json/raw_scan.zig` and forward/filter JSON bytes without building a DOM; other replies get one `std.json` parse + depth check, copying into caller allocator before freeing the parse arena. Method frames dispatch under Core (null methods rejected); handshake ID uses typed envelope. Status updates emit one per-client filtered frame (generic notifications share a prebuilt frame), preserving pins, Core order, and frame write deadlines.

Requests release Core during write+wait; writes use a single 5 s absolute deadline for the full ETX frame. Bridge tears down client sockets on Klippy disconnect without waiting for client close. Remote calls use `Io.Group` + semaphore (16 active, independent of 16-item queue); shutdown cancels/joins group before teardown and drains queues via `getOneUncancelable` (even under cancel/contention or failed worker start).

### Allocators, threads and SQLite

Debug/ReleaseSafe entry uses `std.process.Init.gpa` (checked); shipped release builds run `CompactAllocator` (`src/util/alloc.zig`, also wired into SQLite via `SQLITE_CONFIG_MALLOC`, with 4 KiB page buckets <=1024 B and a bounded 64 KiB-step burst cache purged post-startup/handshake); component/request allocators stay explicit. Daemon owns `std.Io.Threaded` on all targets with 1 MiB worker stacks (`64 KiB` `proc_stat`, `512 KiB` startup announcements) and startup env propagation (tested with real child process).

SQLite lazily prepares hot statements (`Query` in `src/store/sqlite_store.zig`) under its op mutex, never caches results, resets on read/OOM, clears table-name bindings promptly, keeps `prepare_v2` schema invalidation, and finalizes before close.

### HTTP server

TCP listeners set `TCP_NODELAY` and 60 s `TCP_USER_TIMEOUT` via `std.c.setsockopt` (inherited on accepted/WS sockets; verified via `getsockopt` on IPv4/IPv6; drops dead/stalled peers; transfers/deadlines/close/cancel stay `std.Io`).

HTTP/JSON-RPC serialize handler results before releasing Core (results may borrow mutable strings). Transport screening runs after method/transport/arg/auth checks per item (incl. batches). Failed upstream requests replace reserved `_method` with owned status/message before returning `UpstreamRequestFailed` (client-supplied reserved values always overwritten).

### WebSocket sessions

Auth state initializes before registry insert and publishes atomically; unauthenticated sessions excluded from fan-out; listener capacity waits are cancelable and close canceled streams.

Batches dispatch connection-bound methods per item. Subscriptions replace per-connection object/field maps (pruning initial reply and pushes) and rebuild Klippy aggregate from active connections + internal heaters; subscription calls serialize off Core with a 20 s deadline. Handshake IDs parse via JSON parser (immune to whitespace/nested `id`).

Persisted logout/deletion revokes matching WS sessions and disconnects `/klippysocket` bridges; user strings stay owned by serve loop; registry compare/replace holds registry mutex while auth gate is atomic. Upgrade auth, registry insert, and identify run under Core (ordered with credential changes) before network writes. Klippy method frames/results pass depth guard before handlers/serializers.

Local Unix socket `comms/moonraker.sock` (`src/transport/local_socket.zig`) uses `std.Io.net.UnixAddress` -> `ws.serveTerminated`.

`/websocket` frames go through `src/server/outbox.zig` (5 s stall -> disconnect). Upgrade responses and `/klippysocket` frames use one 5 s absolute deadline per complete frame via `socket_deadline.write` (sends headers/iovecs/repeated slices without resetting deadline; timeout shuts down both directions).

Inbound WS frames grow lazily up to 10 MiB (pre-checked against announced length; shrinks back to small buffer when trailing input fits; pongs discarded before capacity check). Fragmented messages share the 10 MiB aggregate cap, validate sequencing, allow interleaved ping/pong, grow geometrically, and release assembly storage per message or on close/OOM.

Agent RPC waits use semaphores with absolute deadlines off Core; connection IDs carry no pointers; registry pins protect writes; replies verify owning connection and copy before waking waiter; WS task groups cancel/join before removing writer/registry entry; dynamic Klippy registrations use a separate locked map replayed on handshake.

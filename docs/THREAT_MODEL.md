# Threat model

Last reviewed: 2026-12-23 (prior reviews in git history). No owner or review schedule is assigned here; assign at project level.

Scope: daemon (`src/`), on-disk config/database, outbound service connections. Records threats and locations without changing code; fixes belong to `sec-review` (vulnerabilities), `authz-review` (missing permission checks), and `deps-review` (dependency CVEs).

phobos is a low-memory Zig Moonraker daemon driving Klipper over HTTP/WebSocket. Default bind: `127.0.0.1:7125` (`[server] host`/`port`; `StartupConfig`/`extractBindAddr` in `src/main.zig`, `Listener.bind` in `src/transport/listener.zig`).

Two load-bearing properties:
- **No TLS listener**: plain HTTP unless fronted by a trusted TLS reverse proxy (T2).
- **Effectively single-role**: any authenticated caller can run G-code, switch power, manage files, control services, and run updates (matching Moonraker); only a few calls require the privileged tier ([Who may do what](#who-may-do-what)).

## Risk summary

STRIDE categories: Spoofing, Tampering, Repudiation, Information disclosure, Denial of service, Elevation of privilege.

| Threat | Kind | Risk | Residual gap |
|---|---|---|---|
| [T1](#t1-full-control-from-the-network) Full network control | S, E | High | No warning when listening beyond loopback without login |
| [T2](#t2-reading-and-changing-traffic) Traffic interception/tampering | I, T | High beyond loopback | No built-in TLS |
| [T3](#t3-commands-on-the-host) Host command execution | E | High impact (needs login) | Any logged-in user reaches updates/services |
| [T4](#t4-escaping-the-file-roots) File-root escape | T, I | Medium | New code opening paths without `Resolved` |
| [T5](#t5-denial-of-service) Denial of service | D | Medium | No general per-IP rate limit |
| [T6](#t6-forged-client-address) Forged client IP | S | Medium | Safe only if clients cannot reach port directly |
| [T7](#t7-requests-from-other-websites) Cross-origin requests | S, I | Medium | URL tokens; `cors_domains: *` |
| [T8](#t8-trust-in-the-klippy-socket) Klippy socket trust | T, E | Medium | Local process can impersonate Klippy |
| [T9](#t9-outbound-requests-and-their-answers) Outbound requests/replies | T, I | Low–Medium | Logged-in users can target internal services |
| [T10](#t10-secrets-on-disk-and-in-memory) Secrets on disk/in memory | I | Medium | Unencrypted DB |
| [T11](#t11-harmful-uploads) Harmful uploads | T, D, near-RCE | Medium | Uploaded G-code executes by design |
| [T12](#t12-hardware-and-its-inputs) Hardware & inputs | T, D, physical | Low–Medium | Serial port and MQTT broker trusted |
| [T13](#t13-database-backup-and-restore) DB backup & restore | I, E | High impact (privileged) | Plaintext, unsigned copies of all secrets |
| [T14](#t14-debug-database-calls) Debug DB calls | I, T | Low | Requires explicit opt-in |

Top unmitigated risks (ranked): (1) T2 deployment-only TLS; (2) T13 plaintext/unsigned backups replacing secrets on restore; (3) T5 operator raising `http_header_timeout` toward 3600 s (default 60 s; login throttle covers password guessing); (4) T1 non-loopback listener without logins; (5) T14 debug calls bypassing namespace rules; (6) T7 URL tokens and `cors_domains: *` (wildcard blocks credentialed reads); (7) T10 unencrypted DB.

Highest-leverage failure points: (1) `[server] host` + `trusted_clients` govern T1/T2/T6; (2) `authenticateRequest` + dispatcher default-deny (`src/jsonrpc.zig`) are the sole authz layer (all logins reach T3/T11 outside privileged tier); (3) DB + unsigned backups hold all long-lived secrets (T10/T13); (4) dispatcher trusts transport-supplied `trusted`/`user` (default-deny catches missing `need_auth`, not wrongly set `trusted=true` or forged `user`).

## Who may do what

Every route has `auth_required` (`src/server/registry.zig`, default `true`). `authenticateRequest` (`src/components/authorization.zig`) evaluates in order:
1. Ed25519 JWT (1 h access, `login_timeout` refresh; expiry always enforced via `jwtUser(..., true)`; expired/invalid JWT fails even on no-auth routes).
2. Oneshot token (single-use, 5 s TTL, IP-bound, carries issuing user, revoked on logout).
3. API key (constant-time compare).
4. Trusted client IP (disabled under `force_logins` once >1 user exists, i.e. a real user alongside the built-in API user).

**Privileged tier** (`isPrivilegedUser`, `src/components/authorization.zig`): API key (`_API_KEY_USER_`) or trusted IP (`_TRUSTED_USER_`). Password-login JWT gets `Forbidden` for:
- Creating/deleting any user (including self) and listing users
- Reading/rotating API key
- `machine.sudo.password` and `machine.sudo.info?check_access=true` (`sudo -S -l`; plain `machine.sudo.info` allows any login; `handleSudoPassword`/`handleSudoInfo`, `src/components/machine.zig`)
- DB backup create/delete/restore and compact (`requirePrivileged`, `src/components/database.zig`)
- All `debug.database.*` even with `[database] enable_database_debug` (`requireDebugAccess`, `src/components/database.zig`)

G-code, power, services, and updates remain open to all logged-in users (T3, A1). Identity is injected only for methods listed in `takesIdentity` (`src/jsonrpc.zig`); callers without identity count as internal, so every new privileged handler MUST be added to `takesIdentity`.

Dispatcher default-deny runs before handlers: `need_auth or (!trusted and transport != INTERNAL and user == null)`. `Caller.trusted` defaults `false` (set `true` only when `srv.auth == null` in `src/transport/{http,ws}.zig`); `INTERNAL` is unreachable from sockets. `access.info` requires no login (exposes auth modes, login requirement, trust status; low risk, matches Moonraker).

## Trust boundaries

| Boundary | Crosses | Enforcement |
|---|---|---|
| Network -> HTTP/WS | Requests, bodies, frames, URL tokens | `extractCreds` (`http.zig`) -> `authenticateRequest`; origin checks, limits (T1, T5, T7) |
| Transport -> handlers | Parsed JSON-RPC/REST params | `jsonrpc.zig` dispatcher; `Core.run` (`core.zig`) serialization except `off_core` |
| phobos <-> Klippy | Bidirectional JSON-RPC, `/klippysocket` | Socket file perms; login for `/klippysocket` (T8) |
| phobos <-> DB | Users, API key, JWT seeds, history, jobs, settings, backups | Bound SQL params, namespace rules, `0600` (T10, T13, T14) |
| phobos -> host | `systemctl`, `git`, optional shell, `sudo -S -l`, `ffmpeg`, GPIO, estimator | Allowlists, argv lists, privileged tier for sudo (T3) |
| phobos <-> hardware | G-code, power/GPIO, PanelDue, CAN | API login; PanelDue macro confirm; read-only CAN (T12) |
| phobos <-> external services | MQTT, Spoolman, webcams, feeds, updates, WLED | Configured endpoints, TLS verify, size/time caps (T9) |
| Build -> release | Binaries, checksums, provenance | [Build and release](#build-and-release) |

phobos -> host is the primary privilege-escalation boundary (auth-required endpoints only; audit every new route). Trusted external inputs: configured peer IPs, Klippy socket peer, subscribed MQTT topics, Spoolman/webcam/feed/update replies (within parser bounds), PanelDue serial, CAN replies.

## Ways in and out

Derived from `Listener.bind`, `registerEndpoint`, outbound `connect`, `fetch` (re-grep on review; [Maintenance](#maintenance)).

### From the network

- Single TCP listener (`src/main.zig` -> `Listener.serveWith` in `listener.zig` -> `connHandler` in `http.zig`), `SO_REUSEADDR` only (in-use port aborts startup); no TLS or separate admin/metrics port.
- HTTP routes, `POST /server/jsonrpc`, `GET /server/redirect` (always 400), `/server/files/<root>/...` via `handleParsed` (`http.zig`) + `Registry` (`registry.zig`; 135 `registerEndpoint` calls across `src/components/*.zig` and `src/app.zig`).
- `GET /` (`src/transport/welcome.zig`): 200 to all; unauthenticated sees only peer IP, `Host` (invalid host chars dropped), `cors_domains` flag, login-required flag; Klipper state/version/socket/warnings/failed components/announcements require auth. HTML-escaped via `esc`; announcement links restricted to `http(s)`; hash-based style CSP, no scripts, no CORS, non-frameable, uncached.
- `/websocket`: auth on upgrade or later via `server.connection.identify` (`access_token`/`api_key`; `handleIdentify` in `ws.zig`, T8).
- `/klippysocket`: auth required at upgrade (`serveUpgrade`, `http.zig`).
- OctoPrint `/api/...` (`octoprint_compat.zig`), debug routes `/debug/database/{list,item,table}` & `POST /debug/notifiers/test` (T14), DB backup/restore/compact (T13).
- User logout/deletion de-authenticates `/websocket` sessions and closes `/klippysocket` bridges (`invalidateUser`, `endBridges` in `connections.zig`; password/API-key changes do not; differs from Moonraker, see [below](#difference-from-moonraker-klippysocket-after-logout)).

### On the host

- Local socket `<data>/comms/moonraker.sock` (`local_socket.zig`): full API without credentials (even with `force_logins`, matching Moonraker); gated by process umask (keep `comms/` off shared/network FS); counts toward `max_websocket_connections`, 10 MiB frame cap; refuses non-socket paths.
- Klippy UDS client (`klippy_uds_address`, default `/tmp/klippy_uds`, `klippy_connection.zig`; dedicated socket per `/klippysocket` client).
- File observer (`file_observer.zig`, `startObserver` in `file_manager.zig`): `inotify` watches via `/proc/self/fd/<dir>`; bounded reads, notifications only (`Resolved` owns path policy, T4); oversized trees warn and run unwatched (`src/main.zig`), other errors abort startup.
- Hardware: PanelDue serial (`paneldue.zig`, `serial.zig`), CAN (`canbus.zig`), GPIO (`gpio_sysfs.zig`, `gpio_input.zig`), buttons (`button.zig`), TD-1 serial polling (`app.zig`).

### To other services

- MQTT broker (`mqtt.zig`, `mqtt_client.zig`; plaintext unless `enable_tls`); `{instance_name}/moonraker/api/request` + sensor topics inbound, status outbound.
- Spoolman HTTP(S)/WS (`spoolman.zig`; TLS only for `https://`).
- Webcam snapshot probes, WLED HTTP, HTTP power devices.
- RSS announcements (default `https://arksine.github.io/moonlight`, `announcements.zig`).
- GitHub API / update downloads (`update_net.zig`, `update_manager.zig`).
- USB IDs (default `https://www.linux-usb.org/usb.ids`, daemon-only `Ctx.start`, `usb_ids.zig`).
- No SSDP/mDNS discovery; `GET /server/zeroconf/ssdp` returns 404 (`zeroconf.zig`).

### CLI, config, and environment

- CLI (`parseArgs`, `src/main.zig`): `-c/--config`, `-d/--data-path` (rejects relative paths), `--compat moonraker|forge-x` (usage error with `--version`/`schema`), `--dump-api` (no socket, `:memory:` DB unless `-d`), `--version`, `schema`, `-o/--output`, `-h`.
- Config (`setParsedConfig` in `app.zig`, `confighelper.zig`) is root of trust; in `[power]`, deprecated `bound_service` overrides `bound_services` if both set (`power.zig`, [POWER_BUTTONS.md](POWER_BUTTONS.md)).
- Env: `git` receives startup env minus `GIT_*` (T3); `HOME` expands `~/` in credential paths (`mqtt_credentials.zig`, `update_net.zig`); no other env config.
- Background workers start only in daemon (`src/main.zig`); tests tick synchronously.

## Assets & secret lifecycle

- **Printer & host control**: physical safety (motion/heaters/power), host code execution via updates/services (T3), writable `gcodes`/`config` (`logs` read-only, `app.zig`).
- **Credentials**: PBKDF2 hashes+salts, plaintext API key, per-user Ed25519 JWT seeds, MQTT creds, in-memory sudo password. DB/backup exposure enables offline cracking and JWT forgery until rotated; restore overwrites all.
- **Print files/history & availability**: design leakage/tampering; single-Core serialization on small ARM means heavy archives/scans degrade UI responsiveness while Klipper continues.
- **Secret flow**: enter via operator files (`moonraker.conf`, `moonraker.secrets`, DB) or authenticated API (`access.login`, privileged `machine.sudo.password`); never anonymous or env. Stored in DB, `AuthCtx`/`MachineCtx` RAM, per-request arenas, `<data>/backup/database/`. Exit as JWT/API key to authed callers, MQTT `CONNECT`, `sudo` stdin.
- **Rotation**: `access.post_api_key` rotates API key ([Repeated requests](#repeated-requests)); logout wipes user JWT seed (revoking all tokens; password change retains seed, `authorization.zig`); MQTT secrets need file edit + restart; restore replaces secrets with unsigned backup (operator must rotate if suspect); older backups retain old secrets.

## Threats

### T1: Full control from the network

Non-loopback `[server] host` without login or overly wide `trusted_clients` grants full control. Code: `listener.zig`, `authenticateRequest` (`authorization.zig`), default bind (`main.zig`).

Controls: default `127.0.0.1:7125`; absent `[authorization]` trusts IPv4 loopback only (`TrustedConfig.ips`, auth still instantiated in `app.zig`); present `[authorization]` trusts only `trusted_clients` (absent = nobody; zero valid entries fails startup with `error.InvalidEntry` in `setTrustedClients`); `force_logins` disables IP trust once >1 user exists; PBKDF2-HMAC-SHA256 100k rounds + login throttling (T5) + default-deny ([Who may do what](#who-may-do-what)).

Residual: no warning/refusal for non-loopback bind with trusted clients and no users; wide CIDR grants `_TRUSTED_USER_` (A2); hostname trust relies on forward+reverse `getent hosts <IP>` match (64 names, 4 concurrent, 5 s timeout); no TLS (T2).

### T2: Reading and changing traffic

On-path interception/tampering of creds, tokens, G-code, requests (`listener.zig`, `http.zig`; `util/tls.zig` is outbound-only). Unmitigated in phobos: deploy on loopback behind a TLS proxy or on trusted LAN/VPN; never describe listener as HTTPS.

### T3: Commands on the host

API-to-host privilege boundary: `update_manager.zig` (`git`, optional apt/pip shell), `machine.zig` (`systemctl`, `sudo -S -l`), `power.zig`, `timelapse.zig` (`ffmpeg`), `analysis.zig` (`estimate`/`process`/`dump_config`).

- **Restart/reboot/services**: `machine.reboot`/`shutdown` refuse inside containers and invoke provider CLI commands (`sudo systemctl`/`sudo reboot|poweroff|halt`, direct root fallback if `sudo` absent, `[machine] shutdown_action: poweroff|halt`); `builtin.is_test` blocks real host power spawns without a mock `RunCmdFn`. `server.restart` re-execs self with original argv (refused during print/update, `server_misc.zig`); services checked against allowlist (`default_allowed_services`, `validServiceName`, `serviceAllowed`).
- **Git/shell/subprocesses**: `gitRun` passes argv without shell (512 KiB cap, 20 s `git_local_timeout_s`), strips `GIT_*` while keeping `HOME`/proxy/SSH (`setGitEnvironment`), validates refs via `gitRefSafe` (blocks leading `-`, whitespace, control chars, `..`, `:`, `~`, `^`). Daemon installs no shell runner; injected runners quote every arg (`shellQuote`/`shellJoin`, `pipInstallRequirements`). `feather_updates.zig` rejects host-power args (`hostPowerArg`) and uses argv `daemonFeatherRun` (`app.zig`; tests inject quoted `featherCmd`/`updateShellOk`). Timeouts TERM then KILL the whole process group (`runGroup`, `util/process.zig`).
- **Sudo**: password piped on stdin only, privileged-tier gated before storing or running `sudo -S -l`, stored only in `MachineCtx.sudo_password` and freed on replace/exit.
- **Timelapse**: `pixelformat` allowlisted; API/DB `extraoutputparams` validated by `validateExtraArguments` (rejects paths/filenames/file-I/O flags; config values trusted); filter chains allowlisted (`unsafeFilterValue`/`filterAllowed`: `scale`, `crop`, `pad`, `fps`, `format`, `setsar`, `setdar`, `transpose`, `hflip`, `vflip`, `rotate`, `null`, `copy`, `trim`, `setpts`, `settb`, `eq`, `hue`, `negate`, `fade`, `unsharp`, `gblur`, `boxblur`, `yadif`, `deinterlace`; rejects file-opening filters like `subtitles`/`lut3d`/`sendcmd=f=`/`movie` and quoted/escaped names/labels).
- **Analysis**: disabled unless `[analysis] enable_estimator: true` or `App.setAnalysisRunner` (else `EstimatorNotAvailable`); downloads require exact version + SHA-256; argv without shell, 1 MiB `max_output_bytes`, 600 s default / 10 s probe, serialized off Core; works on copies in private `0700` dir outside writable roots and atomically replaces only if inode/mtime unchanged under Core.

Residual: `auth_required` is the sole gate on most endpoints; compromised configured Git/update remotes execute as phobos user on service restart (no signature check); estimator dir `<datadir>/tools/klipper_estimator/` and embedder runners are trusted code; `git fetch`/archives/scans consume CPU/disk.

### T4: Escaping the file roots

Path traversal / symlink races (`http.zig`, `Resolved`/`Parent` in `file_manager.zig`, `toolPath`/`Workspace` in `analysis.zig`).

Controls: root-relative paths rejecting `..`/absolute paths; component-wise opens with `follow_symlinks=false`; `Resolved.parent` resolves links per component against real root (<=40 `max_path_links`); `full_access=false` read-only roots; atomic upload replace + active-print lock; `.git` returns 403 and empty permissions (`insideGit`, `resolveRequestPath`, `Resolved.parent`); analysis uses `rootPath`/`resolveRequestPath`, blocks `..` in `dest_config`/`estimator_config`, writes atomically under `config` or `tools/klipper_estimator/` with inode re-check; ZIP caps `Archive.max_entries` + path bytes; `Range: bytes=` applies only after `Resolved` open and clamps to size.

Residual: new code bypassing `Resolved` (always open `toolPath`/`Workspace.resolve` via `parent`/`openFile`, never lexical `abs`).

### T5: Denial of service

Resource exhaustion via slow headers/bodies, WS floods, wide subscriptions (`listener.zig`, `http.zig`, `ws.zig`, `outbox.zig`, `connections.zig`).

Controls: all buffers/queues bounded ([Limits](#limits)); per-request arenas freed on return; 8 emergency-stop-only reserve slots when 128 connections full (503 to others, 2 s head + 2 s body cap, evicts oldest); 5 s stall / outbox cap disconnects clients off Core; login throttle 10 failures / 300 s per username and IP -> 429 (`TooManyAttempts`, `Retry-After: 300`; 4,096-entry memory table `max_login_failures`/`login_failure_window_s`/`max_login_failure_entries`/`loginThrottled`/`dropFailureBucket`, cleared on success/expiry; `[authorization] max_login_attempts` locks IP until restart; job-queue 429 omits `Retry-After`); constant-cost PBKDF2 + uniform 400 error for unknown users (`jsonrpc.zig`); `ipThrottled` blocks account creation too; file observer caps growth (`ObserverWatchLimit`).

Residual: no general per-IP rate limit; raising `http_header_timeout` toward 3600 s holds slots longer (`default_http_header_timeout`/`default_http_body_timeout` = 60 s); restarts clear counters and 4,096-entry eviction allows counter churn; callers without `_remote_ip` bypass account-creation IP throttle; usernames >298 B lack per-name bucket (IP still throttled); archives/compaction/backups are CPU/IO-heavy.

### T6: Forged client address

Spoofed `X-Real-Ip` / `X-Forwarded-For` (`resolveClientAddr` in `authorization.zig`, called from `http.zig`; `[server] use_xheaders` defaults `true` in `app.zig`).

Controls: forwarded IP trusted only if socket peer is itself trusted; IPv4-mapped IPv6 (`::ffff:a.b.c.d`) normalizes to IPv4 (`addrBytes`, `Ip4Address.fromIp6`).

Residual: safe only when clients cannot bypass the proxy directly; non-loopback + `use_xheaders=true` + wide `trusted_clients` escalates to T1 (A2); login counters (T5) currently read claimed IP from any peer when `use_xheaders=true`.

### T7: Requests from other websites

Cross-origin WS/CSRF/reads (`changeAllowed`, `originAllowed`, `corsOriginAllowed`, `buildResponseHeaders`, `extractCreds` in `http.zig`).

Controls:
- WS upgrade requires `Origin` matching request host, `cors_domains`, or (if `cors_domains` set) trusted IP.
- Cross-origin POST/PUT/DELETE/PATCH return 403 before auth. `Sec-Fetch-Site: same-origin` always passes, so a proxy may rewrite `Host`. With `cors_domains: *`, also allowed for same hostname any port (`sameHostName`), HTTPS `Sec-Fetch-Site: same-site`, or home-network suffixes `.lan`/`.local`/`.home`/`.home.arpa`/`.internal`/`.localdomain` (`onHomeNetwork`). Non-browser (no `Origin`) and read methods unaffected.
- `Access-Control-Allow-Origin` echoed only for allowed origins (CR/LF/controls rejected); wildcard omits `Access-Control-Allow-Credentials`.
- `GET /server/redirect` always refused.
- JSON/error headers: `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: no-referrer` (no CSP/HSTS by design); file downloads add `Content-Security-Policy: default-src 'none'; sandbox`.
- Access log redacts `access_token` and `token` ([Logging](#logging)).

Residual: `cors_domains: *` allows uncredentialed cross-origin reads and any-site WS upgrades (usable if browser IP is trusted or site holds a token; prefer explicit origins and header tokens); DNS rebinding matches hostname (pre-v0.14.8 required matching port too); wildcard permits HTTPS same-site subdomains and home-network devices (`.lan`/`.home` are unreserved; drop from `home_suffixes` if ever delegated publicly); cross-origin GET relies on CORS/token; URL tokens leak to proxy/browser logs.

### T8: Trust in the Klippy socket

Local Klippy UDS peer is trusted completely (`klippy_connection.zig`, `/klippysocket` in `http.zig`, `app.zig`, `extensions.zig`).

Controls: socket file permissions; `/klippysocket` requires upgrade auth (`authenticate(..., true)`); `/websocket` identifies once (`ws.zig`; a second attempt is refused before its credentials are read; repeatable only after logout, retaining client data); <=1 agent per connection (`registerAgent`, `extensions.zig`), <=256 agents, <=256 `max_agent_methods` (`error.AgentCapacity`), <=16 concurrent requests/connection; independent request waiters resist status floods (a hung Klippy socket still stalls relay clients); unknown print states map to `JobEvent.other` (never `.standby`/`.started`, `job_state.zig`); off-Core readers snapshot under Core (`snapshotHeaterNames` in `paneldue.zig`, `getLoadedFilename` under job-state lock).

Residual: any local process able to connect can spoof Klippy; tighten socket dir permissions and never relay `/klippysocket` unauthenticated.

### T9: Outbound requests and their answers

SSRF and hostile upstream replies (`announcements.zig`, `rss.zig`, `spoolman.zig`, `webcam.zig`, `wled.zig`, `power.zig`, `update_net.zig`, `usb_ids.zig`, `notifier.zig`).

- **Targets**: configured or logged-in-stored only (never anonymous). Spoolman proxy pinned to configured host `/v1/` with method allowlist, blocks `..` (incl. percent-encoded)/`\`/fragments/second `?`/controls/spaces, depth-guards body, disables redirects (`.redirect_behavior = .unhandled`). Feed names (`validFeedName`) capped at 128 B UTF-8 without `/\?#%`, C0/C1 controls, or bidi marks; `feedUrl` percent-encodes non-ASCII; dev local feeds reload only subscribed feeds with newer mtime (`refreshLocalFeeds`, `hasFeed`).
- **TLS & redirects**: `util/tls.zig` verifies cert + hostname vs system CAs (`insecure` test-only). Requests with caller/device headers or cache validators (`If-None-Match`) fail on redirect (`http_get.zig`, `usb_ids.zig`, avoiding Zig 0.17 `extra_headers` leak; `privileged_headers` never forwarded); others follow <=3 redirects. Updates, releases, estimator, and `usb.ids` reject `https -> http` downgrades at every hop (`InsecureRedirect`, `receiveHeadKeepingTls`).
- **Replies**: bounded size/time (Spoolman 4 MiB / 10 s; WS connect 10 s via `WsClient.connectBounded` in `ws_client.zig`); `usb.ids` <=8 MiB strict parse + atomic replace; RSS transcodes declared ISO-8859-1/windows-1252 (`transcodeDeclaredLatin1`, `cp1252High`), rejecting other invalid bytes; GitHub rate-limit headers displayed only.
- **At-most-once**: retry only on 4xx (`HttpStatusBeforeEffect`) or refused connect; never retry POST on 5xx/timeout (`power.zig`, `wled.zig`; idempotent verbs use `genericRequestRetryable`). Spoolman 5xx drops report as `uncertain`; unsent usage persists to `moonraker`/`spoolman.pending_reports` per `sync_rate` and on stop (startup drops corrupt/non-finite/>128 spools; in-flight not persisted). `Idempotency-Key` guards `toggle` ([Repeated requests](#repeated-requests)).

Residual: logged-in users editing webcams/Spoolman/DB can probe internal hosts (A3); operator-configured `http://` exposes creds/traffic in plaintext.

### T10: Secrets on disk and in memory

`sqlite_store.zig` (`database/moonraker-sql.db`), `file_store.zig` (<=64 MiB/namespace JSON), `authorized_users`.

Controls: PBKDF2+salt passwords (API key and Ed25519 `jwt_secret` stored plaintext); SQLite + WAL/SHM set `0600`; in-memory secrets wiped with `secureZero` (`User.freeValues`, `AuthCtx.deinit`); MQTT secrets loaded at startup only (<=1 MiB, `mqtt_credentials.zig`); `server.config` redacts credential options to `********` incl. `orig` (`isCredentialOption`/`redactedValue` in `server/methods.zig`: `_`/`-`-delimited Unicode-folded tokens `password`, `passwd`, `pwd`, `secret`, `token`, `key`, `apikey`, `authkey`, `privatekey`, `credential`, `credentials`, plus `secrets_path`; excludes `username`, `address`, `port`, `plain`, `enable_api_key`; URLs redact userinfo and matching/`auth` query keys; a password with an unescaped `/`, `?`, or `#` is hidden whole unless it also has an `@` before that character or starts with a valid port number); `access.post_api_key` persists before activating.

Residual: no at-rest encryption (protect datadir + backups, T13); non-matching option names are unredacted; sudo password stays in RAM (T3).

### T11: Harmful uploads

`handleUploadStreaming` (`http.zig`, shared by OctoPrint `/api/files/...`), `gcode_metadata.zig`, `gcode_3mf.zig`, `file_manager.zig`.

Controls: streamed to disk (<=2 GiB, 32 parts, 16 header lines/part, 64 KiB/field); optional SHA-256 `checksum` verified pre-publish; metadata scans 256 KiB head/tail (<=1 MiB head for thumbnails) dropping overflow/non-finite/negative values; corrupt ZIPs return 400 `Invalid archive` (never 500, `errorReply` in `jsonrpc.zig`); non-UTF-8 filenames omitted from listings (`deepCopy` in `json/value.zig` replaces invalid bytes with U+FFFD; RFC 5987 `filename*` requires UTF-8, falling back to `filename`); 3MF Klippy prompts sanitize controls, invalid UTF-8, `\`, `"`, `;`, `|`, `#`, `*` to spaces and cap at 180 B (`upload_prompt.zig`); empty Jinja statements (`{%%}`/`{%   %}`) return `ParseError` (`sensor_template.zig`); writes go through `Resolved` (T4) with active-print protection.

Residual: Klipper executes uploaded G-code by design (A1); parser memory bugs belong to `sec-review` and fuzzing.

### T12: Hardware and its inputs

`paneldue.zig`, `serial.zig`, `canbus.zig`, `gpio_sysfs.zig`, `gpio_input.zig`, `power.zig`, `button.zig`, `sensor.zig`, `mqtt.zig`.

Controls: PanelDue `confirmed_macros` (default `RESTART`, `FIRMWARE_RESTART`) require confirmation; `M290` Z parses finite float before re-formatting (blocks G-code injection); CAN discovery and V4L2 (`video_modes.zig`, <=128 entries, names from `/sys/class/video4linux`) are read-only; GPIO pins config-only; `locked_while_printing` enforced in `setState` (`force=true` internal-only via `setStateForced`/`checkPrintingLock`), active print files protected from `handleDeleteDirectory` even with `force`; finite-number checks on `off_when_shutdown_delay` (>=0), `restart_delay`/`timer` (>0), `timeout`, WLED colors (incl. `set_wled`/`addStrip`, non-finite fallback 0 in `updateColorData`); MQTT <=8 MiB packets, <=32 in-flight ([MQTT.md](MQTT.md)), API requests over MQTT always `need_auth=true` (`mqttApiDispatch` in `app.zig`, `apiResponse` in `mqtt.zig`, rejecting `_current_user` spoofing and duplicate `mqtt_timestamp`).

Residual: physical harm possible if serial port or trusted MQTT topic is compromised (A4).

### T13: Database backup and restore

`POST`/`DELETE /server/database/backup`, `POST /server/database/restore`, `POST /server/database/compact` (`database.zig`, `sqlite_store.zig`, `file_store.zig`; usage in [BACKUP_RESTORE.md](BACKUP_RESTORE.md)).

- **All four**: privileged tier before I/O; serialized via `lockMaintenance` (concurrent -> `Conflict`). Backup, restore, and compact are refused during prints (`printingRefusal`); delete is not. Compact fails if pre-size unreadable (never reports 0).
- **Create/delete**: stored in `<data>/backup/database/` (`backupDir`); `backupFilenameValid` blocks `/`, `\`, NUL, `.`, `..`, `*.tmp`; existing names rejected (`backupExists`); mode `0600`, atomic temp + fsync + dir fsync (+ SQLite check); keeps 10 newest (`max_backups=10`, `pruneBackupsRetain`, sparing just-created backup and restore source; reports `pruned_backups`/`prune_failed` and logs; orphaned `.tmp` cleaned after 1 h); dir-sync failure on delete returns `BackendError`.
- **Restore**: missing source fails first; `snapshotBeforeRestore` (ns timestamp) must succeed before overwriting; SQLite verifies `PRAGMA integrity_check` + `PRAGMA foreign_key_check` (`verifyIntegrity`); single transaction filtering valid `namespace_store` rows (logging dropped empties) and copying `job_history`/`job_totals`/`authorized_users` by column name (`copyTableByName`, failing cleanly on missing read or non-default `NOT NULL` columns via `backupHasColumns`); file backend validates archive header, namespace names (`fileName`), JSON objects, and `max_file*64` (`max_file` = 64 MiB).
- **DB invariants**: `PRAGMA foreign_keys=ON`; `namespace_store` has `CHECK(length>0)` (3-column legacy tables rebuilt; extra-column tables rejected on restore); empty namespaces refused everywhere; file backend rejects `/`, `\`, NUL and >`max_file`; usernames forbid `.`; all SQL params bound (incl. restore `?1`); startup rejects `[database] path: :memory:` (`error.InvalidDatabasePath` in `main.zig`).

Residual: unencrypted, unsigned backups on same disk (10-backup cap can prune last good backup); `examples/backup-offdevice.sh` stages `.incomplete`, verifies pullback via `scripts/verify-backup-restore.sh` (or SHA-256 + local check under `PHOBOS_NO_PULLBACK=1`), and optionally packs `0600` companion tar (excl. live DB/backups/frames; remote perms depend on transfer/umask).

### T14: Debug database calls

`/debug/database/{list,item,table}` (`database.zig`), `/debug/notifiers/test` (`notifier.zig`).

Controls: require login; return `error.Forbidden` unless `[database] enable_database_debug: true` (default `false` in `App.setParsedConfig`), and require privileged tier when enabled (`requireDebugAccess`); `authorized_users` is blocked on every route and table name (`isCredentialNamespace`, filtered from `namespace_store` in `handleTableDebug`); normal routes block `database`/`authorized_users` (`default_forbidden_namespaces`) and writes to `moonraker` (`default_protected_namespaces`); `/debug/notifiers/test` only returns `AppriseNotAvailable`.

Residual: when enabled, privileged callers can inspect/modify non-credential hidden namespaces.

## Shared controls

### Limits

| Resource | Limit | Location |
|---|---|---|
| Connections | 128 + 8 emergency-stop reserve | `max_concurrent_conns`, `reserved_conns` (`listener.zig`) |
| WebSockets (incl. local socket) | 50 (`[server] max_websocket_connections`) | `http.zig` |
| Header / body-stall timeout | 60 s default (1..3600 s) | `default_http_{header,body}_timeout` (`http.zig`) |
| Stalled response reader | 60 s `TCP_USER_TIMEOUT` | `setTcpOptions` (`listener.zig`) |
| Request body / Upload | 1 MiB / 2 GiB (32 parts, 16 hdr/part, 64 KiB/field) | `max_request_body`, `handleUploadStreaming` (`http.zig`) |
| JSON depth / WS frame | 100 (`jv.max_value_depth`) / 10 MiB pre-checked | `json/value.zig`, `util/ws_message.zig` |
| Per-WS / global WS requests | 16 & 1 MiB / 64 extra & 2 MiB extra -> 429 | `ws.zig`, `connections.zig` |
| Outbox unread data | 512 KiB/conn, 2 MiB global above 32 KiB/conn, 5 s stall | `outbox.zig` |
| Subscriptions / Login failures | 1,024 objs/fields; 10/300 s per name & IP (4,096 table) | `connections.zig`, `authorization.zig` |
| Users / Services / Power / WLED | 256 / 512 / 256 / 128 | `authorization`, `machine`, `power`, `wled` |
| Sensors | 256 (<=64 params, <=1,000,000 `max_store_size`) | `sensor.zig` |
| Agents & methods / Announcements | 256 each / 1,024 (evicts dismissed/oldest) | `extensions`, `klippy_connection`, `announcements` |
| Watched dirs / Job delay | 512 dirs, 128 events, 128 KiB paths / 0..1 day | `file_observer.zig`, `job_queue.zig` |

Exceeding service/device/strip/sensor/user caps returns `ServiceUnavailable` (replacement still works; excess stored users warn+skip at startup while API user always loads; oversized sensor config skipped in `app.zig`; removing agent methods frees slots).

### Repeated requests

`Idempotency-Key` header is forwarded as `_idempotency_key` (client-supplied values stripped in `requestParams`, `jsonrpc.zig`); remembers last 128 successful keys in memory per action kind scoped to target (absent key = Moonraker behavior; failed toggles dropped; in-flight duplicate waits on power, returns current state on WLED; `on`/`off` uncached; files use `util/replay_ledger.zig`):
- `access.post_api_key` (`authorization.zig`): remembers last change only.
- User create (`user_create_replays`, `authorization.zig`): re-checks password, returns tokens (else `UserExists`).
- Service start/stop/restart (`machine.zig`), `server.mqtt.publish` (`max_publish_replays`, `mqtt.zig`), `POST /server/files/directory` (`handlePostDirectory`), move/copy (`move_replays`/`copy_replays`, `file_manager.zig`), `server.job_queue.post_job` (per file unless `job_ids`, `job_queue.zig`): replay success without re-executing.
- Power `toggle` (`ToggleLedger`/`processDeviceKeyed`, `power.zig`) & WLED `toggle` (`processKeyed`, `wled.zig`): replay recorded result/state.

### Requests and answers

In `src/transport/http.zig`:
- Pre-routing framing check (`headUnambiguous`/`refuseHead`): duplicate/conflicting `Content-Length`, `Content-Length` + `Transfer-Encoding`, or malformed headers -> 400 + close (blocks smuggling).
- Known path + wrong verb -> 405 + `Allow` (incl. `OPTIONS`, RFC 9110 §15.5.6); unknown path -> 404 (`noRouteResponse`/`allowedMethodsForPath`); `HEAD` only on file downloads.
- Non-object JSON body or bare word without `=` -> 400 `Invalid params` (no fallback to query params; `key=value` forms accepted). `Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS`.
- Single `Range: bytes=` (`ByteRange.parse`, `parseDecimalSaturating`, `downloadRange`, `sendFileStreaming`): valid -> 206 + `Content-Range`, out-of-bounds -> 416, multi/other/malformed -> 200 full file (RFC 9110 §14.2); >`u64::max` saturates; read/seek failure closes connection and logs path+error.
- Upload errors use fixed public messages (`Invalid upload path`, `Write error`, 409; Zig error logged only).
- Mapped statuses (`jsonrpc.zig`): `NotAnObject`/`InvalidServiceName` 400, `GitDirectory`/history-busy (`history.zig`) 409, `CommandFailed`/`ShellFailed`/bad release archive/`StreamTooLong`/lost connect 502, `EntropyUnavailable` 503.

### Wrong configuration

Invalid options are rejected, never silently defaulted (`src/app.zig`):
- **Startup-fatal**: invalid `[authorization]` (`trusted_clients`, `sources`, `force_logins`, `login_timeout`), `[server]` (`http_header_timeout`, `http_body_timeout`, `max_websocket_connections`), `[data_store]` out-of-range sizes, unknown `[machine] provider` (`parseProvider`), non-finite `script_timeout`, negative/non-finite `job_transition_delay`, unknown `file_system_observer` (`error.InvalidValue`).
- **Disables whole optional component** (no worker; endpoints still require auth then return 404 via `App.disable`; listed in `failed_components`): `analysis`, `feather_updates`, `mqtt`, `octoprint_compat`, `paneldue`, `spoolman`, `td1`, `timelapse`, `update_manager`, and `power` (on unknown `type`). Invalid `[update_manager]` clears all sources; invalid `[update_manager <name>]` drops that source incl. built-ins (`update_source.zig`).
- **Skips section**: invalid `[power]`, `[button]`, `[sensor]`, `[wled]`, `[notifier]`, `[webcam]`, `[history_field]`.
- `server.info` warns with section, option, and reason (never value), protecting `update_key`, `locked_while_printing`, `restrict_action_processing`, `enable_tls`, `enable_moonraker_api`.

### Text and numbers

- Option names and semantic tokens fold Unicode like Python `str.lower` (`confighelper.zig`, `unicode_case.zig`, `eqlFoldToken`/`lower`; sections remain case-sensitive; prevents U+212A / dotted-I confusion); usernames never truncated.
- Config numbers follow Python (`validSeparators`/`getInt`/`getFloat`, `buildServerConfig` in `server/methods.zig`): underscores only between digits, hex floats rejected, Unicode `Nd` digits converted (`asciiDigits`/`decimalDigit`, incl. JSON-RPC `timeout` in `json/params.zig`; 256/512 B buffers fail rather than truncate).
- History `since`/`until` must be finite (`InvalidParams`); CPU % uses `roundHalfEven` (`machine.zig`); stored temps reject non-finite (`round2`, `data_store.zig`); used memory floors at 0 (`parseSystemMemory`).
- External text sanitized as Unicode (`safeOutput` blanks controls; `progressText` uses `?`; invalid XML numeric entities like `&#0;`/`&#xD800;` stay literal in `decodeEntity`, `rss.zig`; timelapse `outputName` maps non-`[A-Za-z0-9_-]` to `_`).
- Service, sensor (`replaceMeasurements`), and WLED ordering is hash-independent for deterministic replay.

### Logging

Operational stderr/journal only (no persistent security audit log). Logs 5xx faults (`logFault`, `jsonrpc.zig`/`http.zig`; not 4xx), failed logins (user+IP, no secret; `recordLoginFailure`), malformed JSON-RPC (transport/conn/id, no payload), HTTP I/O/upgrade errors (IP+error; clean WS opens silent), slow REST (`took X ms`), git/Spoolman/WLED/announcement/MQTT/backup-prune failures. Control chars escaped (`writeEscaped`, `main.zig`); access log escapes target/user/IP and redacts `access_token`/`token` (`writeLogSafe`/`writeLogTarget`, `http.zig`). User/auth events emit Moonraker `authorization:*` notifications only.

### Fuzzing

Every untrusted-input parser has fuzz tests; two are structure-aware (`fuzz_ws_bound` in `ws.zig` for `identify`/`websocket.id`; `fuzz parse: structure-aware…` in `rss.zig` for UTF-8/`guid`/finite dates). Test-only.

## Build and release

- Static musl + vendored SQLite (`vendor/sqlite/sqlite3.c`, `sqlite_c.zig`, `build.zig`); `tools/release/prepare.py` verifies `sqlite3.c` SHA-256 and records it in `buildinfo` and CycloneDX SBOM.
- PIE (`exe.pie=true`, verified `DYN` in `build-release.sh`) and full RELRO (`link_z_relro=true`, `link_z_lazy=false`, verified >=3 sites in `check.sh` and `GNU_RELRO`+`BIND_NOW` in release check).
- Reproducible (`--seed=0`, `SOURCE_DATE_EPOCH=0`, `LC_ALL=C`, `TZ=UTC`, `XDG_CACHE_HOME=.scratch/zig-global-cache`) and compiler-pinned (`check_pinned_zig` across `test.sh`, `build-release.sh`, `coverage.sh`, `common.sh`, `check.sh`).
- Tool fetchers (`setup-ci-uv.sh`, `setup-ci-zig.sh`, `install-vegeta.sh`, `.github/actions/setup/action.yml`) enforce HTTPS/TLS 1.3 + timeouts + SHA-256 + version checks; scripts incl. `measure-memory.sh` and `verify-backup-restore.sh` support `-h|--help` and reject unknown args. `plot_perf.py` uses locked env matplotlib only.
- All release assets (`phobos-*`, `SHA256SUMS`, `sbom.cdx.json`, `profiles.tsv`, `buildinfo.txt`, `release-notes.md`) get GitHub SLSA provenance before publish (`.github/workflows/ci.yml`, [CI.md](CI.md)); `test_workflow_actions_are_sha_pinned_and_release_assets_attested` (`tools/release/tests/test_prepare.py`) enforces 40-hex SHA action pins and full attestation coverage.
- Zero-test runs fail in CI lanes, `build.zig` policy test, and strict `scripts/test.sh`. CI verifies `SHA256SUMS`; phobos itself does not verify update signatures (T3).

## Abuse cases

Derived from code (unexploited); attacker is authenticated/trusted except A6.

- **A1 (Full control)**: any auth method (password, API key, oneshot, trusted IP) controls G-code, uploads, power, allowlisted services, and updates (single `auth_required` flag; only `isPrivilegedUser` restricts privileged tier). Unkeyed `toggle` flips on every retry.
- **A2 (Trusted-client spoofing)**: subnet in `trusted_clients` grants `_TRUSTED_USER_` to all hosts in it; with `use_xheaders=true`, also anyone able to inject headers through a trusted proxy.
- **A3 (Internal SSRF)**: caller modifying webcams, Spoolman, or DB can trigger fetches via webcam test, Spoolman proxy (bounded to `/v1/` on configured host), WLED, or HTTP power devices.
- **A4 (Trusted host/broker injection)**: writers to Klippy/phobos UDS, PanelDue serial, or MQTT sensor/API topics can spoof state/readings or register/invoke agent methods (`extensions.zig`).
- **A5 (Authenticated DoS / flash wear)**: slow headers (60..3600 s × 128 conns), 2 GiB uploads, repeated metadata/archive scans, wide subscriptions; config writer can allocate 64×1,000,000 sensor histories. No per-client quota.
- **A6 (Password guessing, unauthenticated)**: `access.login` (`authorization.zig`) enforces 10/300 s per name and IP before 100k-round PBKDF2 with uniform error/timing, but allows ~10 guesses/5 min indefinitely, 5-min user lockout DoS, 4,096-entry table eviction under distributed attempts, and no per-name/missing-`_remote_ip` account-creation throttle.
- **A7 (Backup secret theft/overwrite)**: API key or trusted IP can create/read plaintext backup (`authorized_users` + API key) or restore crafted DB; regular JWT blocked on backups, user CRUD, and API key (`handleUserPost`/`Delete`, `handle{Get,Post}ApiKey`); debug routes block `authorized_users` (T14); 10-backup cap can prune last good backup (T13).
- **A8 (MQTT API calls, closed)**: MQTT API requests run with `need_auth=true` (`mqttApiDispatch`, `apiResponse`) plus dispatcher default-deny; kept as regression reminder for future transports.
- **A9 (Analysis resource use)**: enabled estimator consumes CPU/disk on requests, uploads, and rescans (serialized with timeout, no per-client quota).

### Difference from Moonraker: `/klippysocket` after logout

Moonraker checks auth on `/klippysocket` only at open (`_process_logout` in `websockets.py` iterates `clients`, not `bridge_connections`; verified in `50a2441acf64` and `73e8d797660c`), requiring a restart after logout/deletion. phobos closes `/klippysocket` bridges on logout/deletion since v0.12.0.

## Rules for new code

- **Permissions**: keep `auth_required` default `true`; pass `need_auth` and restrict `trusted`/`INTERNAL` per [Who may do what](#who-may-do-what); read forwarded IPs only via `resolveClientAddr`; admin/secret-copy/secret-use handlers must call `isPrivilegedUser` and join `takesIdentity`; never add callers to `jwtUser(..., check_exp=false)`; preserve single-identify kind and one-agent-per-connection; never skip debug namespace checks without recorded rationale.
- **Input**: open files only via `Resolved`; bound all bodies, subscriptions, buffers, and long-lived lists on both create and load; allowlist services, updates, and FFmpeg filters; parse hardware inputs as numbers before formatting into G-code; guard deadlines/timers/stored numbers with `isFinite` and avoid `catch unreachable` in parsers; reject empty template keywords; reject invalid security/access config values rather than defaulting/clamping.
- **Data & secrets**: never retain secrets in request arenas or long-lived lists (`AGENTS.md`); protect external secret files like the DB; refuse redirects on credentialed outbound requests; redact `access_token`/`token` and escape controls in all logs/transports; mirror storage rules in both SQLite and file backends; parse git filenames with `git status --porcelain -z` (plain `--porcelain` only for non-empty check).
- **Repeated actions**: never retry device POST or Spoolman report after 5xx/timeout (4xx may retry); use transport-stripped `Idempotency-Key` scoped to target for stateful toggles (record post-success only; `on`/`off` uncached); never persist uncertain in-flight reports; report pruned restore points to callers.

## Reporting and response

Report privately per [SECURITY.md](../SECURITY.md) (commit/release, config, repro steps, no real creds, no pre-fix disclosure; dependency bugs to maintainers). Only the current release receives fixes (`scripts/build-release.sh`, `docs/releases/`); no SLA, severity scale, or CVE process is defined yet. No persistent security audit log ([Logging](#logging)); `server.logs.rollover` returns "File Logging Disabled" (`server_misc.zig`).

## Maintenance

On each review: (1) update "Last reviewed"; (2) re-run `rg "Listener.bind|registerEndpoint|connect\(|fetch|std.http.Client" src`; (3) date-close or date-remove fixed threats; (4) cite a source path for every claim. Keep everything before Threats readable in <=10 minutes; move deep detail to sec/authz reviews.

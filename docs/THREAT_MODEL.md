# Threat model

Last reviewed: 2026-12-23. Past reviews are in the git history of this file.

The repository names no owner and no review schedule for this page. Assign them for the whole
program, and do not invent them here.

The page covers the daemon in `src/`, its configuration and database on disk, and the connections it
opens to other services. It records threats and where they live, and it changes no code. Fixes for
single vulnerabilities belong to a security review (sec-review), missing permission checks to an
authorization review (authz-review), and known CVEs in dependencies to a dependency review
(deps-review).

phobos is an HTTP and WebSocket API daemon that drives a 3D printer through Klipper. It reimplements
Moonraker in Zig with little memory. By default it listens on `127.0.0.1:7125`, which
`[server] host` and `port` change (`StartupConfig` and `extractBindAddr` in `src/main.zig`,
`Listener.bind` in `src/transport/listener.zig`).

Two facts matter for everything below:

- **phobos has no TLS listener.** Its traffic is plain HTTP, unless a trusted reverse proxy in front
  of it terminates TLS (T2).
- **There is essentially one role.** Whoever is authenticated can run G-code, switch power devices,
  manage files, control systemd services and run the update manager. Moonraker works the same way. A
  few calls need more than a login, see [Who may do what](#who-may-do-what).

## Risk summary

STRIDE names the kinds of threat: spoofing, tampering, repudiation, information disclosure, denial
of service and elevation of privilege.

| Threat | Kind | Risk | What remains |
|---|---|---|---|
| [T1](#t1-full-control-from-the-network) Full control from the network | spoofing, elevation | High | No warning when phobos listens beyond loopback without a login |
| [T2](#t2-reading-and-changing-traffic) Reading and changing traffic | disclosure, tampering | High beyond loopback | No TLS in phobos |
| [T3](#t3-commands-on-the-host) Commands on the host | elevation | High impact, needs a login | Every logged-in user reaches updates and services |
| [T4](#t4-escaping-the-file-roots) Escaping the file roots | tampering, disclosure | Medium | New code that opens paths without `Resolved` |
| [T5](#t5-denial-of-service) Denial of service | denial of service | Medium | No limit on requests per address |
| [T6](#t6-forged-client-address) Forged client address | spoofing | Medium | Safe only while clients cannot reach the port directly |
| [T7](#t7-requests-from-other-websites) Requests from other websites | spoofing, disclosure | Medium | Tokens in URLs, `cors_domains: *` |
| [T8](#t8-trust-in-the-klippy-socket) Trust in the Klippy socket | tampering, elevation | Medium | A local process can pose as Klippy |
| [T9](#t9-outbound-requests-and-their-answers) Outbound requests and their answers | tampering, disclosure | Low to medium | Logged-in users can point phobos at internal services |
| [T10](#t10-secrets-on-disk-and-in-memory) Secrets on disk and in memory | disclosure | Medium | The database is not encrypted |
| [T11](#t11-harmful-uploads) Harmful uploads | tampering, denial of service, close to code execution | Medium | Uploaded G-code is executed by design |
| [T12](#t12-hardware-and-its-inputs) Hardware and its inputs | tampering, denial of service, physical harm | Low to medium | Serial port and broker are trusted |
| [T13](#t13-database-backup-and-restore) Database backup and restore | disclosure, elevation | High impact, needs the API key or a trusted address | Backups are plain, unsigned copies of all secrets |
| [T14](#t14-debug-database-calls) Debug database calls | disclosure, tampering | Low | Reachable only after the operator turns them on |

phobos has no complete answer to the following threats. The worst comes first. This page only ranks
them. The fixes belong to the reviews named above.

1. T2: only the deployment can add TLS.
2. T13: backups are plain and unsigned, and a restore replaces the secrets.
3. T5: an operator can raise the header timeout toward 3600 s. The default is 60 s. The login
   throttle takes care of the other half, the guessing of passwords.
4. T1: phobos can listen beyond loopback without requiring a login.
5. T14: the debug calls skip the namespace rules.
6. T7: tokens can stand in URLs, and `cors_domains: *` admits every site. The wildcard does not
   allow reads with credentials.
7. T10: the database is not encrypted.

Four places carry more than one of these risks, so one mistake there costs the most:

1. The options `[server] host` and `trusted_clients` decide T1, T2 and T6 together.
2. `authenticateRequest` and the default deny of the dispatcher (`src/jsonrpc.zig`) are the only
   permission checks. Apart from the privileged calls there are no roles, so every login reaches T3
   and T11.
3. The database file and its unsigned backups hold all long-lived secrets (T10, T13).
4. The dispatcher relies on the `trusted` and `user` values that each transport sets. A forgotten
   `need_auth` is covered by the default deny. A transport that wrongly sets `trusted=true`, or
   accepts a forged `user`, is not.

## Who may do what

Every route has one flag, `auth_required` (`src/server/registry.zig`), which is true by default.
`authenticateRequest` (`src/components/authorization.zig`) accepts these credentials in this order:

1. A JWT signed with Ed25519. An access token is valid for 1 h and a refresh token for
   `login_timeout`. The expiry is always checked. An expired or invalid JWT is refused even on a
   route that needs no login: `authenticateRequest` calls `jwtUser(..., true)`.
2. A oneshot token. It works once, within 5 s, and only from the IP address that asked for it. It
   carries the identity of the user who asked and ends with that login.
3. The API key, compared in constant time.
4. The IP address, if it is a trusted client. With `force_logins` this stops as soon as more than
   one user exists, which means a real user next to the built-in API user.

Some calls need the **privileged tier**: the API key (`_API_KEY_USER_`) or a trusted address
(`_TRUSTED_USER_`). `isPrivilegedUser` in `src/components/authorization.zig` decides. The JWT of a
user who logged in with a password gets `Forbidden` for:

- creating and deleting accounts, one's own included, and listing the users;
- reading and changing the API key;
- setting the sudo password of the host with `machine.sudo.password`, and using it through
  `machine.sudo.info?check_access=true`, which runs `sudo -S -l`. The plain `machine.sudo.info`
  stays open to every logged-in user (`handleSudoPassword` and `handleSudoInfo` in
  `src/components/machine.zig`);
- creating, deleting and restoring database backups, and compacting the database
  (`requirePrivileged` in `src/components/database.zig`);
- all `debug.database.*` calls, also when `[database] enable_database_debug` is on
  (`requireDebugAccess` in `src/components/database.zig`).

The tier does not cover G-code, power, services and updates. Every logged-in user reaches those (T3,
A1).

These handlers learn the caller from the dispatcher and from the HTTP transport, which add the
identity only for the methods in `takesIdentity` (`src/jsonrpc.zig`). A call without an identity
counts as an internal caller and is allowed. A new privileged handler therefore has to be in that
list.

The dispatcher also denies by default. A caller from the network without an authenticated user
cannot use a method that needs a login, even if its transport forgot to set `need_auth`:
`need_auth or (!trusted and transport != INTERNAL and user == null)`. The check runs before the
handler. `Caller.trusted` is false by default. A transport sets it only when no authorization
component exists (`srv.auth == null` in `src/transport/http.zig` and `src/transport/ws.zig`).
Callers inside the process use the transport `INTERNAL`, which skips authentication and which no
socket can reach.

`access.info` needs no login. It tells an anonymous caller which logins are possible, whether one is
required, and whether the caller is trusted. This is intended, as in Moonraker, and the risk is low.

## Trust boundaries

| Boundary | What crosses it | Where it is checked |
|---|---|---|
| Network client to HTTP and WebSocket | requests, bodies, frames, tokens in URLs | `extractCreds` in `src/transport/http.zig`, then `authenticateRequest`; origin check, size limits (T1, T5, T7) |
| Transport to handlers | parsed JSON-RPC and REST parameters | dispatcher in `src/jsonrpc.zig`; handlers run one at a time under `Core.run` (`src/server/core.zig`), except those declared `off_core` |
| phobos to Klippy | JSON-RPC in both directions, `/klippysocket` relays | permissions of the socket file; login for `/klippysocket` (T8) |
| phobos to its database | users, API key, JWT seeds, history, jobs, settings, backups | bound SQL parameters, namespace rules, file mode `0600` (T10, T13, T14) |
| phobos to the host | `systemctl`, `git`, optional shell, `sudo -S -l`, ffmpeg, GPIO, estimator | allowed names, structured arguments, privileged tier for sudo (T3) |
| phobos to hardware | G-code, power and GPIO, PanelDue, CAN | the login of the API; confirmation of PanelDue macros; CAN is only read (T12) |
| phobos to other services | MQTT, Spoolman, webcams, feeds, updates, WLED | configured addresses, TLS verification, size and time limits (T9) |
| Build to release | binaries, checksums, provenance | [Build and release](#build-and-release) |

The step from phobos to the host is the one where privileges rise. Only endpoints that need a login
lead there. Check this for each new endpoint.

phobos trusts these inputs although they come from outside:

- the IP address of the socket peer, if the configuration lists it;
- whoever answers on the Klippy socket, because the file system decides who can;
- MQTT messages on subscribed topics;
- answers from Spoolman, webcams, the announcement feed and update servers, as far as the parsers
  accept them;
- serial frames from a PanelDue and replies on the CAN bus.

## Ways in and out

These lists come from the code (`Listener.bind`, `registerEndpoint`, outbound `connect` and
`fetch`). Repeat the searches at each review, see [Maintenance](#maintenance).

### From the network

- One TCP listener. `src/main.zig` binds `[server] host` and `port`, `Listener.serveWith`
  (`src/transport/listener.zig`) accepts, and `connHandler` (`src/transport/http.zig`) serves the
  connection. It sets only `SO_REUSEADDR`, so a port in use stops the start. There is no TLS
  listener and no second port for administration, debugging or metrics.
- HTTP routes, `POST /server/jsonrpc`, `GET /server/redirect` (always 400) and the files under
  `/server/files/<root>/...`. All go through `handleParsed` in `src/transport/http.zig` and the
  `Registry` in `src/server/registry.zig`. `registerEndpoint` is called in `src/components/*.zig`
  and `src/app.zig` for 135 endpoints. `--dump-api` prints them, and `api/api_surface.json` has
  Moonraker's.
- `GET /` (`src/transport/welcome.zig`), a status page that answers 200 to every visitor. Without access
  to the API it shows only the visitor's address, the requested `Host`, whether `cors_domains` is set
  and whether a login is required, as `access.info` does. The state and message of Klipper, the
  version, the socket path, warnings, failed components and announcements need access. `esc` escapes
  every value for HTML. A `Host` with characters that no host name has is dropped, and links in
  announcements must be `http(s)`. The Content-Security-Policy allows the page's own style sheet by
  hash and no script. The page has no CORS headers, cannot be framed and is not stored.
- The WebSocket `/websocket`. It authenticates when it opens, or stays without a user until
  `server.connection.identify` brings an `access_token` or `api_key` (`handleIdentify` in
  `src/transport/ws.zig`). T8 describes identification.
- The WebSocket `/klippysocket`, a relay to Klippy. It needs a login when it opens (`serveUpgrade`
  in `src/transport/http.zig`).
- The aliases of the OctoPrint API under `/api/...` (`src/components/octoprint_compat.zig`), among
  them the selection and upload of files and `POST /api/printer/command`.
- The debug routes `/debug/database/list`, `/debug/database/item`, `/debug/database/table` and
  `POST /debug/notifiers/test`. They exist in every build and need a login (T14).
- Backup, restore and compaction of the database (T13).

A logout or the deletion of a user returns the user's `/websocket` connections to the state without
a user, and closes the user's `/klippysocket` relays, which cannot authenticate again
(`invalidateUser` and `endBridges` in `src/server/connections.zig`). A changed password or a new API
key ends neither. Moonraker keeps the relays open, see
[below](#difference-from-moonraker-klippysocket-after-logout).

### On the host

- The local socket `<data path>/comms/moonraker.sock` (`src/transport/local_socket.zig`), as in
  Moonraker. Whoever may write to the socket file has the whole API without credentials, as a
  trusted client does, also with `force_logins`. The umask of the process decides the mode of the
  file, which usually lets only its user write. Keep `comms/` out of shared and network folders. Its
  clients count toward `max_websocket_connections`, and a message ends at 10 MiB. phobos leaves a
  file at that path alone if it is not a socket.
- The Unix socket of Klippy, where phobos is the client: `klippy_uds_address`, `/tmp/klippy_uds` by
  default (`src/components/klippy_connection.zig`). Each `/klippysocket` client gets a connection of
  its own.
- The file observer (`src/components/file_observer.zig`). `startObserver` in
  `src/components/file_manager.zig` starts it when `[file_manager] file_system_observer` is
  `inotify`. It watches the file roots through `/proc/self/fd/<dir>` (`inotify_add_watch`), reads
  the kernel's events within fixed limits, and only reports changes. Which paths are allowed stays
  with `Resolved` (T4). If the tree is too large for the limits at the start, phobos serves it
  without watching and logs a warning (`startObserver` in `src/main.zig`). Any other error of the
  observer stops the start.
- Hardware: the serial port of a PanelDue (`[paneldue] serial`, `src/components/paneldue.zig`,
  `src/components/serial.zig`), CAN discovery (`src/components/canbus.zig`), GPIO
  (`src/components/gpio_sysfs.zig`, `src/components/gpio_input.zig`), buttons
  (`src/components/button.zig`) and the serial polling of TD1 devices (`src/app.zig`).

### To other services

- An MQTT broker, in plain text unless `enable_tls` is on (`src/components/mqtt.zig`,
  `src/components/mqtt_client.zig`). API requests on `{instance_name}/moonraker/api/request` and
  sensor topics come in, and status goes out.
- Spoolman over HTTP or HTTPS and over WebSocket, which uses TLS only when the server URL starts
  with `https://` (`src/components/spoolman.zig`).
- The test of webcam snapshots, WLED strips and power devices with an HTTP interface.
- The announcement feed, `https://arksine.github.io/moonlight` by default
  (`src/components/announcements.zig`), which is parsed as RSS.
- Update downloads and the GitHub API (`src/components/update_net.zig`,
  `src/components/update_manager.zig`).
- The list of USB names, `https://www.linux-usb.org/usb.ids` by default
  (`src/components/usb_ids.zig`). Only the daemon fetches it, through `Ctx.start`.

phobos does not announce itself. It joins neither SSDP nor mDNS, and `GET /server/zeroconf/ssdp`
answers 404 (`src/components/zeroconf.zig`).

### Command line, configuration and environment

- The command line (`parseArgs` in `src/main.zig`) has `-c/--config`, `-d/--data-path`,
  `--compat moonraker|forge-x`, `--dump-api`, `--version`, `schema`, `-o/--output` and `-h`.
  `--dump-api` opens no socket and uses a database in memory, unless it gets a data path. `--compat`
  with `--version` or `schema` is a usage error. So is a relative `--data-path`, so the daemon never
  looks for its data in the current directory.
- The configuration file is the root of all privileges. Whoever can write it is already an operator.
  It holds `[server]` (`host`, `port`, `use_xheaders`, `max_websocket_connections`,
  `http_header_timeout`, `http_body_timeout`), `[authorization]` (`trusted_clients`, `cors_domains`,
  `force_logins`, `enable_api_key`, `login_timeout`), `[machine]` (`provider`, `script_path`), the
  sources of `[update_manager]`, `[mqtt]` with its templates for secrets, and the file roots.
  `setParsedConfig` in `src/app.zig` applies it, and `src/config/confighelper.zig` parses it. In
  `[power]`, `bound_service` is a deprecated alias of `bound_services` and wins if both are set
  (`src/components/power.zig`, [POWER_BUTTONS.md](POWER_BUTTONS.md)).
- The environment reaches git without its `GIT_*` variables (T3). `HOME` also replaces `~/` in the
  paths of credential files (`src/components/mqtt_credentials.zig`,
  `src/components/update_net.zig`). No other variable acts as configuration.
- Background work starts only in the daemon (`src/main.zig`): the connection to Klippy, the sensor
  sampler, the file observer, the refresh of announcements, updates and USB names, the polling of
  services, and PanelDue, TD1 and buttons. Tests run these steps synchronously.

## What is at stake

- **Control of the printer and the host.** Motion, heaters, fans, power devices, services and
  updates. The harm is physical: a damaged machine, a fire from an uncontrolled heater, ruined
  prints. Control of the API is almost control of the printer, and through T3 almost control of the
  host as the user that runs phobos.
- **Credentials.** Password hashes and salts, the one API key, a JWT seed per user, the MQTT login
  and the sudo password. Whoever reads the database or a backup can guess passwords offline and
  forge JWTs until the secrets are rotated. A restore can replace all of them.
- **Print files and history.** G-code, thumbnails, metadata, job history and logs. Reading them
  leaks designs. Changing them changes the printed object.
- **Availability.** phobos handles requests one at a time on a small ARM board. A long archive or
  metadata scan slows down the whole interface. Klipper keeps printing, but nobody can control or
  watch the print.
- **Integrity of the host.** The roots `gcodes` and `config` are writable through the API
  (`full_access`), and `logs` is read-only (`src/app.zig`). The update manager can rewrite code with
  `git reset --hard`, and services run that code later.

### The path of a secret

Credentials enter in two ways: from files of the operator (configuration, `moonraker.secrets`, the
database in the data directory), or from API calls with a login (the password of `access.login`, and
`machine.sudo.password` from the privileged tier). They never come from anonymous requests or from
the environment.

They are stored in the database (hashed passwords, but the API key and JWT seeds as they are), in
the memory of `AuthCtx` and `MachineCtx`, for the length of a request in its arena, and in the
backup files under `<data_path>/backup/database/`.

They leave as JWTs or the API key to an authenticated caller, in the MQTT CONNECT packet to the
configured broker, and on the standard input of `sudo`.

Rotation works like this:

- `access.post_api_key` makes a new API key. A client should store the returned key at once, see
  [Repeated requests](#repeated-requests).
- A logout deletes the JWT seed of the user, which ends all of the user's tokens, and the next login
  creates a new one. A changed password keeps the seed (`src/components/authorization.zig`).
- MQTT secrets change with their files and a restart. There is no reload while phobos runs.
- A restore (`server.database.restore`) replaces the stored secrets with those of an unsigned file.
  Rotating them after a restore that looks wrong is the task of the operator, and no code enforces
  it.
- Backups that already exist keep the old secrets.

## Threats

### T1: Full control from the network

If `[server] host` opens phobos beyond loopback and no login is required, anyone who reaches the
port controls the printer and the host. The same happens with a wide `trusted_clients` list. The
boundary is the one between the network and the listener.

Code: `src/transport/listener.zig`, `authenticateRequest` in `src/components/authorization.zig`, and
the default address in `src/main.zig`.

What protects phobos:

- The default address is `127.0.0.1:7125`.
- Without an `[authorization]` section, only IPv4 loopback is trusted (`TrustedConfig.ips`). The
  component that checks logins exists in this case too (`src/app.zig`).
- With the section, `trusted_clients` alone decides who is trusted. If the option is missing, nobody
  is. A list without one usable IP address, range or host name stops the start with
  `error.InvalidEntry` (`setTrustedClients`).
- `force_logins` ends the trust in addresses once more than one user exists.
- Passwords are stored as PBKDF2-HMAC-SHA256 with 100k rounds. T5 describes the limit on failed
  logins.
- Tokens, the order of the credentials and the default deny are described in
  [Who may do what](#who-may-do-what).

What remains:

- phobos neither warns nor refuses when it listens beyond loopback with trusted addresses and no
  real user. Treat loopback, or a proxy in front of phobos, as the only safe default.
- Without `force_logins`, every address in a listed range is `_TRUSTED_USER_`. A wide range leads
  straight to A2.
- A host name in `trusted_clients` has to match the name that `getent hosts <IP>` returns, and that name
  has to resolve back to the address. Whoever controls both lookups controls this trust. At most 64 names are
  accepted, four lookups run at a time, and each ends after five seconds.
- There is no TLS (T2).

### T2: Reading and changing traffic

Anyone on the path between client and phobos can read passwords, tokens and files, and can change
G-code and requests.

Code: `src/transport/listener.zig` and `src/transport/http.zig`. `src/util/tls.zig` serves outbound
connections only.

phobos itself does nothing against this. The answer lies in the deployment: bind to loopback behind
a proxy that terminates TLS, or stay in a trusted LAN or VPN. The risk is high as soon as phobos is
reachable beyond loopback or through a router. Never describe the listener as HTTPS.

### T3: Commands on the host

Updates, services, power devices, timelapse rendering and print time analysis run programs on the
host. This is where privileges rise from the API to the user that runs phobos.

Code: `src/components/update_manager.zig` (`git fetch`, `git reset --hard`, a shell runner for apt
and pip), `src/components/machine.zig` (`systemctl`, `sudo -S -l`), `src/components/power.zig`,
`src/components/timelapse.zig` (ffmpeg) and `src/components/analysis.zig`
(`server.analysis.estimate`, `server.analysis.process`, `server.analysis.dump_config`).

Restart, reboot and services:

- `machine.reboot` and `machine.shutdown` do nothing on purpose and answer "ok"
  (`src/components/machine.zig`).
- `server.restart` runs the same program again with the same arguments, none of them from the
  request. Every authenticated caller may use it, but not during a print or an update
  (`src/components/server_misc.zig`).
- Service names must be on a list (`default_allowed_services`, `validServiceName`,
  `serviceAllowed`).

Git, shell and subprocesses:

- git gets its arguments as a list, without a shell (`gitRun`). Its output ends at 512 KiB, and a
  local command at 20 s (`git_local_timeout_s`).
- All `GIT_*` variables are removed from its environment, among them `GIT_DIR`, `GIT_WORK_TREE` and
  `GIT_INDEX_FILE`. `HOME` and the variables for proxies and SSH stay (`setGitEnvironment`).
- Revisions, branches and refs have to pass `gitRefSafe` before `describe`, `rev-parse`, `checkout`
  or `reset --hard` sees them. It refuses a leading `-`, whitespace, control characters, `..`, `:`,
  `~` and `^`. A ref from the configuration or a remote, such as `--upload-pack=…`, therefore cannot
  become a git option.
- The daemon installs no shell runner. A runner for apt and pip gets every word in single quotes,
  with quotes inside escaped (`shellQuote`, `shellJoin`, used by `pipInstallRequirements`). A name
  with spaces, `;` or `$(...)` cannot start a second command.
- The Forge-X update adapter (`src/components/feather_updates.zig`) turns the remote methods of
  Klippy into `machine.update.client` or `gitRun`. It refuses arguments that would power the host
  off (`hostPowerArg`) and does not reboot. The daemon runs git with a list of arguments
  (`daemonFeatherRun` in `src/app.zig`). Only tests install a shell (`featherCmd`, and
  `updateShellOk` in `src/testutil/server.zig`), and it gets quoted words too.
- When a subprocess exceeds its time limit, its whole process group gets TERM and then KILL, so no
  grandchild keeps a pipe open (`runGroup` in `src/util/process.zig`).

The sudo password:

- It reaches `sudo` on standard input and never as an argument.
- Setting it and using it need the privileged tier. Both handlers refuse before they store anything
  or run `sudo -S -l`, so a normal account can neither overwrite the password nor test guesses of
  it.
- It is kept in memory only (`MachineCtx.sudo_password`) and freed when it is replaced or phobos
  stops.

Timelapse rendering:

- `pixelformat` accepts only bare names of formats from a list.
- `extraoutputparams` from the API or the database has to pass `validateExtraArguments`. It accepts
  listed output options and refuses paths, bare file names and options that read or write files. A
  value from the configuration file is trusted, because the operator wrote it.
- Filters have to be on a list of pure transformations (`unsafeFilterValue`, `filterAllowed`):
  scale, crop, pad, fps, format, setsar, setdar, transpose, hflip, vflip, rotate, null, copy, trim,
  setpts, settb, eq, hue, negate, fade, unsharp, gblur, boxblur, yadif and deinterlace. The check
  understands chains of filters. It refuses filters that open files, such as `subtitles=`, `lut3d=`,
  `sendcmd=f=` and `movie=`, and it refuses quoted or escaped names and labels, because FFmpeg
  removes the quotes.

Print time analysis:

- It is off unless `[analysis] enable_estimator` is true or a program that embeds phobos calls
  `App.setAnalysisRunner`. Otherwise its calls answer `EstimatorNotAvailable`.
- A download needs an exact version and a SHA-256 sum.
- The estimator gets a list of arguments without a shell. Its output ends at 1 MiB
  (`max_output_bytes`), a run at 600 s by default and the first test of the program at 10 s. Runs
  wait for each other, outside Core.
- It works on copies in a private directory (`0700`) outside the roots that the API can write to.
  The result replaces the file in one step, after a check under Core that inode and modification
  time are unchanged.

What remains:

- The impact is high, and `auth_required` is the only barrier for most of these endpoints. Check
  each new registration.
- The update sources, `repo_path`, branches and `[analysis]` come from the configuration
  (`loadAnalysis` in `src/app.zig`), so phobos trusts them. A malicious source, or a remote
  repository that was taken over, gets its code executed as the user that runs phobos, at the next
  restart of the service. git protects the transport as the configured remote and git's own defaults
  do. phobos adds no check, and it verifies no signature of an update.
- An enabled estimator runs as the user that runs phobos, from `<datadir>/tools/klipper_estimator/`.
  Treat that directory as code. A runner that an embedding program supplies is trusted code.
- `git fetch`, archives and metadata scans cost CPU time and disk access on a small machine.

### T4: Escaping the file roots

A crafted path or a symbolic link that changes at the right moment could read or write files outside
the roots.

Code: the file routes in `src/transport/http.zig`, `Resolved` and `Parent` in
`src/components/file_manager.zig`, and `toolPath` and `Workspace` in `src/components/analysis.zig`.

What protects phobos:

- Paths are relative to a root. `..` and absolute paths are refused, and every part is opened from
  the handle of the directory before it with `follow_symlinks=false`. `Resolved.parent` resolves
  links part by part against the real root, refuses the ones that lead out, and follows at most 40
  (`max_path_links=40`).
- Roots with `full_access=false` are read-only.
- An upload goes to a temporary file first and then replaces its target in one step. A file that is
  being printed cannot be replaced.
- `.git` is never served, changed, uploaded into or reached through a link (403), because its
  configuration can hold credentials for remotes. Listings show it without permissions (`insideGit`,
  `resolveRequestPath`, `Resolved.parent`).
- Print time analysis uses the same checks (`rootPath`, then `resolveRequestPath`). `dest_config`
  and `estimator_config` refuse `..`. `dump_config` writes only below the `config` root or
  `tools/klipper_estimator/`, with `createFileAtomic` and a second look at the inode.
- An archive (`server.files.zip`) has a limit on files (`Archive.max_entries`) and on the bytes of
  its names.
- A `Range: bytes=` header gives no access that a full download would not give. It is read only
  after `Resolved` opened the file, and the range is cut to the size of the file.
  [Requests and answers](#requests-and-answers) describes it.

What remains: new code that opens a path without `Resolved`. `toolPath` and `Workspace.resolve` in
`src/components/analysis.zig` build `Resolved` values themselves, with a plain `abs` path in them.
Open such a value with `parent` or `openFile`, never through `abs`.

### T5: Denial of service

Slow headers, large or slow bodies, many WebSocket messages and wide subscriptions can use up
connections, memory or time. One client with a login can do this too (A5).

Code: `serveWith` in `src/transport/listener.zig`, `src/transport/http.zig`, `src/transport/ws.zig`,
`src/server/outbox.zig` and `src/server/connections.zig`.

What protects phobos:

- Every buffer, queue and list has a limit, see [Limits](#limits). The memory of a request is freed
  when the request ends.
- Eight handlers are kept for an authorized emergency stop when all 128 connections are in use. They
  serve nothing else, answer 503 to other requests, and read for at most 2 s, plus 2 s for a body
  that arrives late. A new connection replaces the oldest of the eight.
- A client that takes no data for 5 s, or for which too much is waiting, is disconnected. Nothing
  waits for it while it holds Core.
- After 10 failed logins within 300 s for a user name or an IP address, further ones get 429
  (`TooManyAttempts`) with `Retry-After: 300`. The counters are in memory and hold at most 4096
  failures (`max_login_failures`, `login_failure_window_s`, `max_login_failure_entries`,
  `loginThrottled`). A successful login clears them, and expired ones are dropped as soon as they
  are seen (`dropFailureBucket`). With `[authorization] max_login_attempts`, that many failures in a
  row lock an address out until a restart. A 429 of the job queue has no `Retry-After`, because no
  honest time is known.
- An unknown user costs the same PBKDF2 calculation and gets the same error as a wrong password. A
  failed login answers 400, not 500 (`src/jsonrpc.zig`).
- An IP address that has reached this limit cannot create accounts either (`ipThrottled`), and only
  the privileged tier can create them.
- The file observer stops at its limits with an error instead of growing. A test covers a tree that
  is too wide (`ObserverWatchLimit`).

What remains:

- phobos has no limit on requests per address, apart from logins and new accounts.
- An operator who raises `http_header_timeout` toward 3600 s lets a slow client keep one of the 128
  connections that long. With the default it is 60 s. A client that sends its headers and then stops
  keeps a connection for at most one pause per read (`default_http_header_timeout`,
  `default_http_body_timeout`). Loopback, or a time limit in the proxy, avoids both.
- A restart clears the login counters, and at 4096 failures the oldest counter goes first, so an
  attacker with many addresses can push one out. The address comes from the transport
  (`_remote_ip`). A caller without one is not limited when it creates accounts. New accounts have no
  counter per name, and a user name of more than 298 bytes has none at a login either. The address
  is still counted.
- Archives, compaction and backups cost CPU time and disk access on a small machine.

### T6: Forged client address

A client can claim another address with `X-Real-Ip` or `X-Forwarded-For`.

Code: `resolveClientAddr` in `src/components/authorization.zig`, called in `src/transport/http.zig`.
`[server] use_xheaders` is true by default (`src/app.zig`).

What protects phobos: the claimed address is trusted only if the socket peer, that is the proxy, is
itself a trusted client. Otherwise the request gets no trust from its address. Both spellings of an
IPv4 address are the same address: `::ffff:a.b.c.d` is turned into its IPv4 form (`addrBytes`,
`Ip4Address.fromIp6`). The other spelling can neither escape a rule nor lose the trust in loopback
on a socket that serves both.

What remains: this is safe only while the real proxy is the trusted peer and clients cannot reach
the port directly. A listener beyond loopback with `use_xheaders=true` and a wide `trusted_clients`
list ends in T1. See also A2. With `use_xheaders=true`, the login counters (T5) take the claimed
address from every peer, trusted or not.

### T7: Requests from other websites

A website that the user visits can try to use phobos through the browser: by opening a WebSocket, by
sending a form, or by reading answers across origins.

Code: `changeAllowed`, `originAllowed`, `corsOriginAllowed`, `buildResponseHeaders` and `extractCreds` in
`src/transport/http.zig`. `extractCreds` also takes tokens from the URL (`?access_token=`,
`?token=`).

What protects phobos:

- A WebSocket opens only if its `Origin` is the host of the request, matches `cors_domains`, or,
  when `cors_domains` is set, is the address of a trusted client.
- POST, PUT, DELETE and PATCH with any other `Origin` get 403 before the login is checked. This
  matters because a browser can send a simple text/plain POST from a trusted address without asking
  first. The wildcard `cors_domains: *` passes this check only for a page on the host name of the
  request, whatever its port (`sameHostName`), such as Fluidd on port 80 of the printer. Over HTTPS
  the browser also says in `Sec-Fetch-Site` where the page comes from, which no page can forge:
  `same-origin` always passes, and `same-site` (another port or subdomain) passes with the wildcard.
  With the wildcard, so does a page whose name ends in `.lan`, `.local`, `.home`, `.home.arpa`,
  `.internal` or `.localdomain` (`onHomeNetwork`), because the public DNS has no such names.
  A reverse proxy that changes `Host` therefore does not block the web interface. The wildcard opens
  WebSockets for every site (`allow_wildcard=true`). Requests without an `Origin`, which do not come from
  browsers, and methods that only read are not affected.
- `Access-Control-Allow-Origin` is sent only to allowed origins. With the wildcard,
  `Access-Control-Allow-Credentials` is missing, so the browser blocks reads with credentials.
- An `Origin` with CR, LF or other control characters is never copied into an answer.
- `GET /server/redirect` is always refused, so there is no open redirect.
- JSON answers and errors carry `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY` and
  `Referrer-Policy: no-referrer`. They have no CSP and no HSTS on purpose. File downloads also carry
  `Content-Security-Policy: default-src 'none'; sandbox`, so an uploaded `.svg` or `.html` cannot
  run scripts on the origin of the API.
- The access log hides the values of `access_token` and `token` (see [Logging](#logging)).

What remains:

- `cors_domains: *` still lets every site read answers that need no credentials, and open a
  WebSocket. That WebSocket has access if the site has a token, or if the address of the browser is
  a trusted client. Do not combine the wildcard with tokens. Name the origins, and send tokens in
  headers.
- A website that points its own host name at the printer (DNS rebinding) has the host name of the
  request, so the check does not stop it. Before v0.14.8 it needed the port of phobos as well.
- With `cors_domains: *`, a page on another subdomain of the same domain (over HTTPS), or on another
  device of the home network with one of these names, can change things. `.lan` and `.home` are not
  formally reserved. If one ever becomes a public domain, remove it from `home_suffixes`.
- The check needs an `Origin`. GET requests across origins are limited only by CORS and the token.
- Tokens in URLs still reach the logs of proxies and browsers. `Referrer-Policy: no-referrer` covers
  only the `Referer` that a browser would send from a phobos answer.

### T8: Trust in the Klippy socket

Whoever holds the Unix socket of Klippy is Klippy for phobos.

Code: `src/components/klippy_connection.zig` (`klippy_uds_address`, `/tmp/klippy_uds` by default),
the `/klippysocket` relay in `src/transport/http.zig`, and the remote methods in `src/app.zig` and
`src/components/extensions.zig`.

What protects phobos:

- The permissions of the socket file are the boundary.
- `/klippysocket` needs a login when it opens (`authenticate(..., true)`). The main WebSocket may
  open without one and authenticate with `identify`.
- A connection identifies once (`src/transport/ws.zig`). A second attempt is refused before its
  credentials are read. The exception is a connection that lost its user through a logout. It may
  authenticate again, and its client data stay as they were.
- One connection registers at most one agent (`registerAgent` in `src/components/extensions.zig`). A
  web session therefore cannot take over the methods of an agent by identifying again, and an agent
  cannot drop its registration while its methods stay.
- There are at most 256 agents and 256 agent methods (`max_agent_methods`, `error.AgentCapacity`),
  and 16 requests run at a time per connection.
- A flood of status messages does not stop the reader, because each request to Klippy waits on its
  own. A Klippy socket that hangs stops the clients of the relay.
- A print state that phobos does not know becomes `JobEvent.other` and never `.standby`, which the
  history would record as a cancelled print. No `.started` is made up either
  (`src/components/job_state.zig`).
- Code outside Core reads the state of prints and heaters from a copy made under Core
  (`snapshotHeaterNames` in `src/components/paneldue.zig`, `JobStateCtx`). `getLoadedFilename`
  copies the file name under the lock of the job state.

What remains: any local process that can connect to the socket can fake status and G-code answers
for phobos and its clients. Keep the permissions of its directory tight, and never relay
`/klippysocket` without a login.

### T9: Outbound requests and their answers

A user could point phobos at an internal service, or a server could answer with harmful data.

Code: `src/components/announcements.zig`, `src/components/rss.zig`, `src/components/spoolman.zig`,
`src/components/webcam.zig` (`probeSnapshot`, `resolveUrl`), `src/components/wled.zig`,
`src/components/power.zig`, `src/components/update_net.zig`, `src/components/usb_ids.zig` and
`src/components/notifier.zig`.

Where requests may go:

- Addresses come from the configuration or from records that a logged-in user stored, never from an
  anonymous request.
- The Spoolman proxy stays on the configured server below `/v1/` and allows listed methods only. It
  refuses `..` (also percent-encoded), backslashes, fragments, a second query, control characters
  and spaces, and limits the depth of a body. It does not follow redirects
  (`.redirect_behavior = .unhandled`).
- Names of announcement feeds are checked before they become part of a URL or path
  (`validFeedName`): at most 128 bytes of valid UTF-8 without `/\?#%`, control characters (C1
  included) or marks that change the text direction. A logged-in user therefore cannot send the
  regular fetch to another path of the feed server. `feedUrl` percent-encodes other characters than
  ASCII, so the NFC and NFD spellings of one feed cannot diverge. In development mode, local files
  are read again only for subscribed feeds and only when their modification time is newer
  (`refreshLocalFeeds`, `hasFeed`), so names from a request cannot fill `local_mtimes`.

TLS and redirects:

- `src/util/tls.zig` verifies certificate and host name against the system's certificates. Only
  tests use `insecure`.
- Requests with headers of the caller or of a device, or with cache validators such as
  `If-None-Match`, fail on a redirect (`src/components/http_get.zig`, `src/components/usb_ids.zig`).
  The standard library of Zig 0.17.1 would send `extra_headers` on to another host, and it never
  sends `privileged_headers`. Requests without such headers follow at most 3 redirects.
- Updates, release data, the estimator and `usb.ids` refuse a redirect from https to http at every
  step, before the plain host is contacted (`InsecureRedirect`, `receiveHeadKeepingTls`). Archives
  have no signature, so the transport is the only proof of their origin.

Answers:

- Every answer has a limit on size and time. For Spoolman these are 4 MiB and 10 s. The WebSocket to
  Spoolman has the same 10 s for connecting (`WsClient.connectBounded` in
  `src/components/ws_client.zig`, `proxy_timeout`), so a server that accepts and then stays silent
  cannot hold up the worker.
- `usb.ids` may have 8 MiB, is parsed strictly and replaces the old file in one step. A wrong list
  changes only the names of USB devices.
- Feeds that declare ISO-8859-1 or windows-1252 are converted to UTF-8 (`transcodeDeclaredLatin1`,
  `cp1252High`). Other invalid text and undefined bytes reject the feed. The text is only displayed.
- Limits that GitHub reports are shown and never used for decisions.

Actions that must not happen twice:

- After a 4xx answer (`HttpStatusBeforeEffect`) or a refused connection, phobos knows that a device
  did nothing and may try again. After a 5xx answer or a timeout it does not know, so it never sends
  a POST again (`src/components/power.zig`, `src/components/wled.zig`). It repeats requests with a
  method such as GET or PUT, which may arrive twice (`genericRequestRetryable`).
- A usage report that Spoolman answers with 5xx counts as `uncertain` and is dropped, so filament is
  not counted twice.
- Filament use that was not reported yet is stored in the database (`spoolman.pending_reports`,
  namespace `moonraker`) once per `sync_rate` while Spoolman is away, and when the worker stops. It
  survives a restart and is part of backups. At the start it is checked. Damaged or infinite values,
  and more than 128 spools, are dropped with a warning. A report that was on its way during a
  restart is not stored, because its result is unknown.
- `toggle` with an `Idempotency-Key` switches once, see [Repeated requests](#repeated-requests).

What remains:

- A logged-in user who can change webcams, Spoolman or the database directly can point phobos at
  internal services (A3).
- Addresses with `http://` are the choice of the operator. Their credentials and data travel in
  plain text, and an attacker on the path can answer for the device or for Spoolman.

### T10: Secrets on disk and in memory

Whoever reads the database file has the API key, the seeds that sign JWTs, and password hashes to
guess offline.

Code: `src/store/sqlite_store.zig` (the default, `database/moonraker-sql.db`),
`src/store/file_store.zig` (one JSON file per namespace, at most 64 MiB each), and the namespace
`authorized_users`.

What protects phobos:

- Passwords are stored as PBKDF2 hashes with a salt. The API key and the Ed25519 `jwt_secret` seed
  of each user are stored as they are.
- The SQLite file and its WAL and SHM files get the mode `0600` when phobos opens them.
- Secrets in memory are overwritten when they are freed (`User.freeValues`, `AuthCtx.deinit`, with
  `secureZero`).
- MQTT secrets are read at the start only, from `moonraker.secrets` and `password_file`, up to 1 MiB
  (`src/components/mqtt_credentials.zig`).
- `server.config` shows `********` instead of a credential, in `orig` too (`isCredentialOption`,
  `redactedValue` in `src/server/methods.zig`). An option counts as a credential if a part of its
  name between `_` or `-` is `password`, `passwd`, `pwd`, `secret`, `token`, `key`, `apikey`,
  `authkey`, `privatekey`, `credential` or `credentials`. That covers names such as `api_key` and
  `password_file`.
  `secrets_path` counts too, and `username`, `address`, `port`, `plain` and `enable_api_key` never
  do. The comparison folds case as Python's `str.lower` does, for names of any length, so
  `api_<U+212A>ey` is hidden as well.
- In URLs, the user and password are hidden, and so are query values with such a name or with the
  name `auth`. A password with an unescaped `/`, `?` or `#` is hidden whole, unless it also has an
  `@` before that character or starts with a valid port number.
- `access.post_api_key` stores the new key before it uses it.

What remains:

- Nothing on the disk is encrypted. Protect the data directory and its backups like the secrets
  themselves (T13).
- `server.config` shows the value of a credential whose name has none of these parts. Give new
  options a name that is recognized.
- The sudo password is in the memory of the process (T3).

### T11: Harmful uploads

A G-code, 3MF or ZIP file, or the form that carries it, can be built to crash a parser, fill the
disk or smuggle in commands.

Code: `handleUploadStreaming` in `src/transport/http.zig`, also used for the OctoPrint route
`/api/files/...` (`src/components/octoprint_compat.zig`), and the parsers
`src/components/gcode_metadata.zig`, `src/components/gcode_3mf.zig` and
`src/components/file_manager.zig`.

What protects phobos:

- An upload is written to the disk while it arrives. It may have 2 GiB, 32 parts, 16 header lines
  per part and 64 KiB per field. An optional `checksum` field with the SHA-256 sum is checked before
  the file appears.
- Metadata comes from the first and the last 256 KiB of a file, and from up to 1 MiB at the start if
  a thumbnail needs it. Numbers that overflow become infinite and are dropped, or the token is
  skipped. Negative, infinite or otherwise damaged times and filament sums count as missing and are
  not stored.
- A broken ZIP archive answers 400 `Invalid archive`. Problems with an archive never answer a
  general 500 (`errorReply` in `src/jsonrpc.zig`).
- File names that are not UTF-8 are left out of listings. `deepCopy` in `src/json/value.zig`
  replaces invalid bytes with U+FFFD, so a name never becomes an array of bytes. `filename*`
  (RFC 5987) works for UTF-8 only. If it is malformed, the plain `filename` is used.
- The prompts for a 3MF file reach the printer as `RESPOND … MSG="action:prompt_*"` through
  `gcode/script`. In the file name and the detail text, control characters, invalid UTF-8 and `\`,
  `"`, `;`, `|`, `#` and `*` become spaces, and each has at most 180 bytes
  (`src/components/upload_prompt.zig`, wired in `src/app.zig` and
  `src/components/file_manager.zig`). A file name can neither end the quoted text nor start another
  line of G-code.
- An empty Jinja statement (`{%%}` or `{%   %}`) is a `ParseError`
  (`src/components/sensor_template.zig`).
- Files are written through `Resolved` (T4), and a file that is being printed is protected.

What remains: Klipper executes uploaded G-code by design. A logged-in user who starts a print runs
any G-code (A1). The login is the decision to trust an upload, so do not start prints from sources
beyond it. Memory errors in a parser belong to the security review and the fuzz tests.

### T12: Hardware and its inputs

Input from a serial port, the CAN bus, GPIO pins, sensors or MQTT topics can move or heat something
in the real world.

Code: `src/components/paneldue.zig` and `src/components/serial.zig`, `src/components/canbus.zig`,
`src/components/gpio_sysfs.zig`, `src/components/gpio_input.zig`, `src/components/power.zig`,
`src/components/button.zig`, `src/components/sensor.zig` and `src/components/mqtt.zig`.

What protects phobos:

- PanelDue macros in `confirmed_macros`, by default `RESTART` and `FIRMWARE_RESTART`, ask before
  they run.
- The Z value of `M290` from a PanelDue is read as a finite number and written again, so a line
  break in it cannot add a second line of G-code.
- CAN discovery only asks for nodes without an id. `/machine/peripherals/video` only reads
  (`VIDIOC_QUERYCAP`, `ENUM_FMT`, `ENUM_FRAMESIZES` in `src/components/video_modes.zig`), with at
  most 128 entries per loop. The device names come from `/sys/class/video4linux`, never from a
  request.
- GPIO pins come from the configuration.
- `locked_while_printing` holds wherever a device can be switched. `setState` refuses to switch such
  a device during a print. Only trusted code inside phobos passes `force=true` (`setStateForced`,
  `checkPrintingLock`). A file that is being printed is protected from both ways to delete a
  directory, also with `force` (`handleDeleteDirectory`).
- Times and colors have to be finite: `off_when_shutdown_delay` (0 or more), `restart_delay` and
  `timer` (more than 0) of power devices, `timeout` and the colors of WLED strips, also in
  `set_wled` and `addStrip`. phobos refuses them before it changes or sends anything. A color that
  is still not finite inside phobos is sent as 0 (`updateColorData`).
- MQTT packets end at 8 MiB, and at most 32 messages wait for an acknowledgement
  ([MQTT.md](MQTT.md)).
- API requests over MQTT carry no credentials (`mqttApiDispatch` in `src/app.zig`, `apiResponse` in
  `src/components/mqtt.zig`, both with `need_auth=true`). Only methods that need no login run. All
  others answer `Unauthorized`, also when the message names a user in `_current_user`. A repeated
  `mqtt_timestamp` is refused, and the field is removed before the method sees it.

What remains: the harm is physical, because power devices and G-code move and heat things. Whoever
reaches the serial port, or an MQTT topic that phobos trusts, can send false input (A4).

### T13: Database backup and restore

A backup copies every secret of T10. A restore can replace all of them, `authorized_users` included.

Code: `POST` and `DELETE /server/database/backup`, `POST /server/database/restore` and
`POST /server/database/compact` in `src/components/database.zig` (`handlePostBackup`,
`handleDeleteBackup`, `handleRestore`, `handleCompact`), and `backupDatabase` and `restoreDatabase`
in `src/store/sqlite_store.zig` and `src/store/file_store.zig`.
[BACKUP_RESTORE.md](BACKUP_RESTORE.md) describes how to use them.

For all four calls:

- They need the privileged tier. Creating a backup does too, because a new copy of all secrets is as
  good as reading `authorized_users`. The check comes before anything is written or deleted.
- Only one of them runs at a time. A second one gets `Conflict` (`lockMaintenance`).
- Backup, restore and compaction are refused during a print (`printingRefusal`).
- If phobos cannot read the size of the database before a compaction, the call fails. It does not
  report a size of 0 (`src/store/sqlite_store.zig`).

Creating and deleting:

- Backups are in `<data_path>/backup/database/` (`backupDir`). A name may not contain a slash, a
  backslash or NUL, be `.` or `..`, or end in `.tmp` (`backupFilenameValid`). A name that exists is
  refused (`backupExists`).
- A backup gets the mode `0600` whatever the umask is. It is written to a temporary file, synced to
  the disk with its directory, and then takes its name in one step. SQLite checks the copy before
  that.
- The 10 newest backups are kept (`max_backups=10`, `pruneBackupsRetain`). The one that was just
  written always stays, also when the times are equal, and so does the source of a restore. The
  answer names the deleted ones in `pruned_backups` and a failure in `prune_failed`, and the log has
  both. Temporary files that a crash left behind are removed after one hour.
- If the directory cannot be synced after a deletion, the call answers `BackendError`, because a
  power failure could bring the file back.

Restoring:

- A missing source is refused first. Then phobos writes a copy of the current database
  (`snapshotBeforeRestore`, with nanoseconds in its name) and stops if that fails. A bad restore can
  therefore be undone.
- SQLite has to pass `PRAGMA integrity_check` and `PRAGMA foreign_key_check` (`verifyIntegrity`).
  The second one finds records without their parent, from a database that ran with
  `foreign_keys=OFF`.
- The restore runs in one transaction. From `namespace_store` it takes only the rows that satisfy
  the live rules, and it logs how many empty ones it left out. The tables `job_history`,
  `job_totals` and `authorized_users` that Moonraker left are copied by column name, never by
  position (`copyTableByName`). Columns that only the backup has are dropped, and columns that only
  the live table has get their default. The restore is refused and changes nothing if a column is
  missing that phobos reads, or that is `NOT NULL` without a default (`backupHasColumns`).
- The file backend checks the marker at the start of the archive, the name of each namespace
  (`fileName`) and that each value is a JSON object, before it changes anything. An archive may have
  `max_file*64` bytes (`max_file` is 64 MiB).

Rules of the database:

- Every connection turns `PRAGMA foreign_keys=ON`. A new `namespace_store` has a `CHECK(length>0)`
  on namespace, key and value. An older table with exactly these three columns is rebuilt with the
  checks, and the log says how many rows were dropped. A table with more columns stays as it is and
  is refused at a restore.
- An empty namespace is refused by the API and by both backends. The file backend also refuses `/`,
  `\` and NUL in names, and refuses to save more than `max_file`, because it could not load that
  again.
- A user name may not contain a dot, because dots separate nested keys in the database
  (`src/components/authorization.zig`).
- SQL parameters are bound and never pasted into the text of a statement. A restore binds its path
  as `?1` too.
- phobos does not start with `[database] path: :memory:` (`error.InvalidDatabasePath` in
  `src/main.zig`), because every account and record would be lost at a restart. Only tests and
  `--dump-api` use a database in memory.

What remains:

- Backups are neither encrypted nor signed. Whoever has the API key or a trusted address can create
  one, download it, and restore a prepared file over all accounts. A normal login can do none of
  this. Backups on the disk stay readable copies of old secrets.
- All backups are on the same disk, and only the 10 newest are kept. The deletion of older ones can
  remove the last good one.
- `examples/backup-offdevice.sh` copies backups to another machine. It uploads under the name
  `.incomplete` and renames the file. Then it fetches the copy back and checks it with
  `scripts/verify-backup-restore.sh`, which refuses the same tables that phobos would refuse. With
  `PHOBOS_NO_PULLBACK=1` it compares SHA-256 sums on the other machine and checks the local file
  instead. With `PHOBOS_DATADIR` it also packs `config/`, `gcodes/`, `.moonraker.uuid`,
  `moonraker.asvc` and the MQTT secrets into a file with the mode `0600`. The live `database/`,
  `backup/` and captured frames stay out. This file holds secrets in plain text as well, and its
  permissions on the other machine depend on the way it is copied and on the umask there.

### T14: Debug database calls

The debug calls skip the rules that hide namespaces from the normal database calls.

Code: `/debug/database/list`, `/debug/database/item` and `/debug/database/table` in
`src/components/database.zig`, and `/debug/notifiers/test` in `src/components/notifier.zig`.

What protects phobos:

- The calls need a login, answer `error.Forbidden` while `[database] enable_database_debug` is off,
  which is the default (set in `App.setParsedConfig`), and need the privileged tier when it is on.
  All five handlers check this (`requireDebugAccess`).
- `authorized_users` is refused on every route, debug or not (`isCredentialNamespace`).
  `handleTableDebug` refuses it as the name of a table too, and leaves its rows out of
  `namespace_store`.
- The normal calls refuse the forbidden namespaces (`database`, `authorized_users`) and writes to
  the protected one (`moonraker`), see `default_forbidden_namespaces` and
  `default_protected_namespaces`.
- `/debug/notifiers/test` only reports that Apprise is not available.

What remains: with the option on, the privileged tier can read and change namespaces that are
otherwise hidden, but no credentials of users.

## Shared controls

Several threats rely on the controls in this part.

### Limits

| What | Limit | Where |
|---|---|---|
| Connections | 128, plus 8 for an emergency stop | `max_concurrent_conns`, `reserved_conns` in `src/transport/listener.zig` |
| WebSockets, with the clients of the local socket | 50, `[server] max_websocket_connections` | `src/transport/http.zig` |
| Time for the headers of a request | 60 s, `[server] http_header_timeout`, 1 to 3600 s | `default_http_header_timeout` in `src/transport/http.zig` |
| Pause while a body arrives | 60 s per read, `[server] http_body_timeout`, 1 to 3600 s | `default_http_body_timeout` in `src/transport/http.zig` |
| Client that stops reading an answer | dropped after 60 s without an acknowledgement (`TCP_USER_TIMEOUT`) | `setTcpOptions` in `src/transport/listener.zig` |
| Body of a request | 1 MiB | `max_request_body` in `src/transport/http.zig` |
| Upload | 2 GiB, 32 parts, 16 header lines per part, 64 KiB per field | `handleUploadStreaming` in `src/transport/http.zig` |
| Depth of JSON | 100 levels, `jv.max_value_depth` | `src/json/value.zig` |
| WebSocket message | 10 MiB, refused before memory is reserved | `src/util/ws_message.zig` |
| Requests of one WebSocket | 16 at a time, 1 MiB waiting | `src/transport/ws.zig` |
| Requests of all WebSockets | 64 at a time beyond the first of each; 2 MiB beyond one running and one waiting for each, then error 429 | `src/transport/ws.zig`, `src/server/connections.zig` |
| Messages a client has not read | 512 KiB per connection, 2 MiB for all beyond 32 KiB each, 5 s without progress | `src/server/outbox.zig` |
| Subscriptions of a connection | 1024 objects or fields | `src/server/connections.zig` |
| Failed logins | 10 in 300 s per name and per address, 4096 kept | `src/components/authorization.zig` |
| Accounts | 256, more are refused with `error.ServiceUnavailable` | `max_users` in `src/components/authorization.zig` |
| Services of the host | 512 | `max_registered_services` in `src/components/machine.zig` |
| Power devices | 256 | `max_devices` in `src/components/power.zig` |
| WLED strips | 128 | `max_strips` in `src/components/wled.zig` |
| Sensors | 256, each with 64 parameters and 1,000,000 stored values | `max_sensors`, `max_parameters=64`, `max_store_size=1_000_000` in `src/components/sensor.zig` |
| Agents and their methods | 256 each | `src/components/extensions.zig`, `max_agent_methods` in `src/components/klippy_connection.zig` |
| Announcements | 1024, dismissed and oldest ones go first | `src/components/announcements.zig` |
| Watched directories | 512, with 128 waiting events and 128 KiB of paths | `src/components/file_observer.zig` |
| Delay between queued jobs | 0 to 1 day | `src/components/job_queue.zig` |

At these limits a new service, device, strip or sensor is refused with `ServiceUnavailable`.
Replacing an existing one still works. Stored accounts beyond the limit are skipped at the start
with one warning, and the API user is always loaded. Removing an agent method frees its place. A
sensor with a larger history in the configuration is skipped (`src/app.zig`).

### Repeated requests

A client that gets no answer may send a request again. The header `Idempotency-Key` keeps the action
from happening twice. The transport passes the key on as `_idempotency_key` and removes a value that
the client put there itself (`requestParams` in `src/jsonrpc.zig`). phobos remembers the last 128
keys per kind of action, in memory. An older key acts like a new one. Only actions that succeeded
are remembered. Without a key, everything behaves as in Moonraker.

| Request | Answer to a repeated key | Where |
|---|---|---|
| `access.post_api_key` | the key that the first request made; only the last change is remembered, not 128 | `src/components/authorization.zig` |
| Create an account | tokens for the account, after the password is checked again; without the key or after 128 others, `UserExists` | `user_create_replays` in `src/components/authorization.zig` |
| Start, stop or restart a service | success, and `systemctl` does not run again | `src/components/machine.zig` |
| `server.mqtt.publish` | success without a second message | `max_publish_replays` in `src/components/mqtt.zig` |
| `toggle` of a power device | the recorded result; the device stays reserved from the check to the record | `ToggleLedger`, `processDeviceKeyed` in `src/components/power.zig` |
| `toggle` of a WLED strip | the state of the strip; the key is recorded before the message is sent, and once per strip | `processKeyed` in `src/components/wled.zig` |
| `POST /server/files/directory` | success instead of `PathAlreadyExists`, without another `create_dir` notification | `handlePostDirectory` in `src/components/file_manager.zig` |
| `POST /server/files/move` and copies | success without doing it again | `move_replays`, `copy_replays` in `src/components/file_manager.zig` |
| `server.job_queue.post_job` | no second entry in the queue; the key is combined with each file, unless the body has `job_ids` | `src/components/job_queue.zig` |

Keys count only together with their target, such as the device, the strip, or root and path. A
`toggle` that failed is forgotten. While one is still running, its repetition waits for a power
device, and gets the current state of a WLED strip at once. `on` and `off` need no record. The files
part uses `src/util/replay_ledger.zig`.

### Requests and answers

These rules are in `src/transport/http.zig`.

- A request is checked before it is routed. If `Content-Length` appears twice or contradicts itself,
  comes together with `Transfer-Encoding`, or a header line is malformed, phobos answers 400 and
  closes the connection (`headUnambiguous`, `refuseHead`). A proxy and phobos can then not disagree
  about where a request ends.
- A known path with the wrong verb answers 405 with an `Allow` header that names the verbs in use
  and OPTIONS (RFC 9110 §15.5.6). An unknown path answers 404 (`noRouteResponse`,
  `allowedMethodsForPath`). Such a request reaches no handler. HEAD works for file downloads only.
- A body that is not a JSON object answers 400 `Invalid params`: malformed JSON, an array, a single
  value, or a word without `=`. phobos does not fall back to the parameters in the URL. Form bodies
  with `key=value` pairs work.
- `Access-Control-Allow-Methods` names `GET, POST, DELETE, OPTIONS`, the verbs that have routes.
- Downloads understand one `Range: bytes=` range (`ByteRange.parse`, `parseDecimalSaturating`,
  `downloadRange`, used by `sendFileStreaming`). A valid one answers 206 with `Content-Range`, one
  outside the file 416. Several ranges, other units and malformed values are ignored, and the whole
  file follows with 200 (RFC 9110 §14.2). A number above `u64::max` counts as `u64::max`: a start
  beyond the file answers 416, and an end is cut to the file. Tests with random input check
  `start<=end<size`. If reading or seeking fails, the connection closes, and the log has the path
  and the name of the error.
- Errors of an upload have fixed texts (`Invalid upload path`, `Write error`, or a 409). The name of
  the error in Zig appears only in the log.
- Known errors have a status of their own (`src/jsonrpc.zig`): `NotAnObject` and
  `InvalidServiceName` 400, `GitDirectory` 409, and also 409 while the history is busy
  (`src/components/history.zig`). `CommandFailed`, `ShellFailed`, a broken release archive,
  `StreamTooLong` and a lost connection are 502. `EntropyUnavailable` is 503. Faults of other
  services are therefore logged as such, and faults of a client do not look like faults of the
  server.

### Wrong configuration

phobos refuses a wrong option and never replaces it with its default, so a restriction cannot get
lost unnoticed (`src/app.zig`).

- These stop the start: a wrong value in `[authorization]` (such as `trusted_clients`, `sources`,
  `force_logins` or `login_timeout`) or `[server]` (such as `http_header_timeout`,
  `http_body_timeout` and `max_websocket_connections`), sizes of `[data_store]` out of range, an
  unknown `[machine] provider` (`parseProvider`), a `script_timeout` that is not finite, a
  `job_transition_delay` of `[job_queue]` that is negative or not finite, and an unknown
  `file_system_observer` of `[file_manager]` (`error.InvalidValue`).
- A wrong option of an optional component turns the whole component off: `analysis`,
  `feather_updates`, `mqtt`, `octoprint_compat`, `paneldue`, `spoolman`, `td1`, `timelapse`,
  `update_manager`, and `power` if its `type` is unknown. The component gets no worker. Its
  endpoints still ask for a login and then answer 404 (`App.disable`). `server.info` lists it in
  `failed_components`.
- A wrong option in `[update_manager]` leaves no update source at all, not even the built-in ones. A
  wrong `[update_manager <name>]` section (an unknown `type` or `channel`, or a malformed
  `pinned_commit`) removes the source of that name, also a built-in one
  (`src/components/update_source.zig`). No update then runs without the version that the operator
  wanted to pin.
- A wrong `[power]`, `[button]`, `[sensor]`, `[wled]`, `[notifier]`, `[webcam]` or `[history_field]`
  section is skipped.

`server.info` has one warning for each case with the section, the option and the reason, and never
the value. In this way `update_key`, `locked_while_printing`, `restrict_action_processing`,
`enable_tls` and `enable_moonraker_api` are never lost while their component runs.

### Text and numbers

- Names of options are compared as Python's `str.lower` does, for all of Unicode. Names of sections
  keep their case (`src/config/confighelper.zig`, `src/util/unicode_case.zig`).
- Words with a meaning are compared in the same way (`eqlFoldToken`, `lower`): the `source` of a
  login and `authorization.sources`, power actions and device groups, WLED actions, settings of
  timelapse, and the `type` in `identify`. A Kelvin sign (U+212A) or a dotted I therefore cannot
  make one part of phobos read a word that another part does not. User names are never shortened, so
  two long names do not share a login counter.
- Numbers in the configuration follow Python (`validSeparators`, `getInt`, `getFloat`,
  `buildServerConfig` in `src/server/methods.zig`). Underscores are allowed only between digits, and
  hexadecimal floats are refused, so `1__0` and `0x1p3` cannot become other numbers. Digits of other
  scripts (Unicode Nd) count and are turned into ASCII first (`asciiDigits`, `decimalDigit`), also
  in a JSON-RPC `timeout` (`src/json/params.zig`). The buffers have 256 and 512 bytes. Longer text
  fails and is not cut off.
- Limits in time for the history (`since`, `until`) have to be finite, else the answer is
  `InvalidParams`. They never mean "all history" (`src/components/history.zig`).
- CPU percentages round half to even, as in Python (`rounding.roundHalfEven` in
  `src/components/machine.zig`). They are only displayed.
- Stored temperatures never become infinite or NaN (`round2` in `src/components/data_store.zig`),
  and used memory never falls below 0 (`parseSystemMemory` in `src/components/machine.zig`).
- Text from programs and feeds is cleaned as Unicode. `safeOutput` of timelapse blanks control
  characters and replaces only invalid bytes. `progressText` of the Forge-X updates writes `?` for
  each. Numeric entities that XML does not allow, such as `&#0;` and `&#xD800;`, stay as they are
  (`decodeEntity` in `src/components/rss.zig`). `outputName` of timelapse turns every character
  outside `[A-Za-z0-9_-]` into `_`.
- The order of service states, sensors and WLED strips does not depend on the order in a hash table,
  so a replay gives the same result (`replaceMeasurements` in `src/components/sensor.zig`).

### Logging

phobos logs to standard error, and with systemd to the journal. The log is for operation. There is
no lasting record of security events.

- A handler that fails with a 5xx status is logged with transport, method and error (`logFault` in
  `src/jsonrpc.zig` and `src/transport/http.zig`). 4xx errors are not logged.
- A failed login is logged with user name and address, never with a secret (`recordLoginFailure`).
- Malformed JSON-RPC messages are logged with transport, connection and id, never with their
  content. Failures while reading, answering or upgrading a request are logged with the address and
  the name of the error. A WebSocket that opens without a problem has no line.
- Slow REST requests are logged with their time (`took X ms`). Failures of git, Spoolman, WLED,
  announcements, MQTT and the deletion of old backups are logged too.
- Control characters are escaped in every message (`writeEscaped` in `src/main.zig`), so foreign
  text cannot forge a line. The access log does the same for target, user and address and hides the
  values of `access_token` and `token` (`writeLogSafe`, `writeLogTarget` in
  `src/transport/http.zig`). A new name for a credential, or another log, is not covered by that.
- Changes of users and failed authorizations reach connected clients as Moonraker's
  `authorization:*` notifications. Nobody else sees them.

### Tests with random input

Every parser of foreign input has a fuzz test. Two build their input from valid messages, so that
they get further than random bytes do:

- `fuzz_ws_bound` in `src/transport/ws.zig` sends well-formed `identify` and `websocket.id` requests
  with random values. It checks that phobos stores the values unchanged or not at all, and that the
  answer is valid JSON with a `result` or an `error`.
- `fuzz parse: structure-aware…` in `src/components/rss.zig` changes and cuts a valid feed. It
  checks that the text is UTF-8, that the `guid` survives and that dates are finite.

These tests change nothing in the running program.

## Build and release

- phobos is one static musl program with the vendored SQLite in it (`vendor/sqlite/sqlite3.c`,
  `src/store/sqlite_c.zig`, `build.zig`). `tools/release/prepare.py` checks the SHA-256 sum of
  `sqlite3.c` and writes the sum and the version into `buildinfo` and the SBOM.
- Every program that ships is position independent (`exe.pie=true`), and `scripts/build-release.sh`
  requires the type DYN. Full RELRO is set in `build.zig` (`link_z_relro=true`,
  `link_z_lazy=false`). `scripts/check.sh` requires at least 3 such places, and the release check
  looks for `GNU_RELRO` and `BIND_NOW` in the result.
- Builds can be repeated: `--seed=0`, `SOURCE_DATE_EPOCH=0`, `LC_ALL=C`, `TZ=UTC` and a cache inside
  the checkout (`XDG_CACHE_HOME=.scratch/zig-global-cache`). `check_pinned_zig` stops before the
  build if the compiler is not the pinned one (`scripts/test.sh`, `scripts/build-release.sh`,
  `tools/coverage.sh`, `tools/perf_harness/common.sh`, `scripts/check.sh`).
- The tools for the build are pinned and checked with SHA-256 before they are unpacked.
  `scripts/setup-ci-uv.sh` fetches uv 0.14.0 into `.scratch/toolchains/` with curl over HTTPS only
  (`--proto '=https' --proto-redir '=https' --tlsv1.3`, with time limits) and then compares
  `uv --version`. `scripts/check.sh` uses this copy if the installed uv has another version, and
  stops if uv is missing. `scripts/setup-ci-zig.sh` and `scripts/install-vegeta.sh` work in the same
  way, and so does `.github/actions/setup/action.yml` in CI. These scripts,
  `scripts/measure-memory.sh` and `scripts/verify-backup-restore.sh` have `-h|--help` and refuse
  unknown arguments.
- `tools/perf_harness/plot_perf.py` takes matplotlib from the locked Python environment and never
  fetches an unverified copy.
- Every file of a release has a GitHub SLSA provenance before the draft is published: `phobos-*`,
  `SHA256SUMS`, `sbom.cdx.json`, `profiles.tsv`, `buildinfo.txt` and `release-notes.md`
  (`.github/workflows/ci.yml`, the publishing part of [CI.md](CI.md)). The test
  `test_workflow_actions_are_sha_pinned_and_release_assets_attested` in
  `tools/release/tests/test_prepare.py` fails if an action of a third party is not pinned to a full
  commit SHA (40 hexadecimal digits), or if a file for `gh release create` is missing from the list.
- A test run that executed nothing fails. The programs of each CI lane, the policy test in
  `build.zig` and `scripts/test.sh` in strict mode must each report at least 1 test and the number
  of skipped ones. The step that lists the tests refuses an empty or unreadable log.
- `SHA256SUMS` is checked in CI. phobos itself checks no signature when it updates (T3).
- [BUILDS.md](BUILDS.md) describes the programs. The scripts under `scripts/` and
  `.github/workflows/` matter while building and never while phobos runs.

## Abuse cases

These scenarios follow from the code. None of them was demonstrated. Except in A6, the attacker has
passed the login or is trusted because of an address, a socket or a topic.

### A1: Full control of the machine

Every authenticated caller can run G-code, upload files, switch power devices, control the services
on the list and run `refresh`, `upgrade`, `recover` and `rollback` of the update manager. It makes
no difference whether the caller used a password, the API key, a oneshot token or a trusted address.
There is no role that can only read. The privileged tier covers only the calls in
[Who may do what](#who-may-do-what).

A `toggle` without an `Idempotency-Key` switches on every call, so a repeated request switches the
device back.

The reason in the code: a route has one flag, `auth_required` (`src/server/registry.zig`), and these
handlers check no role. `isPrivilegedUser` is the only exception.

### A2: Posing as a trusted client

If `trusted_clients` holds a subnet, as many Moonraker configurations do, every host in it is
`_TRUSTED_USER_` with full control. With `use_xheaders=true`, so is anyone who gets the trusted
proxy to forward their headers. The reason is the branch of `authenticateRequest` that trusts
addresses.

### A3: Requests to internal services

A caller who can change webcams or the Spoolman settings, or write records in the database, can make
phobos fetch internal addresses: through the webcam test (`src/components/webcam.zig`), the Spoolman
proxy and status (`src/components/spoolman.zig`), and WLED strips and power devices with an HTTP
interface. Timing and content of the answers tell the caller something about these services. The
Spoolman proxy is bound to `/v1/` on the configured host, which limits the problem and does not
remove it.

### A4: False data from the host or the broker

A process can inject printer states, sensor readings or calls to extension agents if it can write to
the socket of Klippy or of phobos, to the serial port of the PanelDue, or to an MQTT topic for
sensors or API requests. Agents register methods that `server.extensions.request` calls, and Klippy
may call them too (`src/components/extensions.zig`). The reason is that phobos trusts these inputs,
see [Trust boundaries](#trust-boundaries).

### A5: One client uses up the machine

A client with a login can slow down phobos and wear the flash or eMMC memory: with slow headers (60
s, or up to 3600 s if the operator raised the limit, on 128 connections), with uploads of 2 GiB,
with repeated scans for metadata or archives, or with subscriptions to many objects of Klippy.
Whoever writes the configuration can reserve large histories for sensors at the start (64 parameters
with up to 1,000,000 values each). The [limits](#limits) are as generous as Moonraker's, and there
is none per client.

### A6: Guessing passwords

This one needs no login. `access.login` answers 429 after 10 failures within 300 s for a user name
or an address. The limit is checked before the password. Each guess costs 100k rounds of PBKDF2, and
an unknown user cannot be told apart from a wrong password by time or by error. These problems
remain and belong to the security review:

- On a listener that can be reached, about 10 guesses per user name every 5 minutes stay possible
  without end. An attacker can also change the user name and is then limited only by the address.
- An attacker can keep a user locked out, but only by spending 10 attempts every 5 minutes. The
  lockout ends with the window.
- The table drops its oldest counters at 4096 failures, so many failures can push out the counter of
  a victim.
- New accounts are limited per address only, not per name, and a caller without `_remote_ip` is not
  limited there.

The code is the login handler in `src/components/authorization.zig`.

### A7: Stealing or replacing secrets through a backup

Whoever has the API key or a trusted address can create a backup with
`POST /server/database/backup`, read it as plain text from `<data_path>/backup/database/`, guess the
passwords offline and forge JWTs. The same caller can restore a prepared file and replace
`authorized_users` and the API key. A stolen JWT of a normal user is not enough for any of this. It
is also not enough to create or delete an account, or to read or change the API key
(`handleUserPost`, `handleUserDelete`, `handleGetApiKey` and `handlePostApiKey`).

The debug calls give no way around that, because they refuse `authorized_users` on every route
(T14). Backups that already exist stay plain copies of the secrets. Apart from secrecy, the limit of
10 backups on the same disk can remove the last good one (T13).

### A8: API calls through the MQTT broker

This case is closed. Whoever can publish on the topic for API requests has no credentials, and
`need_auth=true` keeps methods that need a login away from them (`mqttApiDispatch` in `src/app.zig`,
`apiResponse` in `src/components/mqtt.zig`). Without that value the default deny of
`src/jsonrpc.zig` would refuse them too. The case stays on this list because a new transport can
make the same mistake: it may set `trusted` or `user` wrongly, or forget `need_auth`.

### A9: Print time analysis uses up the machine

If the estimator is enabled, requests and the configured processing after an upload or a rescan use
CPU time and disk space. The runs wait for each other and have a time limit. There is no limit per
client.

### Difference from Moonraker: `/klippysocket` after logout

Moonraker authenticates a `/klippysocket` connection only when it opens. After the user logs out or
is deleted, the token is refused, but the open connection still passes requests to Klippy until the
client, Klippy or Moonraker closes it. It takes a valid login to open one. phobos ends these
connections since v0.12.0.

In `moonraker/components/websockets.py`, `_process_logout` goes through `clients`, and the relays
are in `bridge_connections`. Checked in Moonraker `50a2441acf64` and in the pinned `73e8d797660c`.
On Moonraker, restart the service after deleting a user or after a logout that must end access.

## Rules for new code

phobos already guards against the following mistakes, and new code is likely to repeat them. Check
each new component against this list.

Permissions:

- Leave `auth_required` at its default, true. A transport has to pass `need_auth`, and may set
  `trusted` or use `INTERNAL` only as described in [Who may do what](#who-may-do-what). Take the
  address of a client from forwarded headers only through `resolveClientAddr`.
- A new handler for administration calls `isPrivilegedUser`, and its method is in `takesIdentity`.
  The same holds for a call that copies secrets, like a backup, and for one that uses a stored
  secret, like `check_access`. Neither of them is a call that only reads.
- `jwtUser(..., check_exp=false)` accepts expired tokens. Do not add a caller.
- The kind of an identified connection never changes, and one connection registers one agent. Keep
  both in every new way to identify or to register agents.
- A debug handler does not skip the check of the namespace without a recorded reason.

Input:

- Open paths through `Resolved`, so `..` and symbolic links cannot lead out of a root.
- Give every body, subscription and buffer a limit. A list that lives as long as the process needs
  one when an entry is created and when entries are loaded, and a throttle alone is not enough.
- Names of services and updates that reach a command have to be on a list. FFmpeg filters are on a
  list of allowed ones, because a list of forbidden ones misses a filter with a new name.
- Read a value from hardware as a number and write that number into the G-code. Never copy the text.
- Check numbers for deadlines, timers and stored values with `isFinite`. A parser of foreign numbers
  does not use `catch unreachable`, because an overflow would stop phobos.
- An empty keyword in a template is an error.
- A configuration value that decides about access, such as a provider, a key, a type of source or a
  limit, is refused when it is wrong. Do not replace it with a default or the nearest valid value.

Data and secrets:

- Do not keep secrets in the memory of a request or in lists that outlive it. `AGENTS.md` has the
  rules for memory.
- Files with secrets outside the database, such as backups, need the same protection as the
  database.
- Send headers with credentials only on requests that refuse redirects. A new transport or log hides
  `access_token` and `token` and escapes control characters, as the access log does.
- A rule for stored data holds in both backends, SQLite and files.
- Read file names from git with `git status --porcelain -z`. Without `-z`, git puts names with other
  characters than ASCII in quotes, and the check for changed sources
  (`src/components/update_manager.zig`) would miss them. The plain `--porcelain` is used only where
  phobos asks whether there is any output.

Repeated actions:

- After a 5xx answer or a timeout, phobos never sends a POST to a device or a report to Spoolman
  again. A 4xx answer proves that nothing happened, so that request may be repeated.
- An action that depends on the current state, such as `toggle`, takes the `Idempotency-Key` from
  the transport, which removes a `_idempotency_key` that the client sent. Record the key together
  with its target, and only after success. `on` and `off` need no record.
- A report that was sent and not yet answered is never stored for later. After a restart it could
  count twice.
- A deletion that removes a restore point is reported to the caller.

## Reporting and response

[SECURITY.md](../SECURITY.md) says how to report a vulnerability: in private, to the address given
there, with the commit or release, the configuration and the steps, without real credentials, and
without publishing a problem that is not fixed. Defects in dependencies go to their maintainers. The
page also names the supported version and the limits of a deployment: a listener without TLS, a
database and backups without encryption, and login counters that a restart clears.

A report arrives by private email, then the fix is made, then a release follows
(`scripts/build-release.sh`, notes in `docs/releases/`). Only the current release gets security
fixes. The repository documents no response time, no scale for severity and no process for CVEs. Add
them here only when they exist.

phobos keeps no lasting record of security events, see [Logging](#logging). `server.logs.rollover`
answers "File Logging Disabled" for phobos's own log (`src/components/server_misc.zig`).

## Maintenance

At each review:

1. Change the date at "Last reviewed".
2. Search for ways in and out again:
   `rg "Listener.bind|registerEndpoint|connect\(|fetch|std.http.Client" src`.
3. Move a threat that is fixed to a note with the date it was closed, or delete it with the date.
4. Keep the file next to each claim. A claim without a path is a guess.

Keep the part before the threats readable in ten minutes. Details belong in the security and authorization reviews,
which the threats and abuse cases above direct.

# Security

Report vulnerabilities privately to **maci.stgn@gmail.com**. Include the commit
or release, configuration, reproduction steps, and expected security impact.
Do not include real credentials or disclose an unpatched vulnerability publicly.

Reports should cover Phobos code. Report dependency defects to their maintainers.

## Supported versions

Only the current release in `build.zig.zon` (`version`) receives security
fixes; older releases in `docs/releases/` are not patched unless a later
release note says so. Upgrade to the current release to get a fix.

## Deployment note (verified against code)

The daemon listener (`[server] host`/`port`, default `127.0.0.1:7125`) is
plaintext HTTP — there is no in-process TLS listener. Keep it on loopback or
a trusted network, or front it with a TLS-terminating proxy. The datastore
(`<data_path>/database/`, SQLite by default) holds password hashes, the API
key, and JWT signing secrets without at-rest encryption (the live SQLite
file and WAL sidecars are restricted to owner-only `0600` at open, but that
is a permission, not encryption); database backups
under `<data_path>/backup/database/` are likewise plaintext, unsigned copies
of the same secrets (published `0600`, no encryption or signature). Protect
the datastore, that backup directory, and any copies accordingly. Failed
logins are throttled (10 per username/IP per 300 s, then HTTP 429) but the
throttle is in-memory only (expired failure buckets are dropped; a restart
clears it). Unauthenticated network RPC callers are
default-denied for auth-required methods even if a future transport omits
its auth flag (`src/jsonrpc.zig` dispatcher); only in-process callers are
implicitly trusted. Slow HTTP headers are bounded by a 60 s default
deadline (`[server] http_header_timeout`, 1–3600 s), and stalled request
bodies by a 60 s per-read idle deadline (`[server] http_body_timeout`,
1–3600 s). Account creation is per-IP throttled, and setting the host sudo
password (`machine.sudo.password`) and spending it
(`machine.sudo.info?check_access=true`, `sudo -S -l`) require a
privileged principal (API key or trusted-IP identity), not a regular
password JWT; the plain info read stays open to any authenticated user.
Database backup creation, deletion, restore and compaction likewise
require a privileged principal
(`src/components/database.zig` `requirePrivilegedForDestructive`,
`src/components/machine.zig` `handleSudoPassword`).
The `debug.database.*` routes likewise require a privileged principal even
when `[database] enable_database_debug` is enabled
(`src/components/database.zig` `requirePrivilegedForDebug`).
`server.config` redacts credential-named option values before
returning them. See `docs/THREAT_MODEL.md`.

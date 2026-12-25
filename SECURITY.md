# Security

Report vulnerabilities privately to **maci.stgn@gmail.com** with commit/release, config, reproduction steps, and security impact. Do not include real credentials or disclose unpatched issues publicly. Cover Phobos code only; report dependency defects upstream.

## Supported versions

Only the current `build.zig.zon` `version` receives security fixes; older releases in `docs/releases/` are unpatched unless later notes state otherwise.

## Deployment note (verified against code)

- **Listener**: `[server] host`/`port` (default `127.0.0.1:7125`) is plaintext HTTP (no in-process TLS). Keep on loopback/trusted network or behind a TLS-terminating proxy.
- **Secrets at rest**: `<data_path>/database/` (SQLite by default) stores password hashes, API key, and JWT secrets unencrypted (live SQLite file + WAL sidecars are `0600` at open—permission, not encryption). `<data_path>/backup/database/` holds plaintext, unsigned `0600` copies. Protect both directories and any copies.
- **Auth & throttling**: Failed logins throttle in-memory (10 per username/IP per 300 s → HTTP 429; expired buckets drop; restart clears). Account creation is per-IP throttled. Unauthenticated network RPC callers are default-denied for auth-required methods even if a transport omits its auth flag (`src/jsonrpc.zig`); only in-process callers are implicitly trusted.
- **Privileged-only operations** (API key or trusted-IP identity, not regular password JWT): `machine.sudo.password`, `machine.sudo.info?check_access=true` (`sudo -S -l`; plain read stays open to any authenticated user), database backup create/delete/restore/compact (`src/components/database.zig` `requirePrivilegedForDestructive`, `src/components/machine.zig` `handleSudoPassword`), and `debug.database.*` even with `[database] enable_database_debug` (`src/components/database.zig` `requirePrivilegedForDebug`).
- **Timeouts & redaction**: Slow HTTP headers default to 60 s (`[server] http_header_timeout`, 1–3600 s); stalled request bodies use a 60 s per-read idle deadline (`[server] http_body_timeout`, 1–3600 s). `server.config` redacts credential-named option values. See `docs/THREAT_MODEL.md`.

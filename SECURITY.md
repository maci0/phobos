# Security

Report vulnerabilities privately to **maci.stgn@gmail.com** with commit/release, config, reproduction steps, and expected impact. Omit real credentials; do not disclose before a fix. Report dependency issues to their respective maintainers.

## Supported versions

Only the current release (`version` in `build.zig.zon`) receives security fixes; older releases in `docs/releases/` are not patched unless a later release note states otherwise. Upgrade to the current release for fixes.

## Operational security

Verified against source; full analysis in [`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md).

### Network

Plain HTTP on `[server] host:port` (default `127.0.0.1:7125`), no built-in TLS. Keep on loopback/trusted network or behind a TLS reverse proxy.

### Stored secrets

`<data_path>/database/` (SQLite by default) stores password hashes, API key, and JWT signing secrets unencrypted. Live SQLite and WAL files are mode `0600` (permission only, not encryption).

Backups in `<data_path>/backup/database/` contain the same unencrypted, unsigned secrets (`0600`). Protect both directories and all copies.

### Logins

10 failed logins per username or IP within 300 s return HTTP 429 (in-memory counters; expired entries drop, restarts clear). Account creation is rate-limited per IP. `[authorization] max_login_attempts` blocks an IP after that many consecutive failures until restart.

Unauthenticated network callers cannot invoke auth-required methods even if a transport omits tagging (`src/jsonrpc.zig`); only in-process callers bypass login.

### Privileged actions

Require the API key or a trusted IP (regular password-login JWT is rejected):
- `machine.sudo.password` and `machine.sudo.info?check_access=true` (runs `sudo -S -l`; plain info is readable by any logged-in user)
- Database backup create/delete/restore and compaction
- `debug.database.*` methods (even with `[database] enable_database_debug`)

Enforced by `requirePrivileged`/`requireDebugAccess` (`src/components/database.zig`) and `handleSudoPassword` (`src/components/machine.zig`).

### Timeouts and redaction

Request headers default to 60 s (`[server] http_header_timeout`); body read stalls default to 60 s (`[server] http_body_timeout`); both accept 1..3600 s.

`server.config` redacts option values whose names look like credentials.

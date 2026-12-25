# Security

Report vulnerabilities privately to **maci.stgn@gmail.com**. Include the commit or release, the
configuration, the steps to reproduce the problem and the impact you expect. Do not send real
credentials, and do not publish a vulnerability before it is fixed.

Report problems in phobos here, and problems in a dependency to its maintainers.

## Supported versions

Only the current release, the `version` in `build.zig.zon`, gets security fixes. The older releases in
`docs/releases/` are not patched unless a later release note says so. Upgrade to the current release to
get a fix.

## What to protect when you run phobos

These points were checked against the code. [`docs/THREAT_MODEL.md`](docs/THREAT_MODEL.md) has the
details.

### Network

phobos speaks plain HTTP on `[server] host` and `port`, `127.0.0.1:7125` by default. It has no TLS of
its own. Keep it on loopback or in a network you trust, or put a proxy in front that adds TLS.

### Stored secrets

The database in `<data_path>/database/`, SQLite by default, contains password hashes, the API key and
the secrets that sign JWTs. It is not encrypted. Only their owner can open the live SQLite file and its
WAL files (`0600`), but that is a permission and no encryption.

Database backups in `<data_path>/backup/database/` contain the same secrets. They are also `0600`, and
are neither encrypted nor signed. Protect both directories and every copy you make.

### Logins

After 10 failed logins for a user name or IP address within 300 seconds, further ones get HTTP 429.
The counters are only in memory: expired ones are dropped, and a restart clears them. Creating accounts
is limited per IP address. With `[authorization] max_login_attempts`, an address with that many failed
logins in a row cannot log in again until phobos restarts.

A caller from the network without a login cannot use a method that needs one, even if a future
transport forgets to mark its calls as unauthenticated (dispatcher in `src/jsonrpc.zig`). Only callers
inside the process are trusted without a login.

### Actions that need more than a login

These need the API key or a trusted IP address. The JWT of a user who logged in with a password is not
enough:

- setting the sudo password of the host with `machine.sudo.password`, and using it with
  `machine.sudo.info?check_access=true`, which runs `sudo -S -l`. Every logged-in user can read the
  plain info.
- creating, deleting and restoring database backups, and compacting the database
- the `debug.database.*` methods, even when `[database] enable_database_debug` is on

The checks are `requirePrivileged` and `requireDebugAccess` in
`src/components/database.zig` and `handleSudoPassword` in `src/components/machine.zig`.

### Slow clients and shown settings

The headers of a request must arrive within 60 seconds (`[server] http_header_timeout`). While phobos
reads a body, it waits at most 60 seconds for the next data (`[server] http_body_timeout`). These are
the defaults, and both options accept 1 to 3600 seconds.

`server.config` hides the values of options whose names look like credentials.

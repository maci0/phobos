# Moonraker API-surface scanner

Tree-sitter (`tree-sitter-python`, no regex, no importing Moonraker) extractor that writes Moonraker's observable API surface to deterministic, diffable JSON. Authoritative baseline: `api/api_surface.json` (hand-written inventory: [`API_SURFACE.md`](../../docs/api/API_SURFACE.md); Forge-X baseline: [`api/forge_x_surface.json`](../../api/forge_x_surface.json), tracker: [`FORGE_X.md`](../../docs/api/FORGE_X.md)).

## Extracted elements

Each record includes `source` (`file:lineno`) and `component`:
- **HTTP/RPC endpoints**: `register_endpoint(...)` (path, `RequestType` flags/legacy lists, `transports`, `wrap_result`, `content_type`, `auth_required`/`auth`, `is_remote`; non-literals become `"<dynamic>"`; literal remote paths mount under `/printer/`).
- **JSON-RPC methods**: derived from endpoint path (`common.py::APIDefinition.create`: drop leading `/`, `/`→`.`; multi-verb prefixes last segment `get_`/`post_`/`delete_`). HTTP-only endpoints expose none.
- **Remote methods**: `register_remote_method(...)`.
- **Static/upload handlers**: `register_static_file_handler`, `register_upload_handler`.
- **Debug endpoints**: `register_debug_endpoint(...)`, marked `debug_only: true` (Moonraker `--debug`; phobos uses `[database] enable_database_debug`).
- **Router routes**: Tornado `add_handler(...)` and `register_websocket_handler(...)` (literal paths scored; dynamic excluded).
- **Notifications**: `notify_*` from `register_notification(...)`, `send_notification(...)`, and bare `notify_*` literals.

## Modes

Defaults: `--source vendor/moonraker/moonraker`, `--baseline api/api_surface.json`.
```sh
api_scanner() { PYTHONPATH=tools uv run --locked python -m api_scanner "$@"; }
api_scanner scan --source vendor/moonraker/moonraker          # deterministic JSON to stdout
api_scanner baseline --source vendor/moonraker/moonraker      # writes api/api_surface.json
api_scanner diff --source vendor/moonraker/moonraker --baseline api/api_surface.json  # exit 0/1/2
api_scanner coverage --phobos .scratch/api-dump.json          # exit 0=100%, 1=partial, 2=missing file
api_scanner table --phobos .scratch/api-dump.json [--check] [--output PATH]  # writes docs/api/API_COVERAGE.md
```

Generate dump:
```sh
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump
mkdir -p .scratch && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api > .scratch/api-dump.json
```

`table` renders `DELTAS` from `table.py` (unlisted implemented calls default to no recorded delta, not conformance proof); `--check` fails if stale or if a declared notification is never sent without a `DELTAS` reason.

## Re-sync & coverage gate

On Moonraker bump: update `vendor/moonraker` → `api_scanner diff` → implement changes → `api_scanner baseline` → commit `api/api_surface.json`.

`tools/coverage.sh` builds Debug phobos, writes `.scratch/api-dump.json`, and runs `api_scanner coverage` (must exit 0: 123/123 endpoints, 130/130 methods, 27/27 notifications). Name coverage does not prove runtime parity or cross-target ABI. CI runs upstream + Forge-X (`--compat forge-x`) gates and `table --check`.

## Tests

```sh
PYTHONPATH=tools uv run --locked python -m pytest tools/api_scanner/tests -q --basetemp=.scratch/api-scanner-tests
```

## Pinned baseline counts (`73e8d797660c`, `0.11.1.dev11`)

| Surface | Count |
| --- | --- |
| Endpoint registration records | 125 (2 `<dynamic>`: debug wrapper in `application.py`, runtime proxy in `klippy_connection.py`) |
| Distinct literal endpoint paths | 123 |
| HTTP-enabled registration records | 117 (116 literal paths) |
| Endpoint-derived JSON-RPC names | 130 |
| Remote-method records | 14 |
| Notifications | 27 |
| Static/upload handlers | 6 (incl. `/server/files/upload`, `/api/files/local`) |
| Router route records | 5 (4 literal paths) |

## Limitations

- Runtime-constructed registrations resolve to `"<dynamic>"`.
- Module-level `NAME = "string"` constants resolve; imported constants do not.
- `transports`/`request_types` match leaf attribute names of `X.NAME` OR-chains without checking `X`.

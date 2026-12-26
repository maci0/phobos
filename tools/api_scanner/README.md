# Moonraker API-surface scanner

Deterministic tree-sitter (`tree-sitter-python`) extractor of Moonraker's registered API surface (no regexes, does not import Moonraker). Used to detect upstream API drift and verify phobos name coverage.

- Upstream baseline: [`api/api_surface.json`](../../api/api_surface.json) (hand-written reader inventory: [`API_SURFACE.md`](../../docs/api/API_SURFACE.md)).
- Forge-X baseline: [`api/forge_x_surface.json`](../../api/forge_x_surface.json) (tracker: [`FORGE_X.md`](../../docs/api/FORGE_X.md)).
- Client scanner: [`tools/client_api_scanner`](../client_api_scanner/README.md).

## Extracted items

Scans every `.py` under `--source`, recording `source` (`file:lineno`) and `component`:
- **Endpoints** (`register_endpoint`): path, `RequestType.{GET,POST,DELETE}` (plus legacy uppercase-deduped string lists), `transports`, `wrap_result`, `content_type`, `auth_required`/`auth`, `is_remote`. Non-literal args record `"<dynamic>"`; literal remote names (e.g. `objects/list`) count under `/printer/`.
- **JSON-RPC methods**: derived via `common.py::APIDefinition.create` (drop leading `/`, `/` -> `.`; multi-verb endpoints prefix last segment with `get_`/`post_`/`delete_`; HTTP-only omitted).
- **Remote methods** (`register_remote_method`), **static/upload handlers** (`register_static_file_handler`, `register_upload_handler`), **debug endpoints** (`register_debug_endpoint`, `debug_only: true` — Moonraker `--debug`, phobos `[database] enable_database_debug`), **router routes** (`add_handler`, `register_websocket_handler`, incl. literal loop tables; literal paths checked separately), and **notifications** (`register_notification`, `send_notification`, `notify_*` literals).

## Modes

Run from repo root (defaults: `--source vendor/moonraker/moonraker`, `--baseline api/api_surface.json`):

```sh
api_scanner() { PYTHONPATH=tools uv run --locked python -m api_scanner "$@"; }
api_scanner scan --source vendor/moonraker/moonraker
api_scanner baseline --source vendor/moonraker/moonraker
api_scanner diff --source vendor/moonraker/moonraker --baseline api/api_surface.json
api_scanner coverage --phobos .scratch/api-dump.json
api_scanner table --phobos .scratch/api-dump.json [--check] [--output FILE]
```

- `scan`: byte-deterministic sorted JSON dump.
- `baseline`: writes `api/api_surface.json` (run after implementing upstream changes).
- `diff`: lists `ADDED`/`REMOVED`/`CHANGED` (exit 0 match, 1 diff, 2 missing file).
- `coverage`: compares `phobos --dump-api` vs baseline (exit 0 = 100%, 1 missing, 2 file error). Build dump with isolated prefix:
  ```sh
  zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump
  mkdir -p .scratch && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api > .scratch/api-dump.json
  ```
- `table`: writes `docs/api/API_COVERAGE.md` (status: ✅ no recorded diff [default, not behavioral proof], ⚠️ known diff, 🚫 no-op, ❌ missing, from hand-maintained `DELTAS` in `table.py`, plus phobos-only Klipper/shim calls). Fails (exit 1) if a declared notification is unemitted without a `DELTAS` note, or with `--check` if stale.

## Updating Moonraker

1. Bump `vendor/moonraker`. 2. Run `api_scanner diff`. 3. Implement all `ADDED`/`REMOVED`/`CHANGED` items in phobos. 4. Run `api_scanner baseline` and commit `api/api_surface.json`.

## Coverage gate & heatmap

```sh
tools/coverage.sh
uv run --locked python -m tools.heatmap_png docs/api/API_COVERAGE.md docs/api/coverage_heatmap.png
```

`tools/coverage.sh` builds Debug phobos, dumps both profiles, checks `api_surface.json` (`123/123` endpoints, `130/130` methods, `27/27` notifications) and `forge_x_surface.json`, and runs `table --check` (exits 1 below 100%). Native host name-check only; see [BUILDS.md](../../docs/BUILDS.md), [COVERAGE_HEATMAP.md](../../docs/api/COVERAGE_HEATMAP.md), [FORGE_X.md](../../docs/api/FORGE_X.md), [TIMELAPSE.md](../../docs/TIMELAPSE.md), and [CI](../../.github/workflows/ci.yml). `tools/coverage_heatmap.py` is retired.

## Tests

```sh
PYTHONPATH=tools uv run --locked python -m pytest tools/api_scanner/tests -q --basetemp=.scratch/api-scanner-tests
```

Covers all extractors, diff, exit codes, end-to-end synthetic tree, and malformed-Python fuzzing (must never crash; records `<dynamic>` or skips).

## Pinned baseline counts (`0.11.1.dev11+g73e8d79`, `73e8d797660c`)

| Surface | Count |
| --- | --- |
| Endpoint registrations (distinct literal paths) | 125 (123; 2 `<dynamic>`: debug wrapper, runtime Klippy proxy) |
| HTTP-enabled registrations (literal paths) | 117 (116) |
| Endpoint-derived JSON-RPC names | 130 (distinct from 14 remote methods; do not sum) |
| Remote methods | 14 |
| Notifications | 27 |
| Static/upload handlers (`/server/files/upload`, `/api/files/local`, …) | 6 |
| Router routes (literal paths) | 5 (4) |

## Limitations

- Runtime-computed registrations record `"<dynamic>"` (currently debug wrapper and Klippy proxy).
- Resolves module-local `NAME = "string"` constants (e.g. `SENSOR_EVENT_NAME`), not cross-module imports (none affect current baseline).
- For `transports`/`request_types` OR chains, uses the trailing attribute name regardless of import alias.

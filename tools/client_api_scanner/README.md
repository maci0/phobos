# Client API scanner

Tree-sitter scanner (no regexes) extracting Moonraker JSON-RPC calls from web/touchscreen clients and cross-checking against Moonraker and phobos method lists (companion to [`tools/api_scanner`](../api_scanner/README.md)).

Name-only comparison from pinned versions and native host `--dump-api`: does not run clients, test behavior, or verify other CPU/ABI builds ([BUILDS.md](../../docs/BUILDS.md)).

## Supported clients

| Client | Language | Grammar | Call idiom |
|---|---|---|---|
| Mainsail, Fluidd | TS / Vue (`<script>` only) | `tree-sitter-typescript` | `Vue.$socket.emit('m', …)`, `baseEmit('m', …)` |
| KlipperScreen | Python (GTK) | `tree-sitter-python` | `self._ws.send_method('m', …)`, `self._send_action(w, 'm', …)` (arg 1) |
| GuppyScreen, HelixScreen | C++ (LVGL) | `tree-sitter-cpp` | `ws.send_jsonrpc("m", …)` |

Extracts string-literal method names from each idiom's fixed argument index.

## Generated artifacts

- `docs/api/client/{fluidd,mainsail,klipperscreen,guppyscreen,helixscreen}.json`: per-client call lists.
- `docs/api/client/phobos_methods.json` (`phobos --dump-api`) and `moonraker_methods.json` (`tools/api_scanner`).
- `docs/api/client/coverage.json` and [`docs/api/CLIENT_API_COVERAGE.md`](../../docs/api/CLIENT_API_COVERAGE.md) (matrix + missing-in-phobos summary).

## Regenerate & test

```sh
ts() { uv run --locked "$@"; }

# Scan pinned client checkouts:
ts python tools/client_api_scanner/scan.py <fluidd>/src       --ui fluidd        --version vX -o docs/api/client/fluidd.json
ts python tools/client_api_scanner/scan.py <mainsail>/src     --ui mainsail      --version vX -o docs/api/client/mainsail.json
ts python tools/client_api_scanner/scan.py <KlipperScreen>    --ui klipperscreen --version vX -o docs/api/client/klipperscreen.json
ts python tools/client_api_scanner/scan.py <guppyscreen>/src  --ui guppyscreen   --version vX -o docs/api/client/guppyscreen.json
ts python tools/client_api_scanner/scan.py <helixscreen>/src  --ui helixscreen   --version vX -o docs/api/client/helixscreen.json

# Refresh phobos & Moonraker method sets (isolated prefix preserves zig-out):
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api | jq '{jsonrpc_methods:(.jsonrpc_methods|sort)}' > docs/api/client/phobos_methods.json
PYTHONPATH=tools ts python -m api_scanner scan --source vendor/moonraker/moonraker | jq '{jsonrpc_methods:([.jsonrpc_methods[].method]|sort)}' > docs/api/client/moonraker_methods.json

# Rebuild matrix (exits 1 if any client calls an unregistered method):
uv run --locked python tools/client_api_scanner/coverage.py --dir docs/api/client \
  --md docs/api/CLIENT_API_COVERAGE.md --json docs/api/client/coverage.json

# Tests:
uv run --locked python -m pytest tools/client_api_scanner/tests -q --basetemp=.scratch/client-api-scanner-tests
```

Add new clients via another `scan.py --ui <name>` invocation and rebuild. Regenerate all inputs together before judging a new build.

## Non-upstream methods

- `machine.timelapse.*`: third-party Moonraker plugin, built into phobos ([TIMELAPSE.md](../../docs/TIMELAPSE.md); requires config, Forge-X macros, and FFmpeg for rendering).
- `server.helix.*` (HelixScreen plugin) and `server.files.get_file` (non-standard): not in Moonraker or phobos (return `-32601`; client fallback behavior untested).

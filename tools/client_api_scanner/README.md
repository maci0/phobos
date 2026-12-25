# Client API scanner

Extracts Moonraker JSON-RPC method calls from reference client sources (tree-sitter, no regex) and cross-references them against phobos and upstream Moonraker (`tools/api_scanner`). Measures method-name presence only—not behavior or client handling of missing plugins.

| Client | Language | Grammar | Call idiom |
|---|---|---|---|
| Mainsail, Fluidd | TypeScript / Vue (`<script>` parsed as TS) | `tree-sitter-typescript` | `Vue.$socket.emit('m', …)`, `baseEmit('m', …)` |
| KlipperScreen | Python (GTK) | `tree-sitter-python` | `self._ws.send_method('m', …)`, `self._send_action(w, 'm', …)` (arg 1) |
| GuppyScreen, HelixScreen | C++ (LVGL) | `tree-sitter-cpp` | `ws.send_jsonrpc("m", …)` |

## Artifacts in `docs/api/client/`

Version-pinned client lists (`fluidd.json`, `mainsail.json`, `klipperscreen.json`, `guppyscreen.json`, `helixscreen.json`), `phobos_methods.json` (`--dump-api`), `moonraker_methods.json` (`tools/api_scanner`), and `coverage.json`. Readable matrix: [`docs/api/CLIENT_API_COVERAGE.md`](../../docs/api/CLIENT_API_COVERAGE.md).

## Regenerate

```sh
ts() { uv run --locked "$@"; }

ts python tools/client_api_scanner/scan.py <fluidd>/src       --ui fluidd        --version vX -o docs/api/client/fluidd.json
ts python tools/client_api_scanner/scan.py <mainsail>/src     --ui mainsail      --version vX -o docs/api/client/mainsail.json
ts python tools/client_api_scanner/scan.py <KlipperScreen>    --ui klipperscreen --version vX -o docs/api/client/klipperscreen.json
ts python tools/client_api_scanner/scan.py <guppyscreen>/src  --ui guppyscreen   --version vX -o docs/api/client/guppyscreen.json
ts python tools/client_api_scanner/scan.py <helixscreen>/src  --ui helixscreen   --version vX -o docs/api/client/helixscreen.json

# Refresh server method sets (explicit prefix keeps zig-out intact)
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api | jq '{jsonrpc_methods:(.jsonrpc_methods|sort)}' > docs/api/client/phobos_methods.json
PYTHONPATH=tools ts python -m api_scanner scan --source vendor/moonraker/moonraker | jq '{jsonrpc_methods:([.jsonrpc_methods[].method]|sort)}' > docs/api/client/moonraker_methods.json

# Rebuild matrix (exits 1 if any client calls a method phobos lacks)
uv run --locked python tools/client_api_scanner/coverage.py --dir docs/api/client \
  --md docs/api/CLIENT_API_COVERAGE.md --json docs/api/client/coverage.json
```

Tests:
```sh
uv run --locked python -m pytest tools/client_api_scanner/tests -q --basetemp=.scratch/client-api-scanner-tests
```

## Notes on extension gaps

The matrix reflects pinned inputs: `machine.timelapse.*` gaps predate native [timelapse](../../docs/TIMELAPSE.md) (requires config, Forge-X macros, and FFmpeg). Regenerate all method sets together when re-evaluating a build. `server.helix.*` and `server.files.get_file` are non-core (phobos returns `-32601`).

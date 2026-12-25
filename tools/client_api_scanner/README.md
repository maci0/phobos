# Client API scanner

This tool reads the source code of several web and touchscreen clients and lists the
Moonraker JSON-RPC methods that each of them calls. A second script compares these
lists with the methods that phobos and Moonraker register.
[`tools/api_scanner`](../api_scanner/README.md) does the same for the source of
Moonraker itself.

The result is a matrix. It also lists the methods that a client calls and phobos does
not register. It compares names only: it runs no client, and it does not test what a
method does or what a client does when a plugin is missing. The phobos list comes
from the program on the machine that builds it, so the matrix says nothing about the
other CPUs and ABIs. The [build matrix](../../docs/BUILDS.md) has those checks. Every
input belongs to a fixed version, so the diff shows what a new version changes.

## Clients and the calls that are found

| Client | Language | Grammar | Call idiom |
|---|---|---|---|
| Mainsail, Fluidd | TypeScript / Vue | `tree-sitter-typescript` | `Vue.$socket.emit('m', …)`, `baseEmit('m', …)` |
| KlipperScreen | Python (GTK) | `tree-sitter-python` | `self._ws.send_method('m', …)`, `self._send_action(w, 'm', …)` |
| GuppyScreen, HelixScreen | C++ (LVGL) | `tree-sitter-cpp` | `ws.send_jsonrpc("m", …)` |

The source is parsed with tree-sitter, not searched with regular expressions. For each
language the scanner knows the functions that send a method. It takes the method name
from the argument at a fixed position, if that argument is a string literal. The first
argument of KlipperScreen's `_send_action` is a widget, so its method is argument 1,
counted from 0. In Vue files only the `<script>` blocks are read, as TypeScript.

## Files in `docs/api/client/`

All of these files are generated and checked in:

- `fluidd.json`, `mainsail.json`, `klipperscreen.json`, `guppyscreen.json` and
  `helixscreen.json` list the methods that one version of each client calls.
- `phobos_methods.json` comes from `phobos --dump-api`.
- `moonraker_methods.json` comes from `tools/api_scanner`.
- `coverage.json` holds the result of the comparison.

[`docs/api/CLIENT_API_COVERAGE.md`](../../docs/api/CLIENT_API_COVERAGE.md) is the
version to read. It has one row for each method, with a column for Moonraker, for
phobos and for every client. Above the matrix it lists the methods that phobos lacks.

## Regenerate

```sh
ts() { uv run --locked "$@"; }

# clone each client at the version you support (pin the tags), then scan its source:
ts python tools/client_api_scanner/scan.py <fluidd>/src       --ui fluidd        --version vX -o docs/api/client/fluidd.json
ts python tools/client_api_scanner/scan.py <mainsail>/src     --ui mainsail      --version vX -o docs/api/client/mainsail.json
ts python tools/client_api_scanner/scan.py <KlipperScreen>    --ui klipperscreen --version vX -o docs/api/client/klipperscreen.json
ts python tools/client_api_scanner/scan.py <guppyscreen>/src  --ui guppyscreen   --version vX -o docs/api/client/guppyscreen.json
ts python tools/client_api_scanner/scan.py <helixscreen>/src  --ui helixscreen   --version vX -o docs/api/client/helixscreen.json

# refresh the phobos and Moonraker method sets (own prefix: never overwrite zig-out)
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api | jq '{jsonrpc_methods:(.jsonrpc_methods|sort)}' > docs/api/client/phobos_methods.json
PYTHONPATH=tools ts python -m api_scanner scan --source vendor/moonraker/moonraker | jq '{jsonrpc_methods:([.jsonrpc_methods[].method]|sort)}' > docs/api/client/moonraker_methods.json

# rebuild the matrix (exit 1 if any client calls a method phobos lacks)
uv run --locked python tools/client_api_scanner/coverage.py --dir docs/api/client \
  --md docs/api/CLIENT_API_COVERAGE.md --json docs/api/client/coverage.json
```

Commit the regenerated files. The diff shows which methods the clients started or
stopped calling. To add a client, clone it, scan it with one more `scan.py` line
(`--ui <name>`) and rebuild the matrix.

Tests:

```sh
uv run --locked python -m pytest tools/client_api_scanner/tests -q \
  --basetemp=.scratch/client-api-scanner-tests
```

## Methods that are not part of Moonraker itself

The matrix describes the versions it was made from, not the phobos you run now. Before
you use it to judge a new build, regenerate all method lists together.

`machine.timelapse.*` comes from a plugin for Moonraker. phobos registers these
methods in its own [timelapse component](../../docs/TIMELAPSE.md). To take pictures,
it needs its configuration and the Forge-X macros. To encode a video, it needs FFmpeg.

`server.helix.*` belongs to the plugin that HelixScreen has for Moonraker.
HelixScreen also calls `server.files.get_file`, which is not a standard method.
Neither is part of Moonraker itself. phobos answers a method that it does not register
with `-32601`. The scanner does not test how a client handles that error.

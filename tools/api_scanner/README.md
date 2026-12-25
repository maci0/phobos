# Moonraker API-surface scanner

This tool reads the source code of Moonraker and writes every API call that it registers
to a JSON file. The same source always gives the same file. phobos implements the API of
Moonraker, so when the vendored source is updated, the diff of that file shows which
calls changed.

- [`api/api_surface.json`](../../api/api_surface.json) is the authoritative list of
  calls. phobos is checked against it. [`API_SURFACE.md`](../../docs/api/API_SURFACE.md) is an inventory
  written by hand, for readers.
- Forge-X has a list of its own,
  [`api/forge_x_surface.json`](../../api/forge_x_surface.json). The
  [Forge-X tracker](../../docs/api/FORGE_X.md) has its source revisions, the extensions
  that phobos implements, the differences in behavior and the limits of the hardware
  tests.

The scanner parses the source with tree-sitter (`tree-sitter-python`). It uses no regular
expressions and does not import Moonraker.
[`tools/client_api_scanner`](../client_api_scanner/README.md) reads the source of the
clients in the same way.

## What it extracts

The scanner reads every `.py` file under the Moonraker source directory. Each record
has its `source` (`file:lineno`) and the `component` it belongs to.

- **HTTP and RPC endpoints** come from `register_endpoint(...)`. The record has the path,
  the `RequestType.GET|POST|DELETE` flags, `transports`, `wrap_result`, `content_type`,
  `auth_required`/`auth` and `is_remote`. An argument that is not a literal is recorded
  as `"<dynamic>"` and does not stop the scan. The older lists of strings, such as
  `['GET', 'POST']`, also work: the names are changed to upper case and duplicates are
  removed. Remote registrations with a literal name, such as `objects/list`, count as
  paths below `/printer/` in the coverage check.
- **JSON-RPC methods** follow from the path of each endpoint, by the rule in Moonraker's
  `common.py::APIDefinition.create`. The leading `/` is dropped and every other `/`
  becomes a `.`. When an endpoint has more than one request type (`multi_verb: true`),
  the last part of the name gets the prefix `get_`, `post_` or `delete_`. An endpoint for
  HTTP only has no RPC method.
- **Remote methods** come from `register_remote_method(...)`.
- **Static and upload handlers** come from `register_static_file_handler` and
  `register_upload_handler`.
- **Debug endpoints** come from `register_debug_endpoint(...)` and are marked
  `debug_only: true`. Moonraker enables them with its `--debug` option. phobos has no
  such option and uses `[database] enable_database_debug`.
- **Router routes** come from Tornado's `add_handler(...)` and from
  `register_websocket_handler(...)`. Tables of literal routes in a loop are read too. The
  coverage check counts the literal paths separately and leaves out dynamic ones.
- **Notifications** are the `notify_*` names that the server sends. They come from
  `register_notification(...)`, `send_notification(...)` and from `notify_*` string
  literals, such as `notify_status_update` for the printer status.

## Modes

Run the commands from the root of the checkout with `tools` on the Python path. The
examples below use this shell function:

```sh
api_scanner() { PYTHONPATH=tools uv run --locked python -m api_scanner "$@"; }
api_scanner <mode> [--source DIR] [--baseline FILE]
```

The defaults are `--source vendor/moonraker/moonraker` and
`--baseline api/api_surface.json`.

- **`scan`** prints the API as JSON. The endpoints are sorted by path and then by request
  type, methods and notifications by name, and the order of the keys is fixed. Two scans
  of the same source are identical to the byte.
  ```sh
  api_scanner scan --source vendor/moonraker/moonraker
  ```
- **`baseline`** writes that JSON to `api/api_surface.json`, the baseline in the
  repository. Run it once for each Moonraker update, after phobos has the changes.
  ```sh
  api_scanner baseline --source vendor/moonraker/moonraker
  ```
- **`diff`** scans the source, compares it with the baseline and lists what was ADDED,
  REMOVED or CHANGED. It exits with 0 when nothing differs, 1 when something does, and 2
  when the source or the baseline is missing, so CI can use it as a check.
  ```sh
  api_scanner diff --source vendor/moonraker/moonraker --baseline api/api_surface.json
  ```
- **`coverage`** compares the output of `phobos --dump-api` with the baseline. It prints
  the counts and everything that phobos lacks. It exits with 0 when phobos has the whole
  baseline, 1 when something is missing, and 2 when a file is not found.
  ```sh
  zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/api-dump
  mkdir -p .scratch && .scratch/api-dump/bin/phobos --data-path "$PWD/.scratch/api-dump-data" --dump-api > .scratch/api-dump.json
  api_scanner coverage --phobos .scratch/api-dump.json
  ```
- **`table`** writes `docs/api/API_COVERAGE.md`, a Markdown table of every endpoint,
  JSON-RPC method, notification and remote method. Each call has a status (✅ no recorded
  difference, ⚠️ known differences, 🚫 no-op, ❌ missing) and a note about how phobos
  differs from Moonraker. Another section lists the calls of phobos that are not in the
  baseline. Each is a Klipper remote method, an `is_remote` endpoint that goes to Klipper,
  or a phobos shim. `--output` names another file.
  ```sh
  api_scanner table --phobos .scratch/api-dump.json
  api_scanner table --phobos .scratch/api-dump.json --check
  ```

The notes of the table are written by hand in `DELTAS` in `table.py`. A call that phobos
has and `DELTAS` does not list gets the status "no recorded difference". That is only the
default and not a test of its behavior. `table` exits with 1 when phobos declares a
notification that it never sends and `DELTAS` gives no reason. With `--check` it does not
write the file, and exits with 1 when the file is out of date.

## Updating to a new Moonraker version

1. Update `vendor/moonraker`.
2. Run `api_scanner diff` to see what changed.
3. Change phobos for each ADDED, REMOVED and CHANGED item.
4. When phobos matches, write the new baseline and commit it:
   ```sh
   api_scanner baseline
   git add api/api_surface.json
   ```

## Coverage check (`tools/coverage.sh`)

```sh
tools/coverage.sh
```

The script builds phobos with
`zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug` and writes the
output of `phobos --dump-api` to `.scratch/api-dump.json`. Through `uv run` it then runs
`api_scanner coverage` against `api/api_surface.json`, and the same for Forge-X with a
`--compat forge-x` dump and `api/forge_x_surface.json`. Last, it runs
`api_scanner table --check`.

It prints a summary line and the list of missing names, and exits with 1 below 100%. With
the current baseline the summary is:

```
Coverage: endpoints 123/123 (100.0%), methods 130/130, notifications 27/27, OVERALL 100%
```

The script builds for the machine it runs on. It compares names, so it does not show
whether other targets have the right ABI, how a call behaves or how fast it is. The
[build matrix](../../docs/BUILDS.md) has the checks for each target, and
[Coverage limits](../../docs/api/COVERAGE_HEATMAP.md) explains what this check proves.

[CI](../../.github/workflows/ci.yml) runs the tests of the scanner, both coverage checks
and `table --check`. The timelapse calls are registered in phobos itself. What they need
in configuration, macros and hardware is in the [tracker](../../docs/api/FORGE_X.md) and
the [timelapse guide](../../docs/TIMELAPSE.md).

## The picture of the table

`tools/heatmap_png.py` draws `docs/api/coverage_heatmap.png` from
`docs/api/API_COVERAGE.md`. Run it again when the table changes:

```sh
uv run --locked python -m tools.heatmap_png docs/api/API_COVERAGE.md docs/api/coverage_heatmap.png
```

`tools/coverage_heatmap.py` is the retired renderer. It only reproduces old reports.

## Tests

```sh
PYTHONPATH=tools uv run --locked python -m pytest tools/api_scanner/tests -q --basetemp=.scratch/api-scanner-tests
```

The tests cover every function of the extractor (endpoints, methods, remote methods,
static handlers and notifications), the comparison and the exit codes. One test runs the
whole command on a small made-up source tree. Fuzz tests feed the scanner broken or
unusual Python. It must never crash, and must record `<dynamic>` or skip the input.

## Counts at the pinned baseline

The scanned source is `vendor/moonraker` at `0.11.1.dev11+g73e8d79`, commit
`73e8d797660c`:

| Surface | Count |
| --- | --- |
| Endpoint registration records | 125 |
| Distinct literal endpoint paths, across transports | 123 |
| HTTP-enabled registration records | 117, including 116 literal paths |
| Endpoint-derived JSON-RPC names | 130 |
| Remote-method registration records | 14 |
| Notifications | 27 |
| Static/upload handlers | 6 |
| Router route records | 5, including 4 literal paths |

Two endpoint records have the path `<dynamic>`: the wrapper for debug endpoints in
`application.py`, and the endpoints that `klippy_connection.py` registers at run time and
passes on to Klippy. The coverage check leaves these two out and checks the 123 literal
paths. The registration at run time needs a separate test with a connection.

The JSON-RPC names come from the endpoints, each name once. The remote methods are
counted separately, so the two numbers must not be added to get a number of JSON-RPC
names. The upload paths `/server/files/upload` and `/api/files/local` are recorded under
`static_handlers` and not as endpoints. The
[inventory](../../docs/api/API_SURFACE.md) groups the calls for readers, while the
scanner follows the registration calls.

## Known limitations

- The scanner sees only the registration calls and `notify_*` literals described above.
  A registration made only from run-time data becomes `"<dynamic>"`. In the pinned
  baseline these are the debug wrapper and the endpoints that go to Klippy.
- A constant of the form `NAME = "string"` in the same module is resolved, for example
  `SENSOR_EVENT_NAME`. A constant that is imported from another module is not. No such
  constant affects the current result.
- For `transports` and `request_types` the scanner takes the last name of each `X.NAME`
  in an OR chain and does not check `X`. An import of `RequestType` under another name
  therefore works too.

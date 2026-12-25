# Moonraker test-run findings

This page records one run of Moonraker's own test suite on 2026-06-01, against the vendored
commit `9008485` ("build: bump pillow to 12.2.0"). The host had Python 3.14, and the tests ran
under CPython 3.12.12, which uv provided.

What the page says about the source, the dependencies and the CI of Moonraker describes that
commit. It does not describe current Moonraker or the CI of phobos. The local patch is not
distributed with phobos.

## Result

Moonraker's test suite does not run without changes and cannot be the reference for parity. Of
473 collected tests, 1 passed, 6 failed and 466 ended with an error, all while a fixture was
set up. Moonraker's CI does not run the suite, and the suite does not match the layout of the
source or its own pinned dependencies.

## CI

`.github/workflows/test_code.yaml` is the only workflow. It runs flake8 and mypy
(`weibullguy/python-lint-plus`) and never runs `pytest`, so nobody notices when the test suite
breaks.

## Collecting the tests

`pytest.ini` declares `pythonpath = moonraker scripts` and assumes an editable install. In a
fresh checkout the collection fails for four separate reasons:

1. A module hides the package. `pythonpath = moonraker` puts the inner package directory first
   on `sys.path`, so `import moonraker` resolves to the module `moonraker/moonraker.py`
   instead of the `moonraker/` package and fails with `'moonraker' is not a package`.
2. Files mix two styles of import. Test modules mix old top-level imports
   (`import confighelper`, `from utils import ServerError`) with package imports
   (`from moonraker.confighelper import ConfigError`). The top-level modules use relative
   imports (`from .utils import ...`) and work only as submodules of the package, so no single
   `sys.path` order satisfies both styles.
3. A module is somewhere else. `tests/test_klippy_connection.py` has
   `from moonraker.klippy_connection import KlippyRequest`, but the module is
   `moonraker.components.klippy_connection`.
4. Test dependencies are missing. `pytest-asyncio` and `pytest-timeout` appear only in
   `required_plugins`, not in any dependency group.

### Local patch

`vendor/moonraker/conftest.py` (marked `PHOBOS VENDOR PATCH`, not upstream) makes the old
names aliases of submodules of the package:

- `confighelper` is `moonraker.confighelper`.
- `utils` is `moonraker.utils`.
- `moonraker.klippy_connection` is `moonraker.components.klippy_connection`.

It changes no logic in the source. `vendor/` is gitignored, so the patch exists only in a
local checkout. Delete it to reproduce the errors above. This command collects all 473 tests:

```
cd vendor/moonraker
# Historical pins recorded 2026-10-21; pytest-asyncio 0.21.2 predates the
# current event-loop model this doc diagnoses, so treat as reproducer only.
uv run --with 'pytest==9.1.1' --with 'pytest-asyncio==0.21.2' --with 'pytest-timeout==2.4.0' \
  pytest -o "pythonpath=scripts tests"
```

## Why 466 tests still end with an error

After the collection, nearly every test fails while a fixture is set up:

```
RuntimeError: no running event loop
  moonraker/eventloop.py:52 in reset
    self.aioloop = asyncio.get_running_loop()
  tests/conftest.py:198 in base_server
    evtloop = EventLoop()
```

The fixtures do not fit the source:

- `tests/conftest.py` builds the server in a synchronous, class-scoped `base_server` fixture
  that constructs `EventLoop()` outside a running loop, and supplies a custom `event_loop`
  fixture (the pytest-asyncio pattern before 0.23).
- `EventLoop.reset()` calls `asyncio.get_running_loop()`, which requires a running loop. The
  fixtures were not updated when the source changed.
- `pytest-asyncio==0.21.2` respects the custom `event_loop` fixture. Pinning it does not help,
  because the synchronous fixture still has no running loop.

For the tests to pass, `conftest.py` would have to construct the server inside a running loop.
It was deliberately not rewritten, so the run shows Moonraker's behavior with unchanged tests.

### Errors in the full run

| Signature | Count |
|---|---|
| `RuntimeError: no running event loop` (fixture setup) | 460 |
| `TypeError: argument should be a str or os.PathLike ...` | ~16 |
| `AttributeError` | 8 |
| `AssertionError` (real assertion reached) | 5 |
| reported `FAILED` | 6 |
| passed | 1 |

Only the test that passed and the five with an `AssertionError` reach the body of a test.

## Result per file

| Test file | Tests | Result |
|---|---|---|
| `test_config.py` | 79 | 1 passed, 1 failed, 77 error |
| `test_database.py` | 310 | 310 error |
| `test_klippy_connection.py` | 24 | 24 error |
| `test_server.py` | 60 | 5 failed, 55 error |

## Consequences for phobos

1. Moonraker's suite cannot be the reference for parity, because Moonraker's CI does not run
   it and it does not fit its own source.
2. The reference is a running Moonraker instead. `conformance/capture.py` drives an unmodified
   Moonraker and records its responses and notifications. `conformance/replay.py` repeats the
   requests against phobos and requires equal results after normalization, with the manifest
   in the same file.
3. The source of Moonraker defines the API, together with
   [`docs/api/API_SURFACE.md`](api/API_SURFACE.md), the list of endpoints, JSON-RPC methods
   and notifications. [`TEST_COVERAGE.md`](TEST_COVERAGE.md) maps what Moonraker's suite is
   meant to test.

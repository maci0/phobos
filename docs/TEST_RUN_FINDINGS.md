# Moonraker test-run findings

Records a 2026-06-01 run of Moonraker's own test suite at vendored commit `9008485` ("build: bump pillow to 12.2.0") under uv-provided CPython 3.12.12 (host had Python 3.14). Applies only to that commit, not current Moonraker or phobos CI; the local patch is not distributed with phobos.

## Result

Moonraker's suite cannot serve as a parity oracle: of 473 collected tests, 1 passed, 6 failed, and 466 errored during fixture setup. Moonraker's CI (`.github/workflows/test_code.yaml`) runs only flake8 + mypy (`weibullguy/python-lint-plus`), never pytest, allowing layout and dependency drift to go unnoticed.

## Collection blockers

`pytest.ini` sets `pythonpath = moonraker scripts` assuming an editable install; fresh clones fail for 4 reasons:
1. **Shadowing**: `pythonpath = moonraker` puts `moonraker/moonraker.py` ahead of the `moonraker/` package (`'moonraker' is not a package`).
2. **Mixed imports**: tests mix top-level (`import confighelper`, `from utils import ServerError`) and package imports (`from moonraker.confighelper import ConfigError`), while modules use relative imports (`from .utils import ...`), so no `sys.path` order satisfies both.
3. **Moved module**: `tests/test_klippy_connection.py` imports `moonraker.klippy_connection` instead of `moonraker.components.klippy_connection`.
4. **Missing deps**: `pytest-asyncio` and `pytest-timeout` appear only in `required_plugins`, not in any dependency group.

### Local patch (reproducer only)

Gitignored `vendor/moonraker/conftest.py` (`PHOBOS VENDOR PATCH`) aliases `confighelper -> moonraker.confighelper`, `utils -> moonraker.utils`, and `moonraker.klippy_connection -> moonraker.components.klippy_connection` without altering source logic (delete to reproduce collection errors):

```sh
cd vendor/moonraker
# Historical pins (2026-10-21); pytest-asyncio 0.21.2 predates the diagnosed event-loop model.
uv run --with 'pytest==9.1.1' --with 'pytest-asyncio==0.21.2' --with 'pytest-timeout==2.4.0' \
  pytest -o "pythonpath=scripts tests"
```

## Fixture setup failure (466 errors)

```
RuntimeError: no running event loop
  moonraker/eventloop.py:52 in reset
    self.aioloop = asyncio.get_running_loop()
  tests/conftest.py:198 in base_server
    evtloop = EventLoop()
```

Synchronous class-scoped `base_server` calls `EventLoop()` outside a running loop with a legacy pre-0.23 `event_loop` fixture, while `EventLoop.reset()` calls `asyncio.get_running_loop()`. Pinning `pytest-asyncio==0.21.2` does not fix the sync fixture. `conftest.py` was left unmodified to observe unmodified upstream behavior.

| Error signature | Count |
|---|---:|
| `RuntimeError: no running event loop` (fixture setup) | 460 |
| `TypeError: argument should be a str or os.PathLike ...` | ~16 |
| `AttributeError` | 8 |
| `AssertionError` (test body reached) | 5 |
| `FAILED` | 6 |
| `PASSED` | 1 |

Only the 1 passing test and 5 `AssertionError` tests reached a test body.

| Test file | Tests | Result |
|---|---:|---|
| `test_config.py` | 79 | 1 passed, 1 failed, 77 error |
| `test_database.py` | 310 | 310 error |
| `test_klippy_connection.py` | 24 | 24 error |
| `test_server.py` | 60 | 5 failed, 55 error |

## Consequences for phobos

1. Moonraker's suite cannot validate parity.
2. Live Moonraker is the oracle: `conformance/capture.py` records unmodified Moonraker responses/notifications; `conformance/replay.py` replays against phobos and enforces normalized equality.
3. Moonraker source + [`docs/api/API_SURFACE.md`](api/API_SURFACE.md) define the API; [`TEST_COVERAGE.md`](TEST_COVERAGE.md) documents intended suite scope.

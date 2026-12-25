# Moonraker test-run findings

Historical run against vendored commit `9008485` ("build: bump pillow to 12.2.0") on 2026-06-01 (system Python 3.14; tests under uv CPython 3.12.12). Upstream references describe that snapshot, not current Moonraker or phobos CI.

## Result

Upstream Moonraker's suite cannot run out of the box or serve as a parity oracle: 1 passed, 6 failed, 466 errored (all at fixture setup) out of 473 collected tests. `.github/workflows/test_code.yaml` runs only flake8 and mypy (`weibullguy/python-lint-plus`), never `pytest`.

## Collection failures

`pytest.ini` assumes an editable install with `pythonpath = moonraker scripts`. A fresh checkout breaks four ways:
1. **Package shadowing**: `pythonpath = moonraker` shadows the `moonraker/` package with `moonraker/moonraker.py`.
2. **Mixed imports**: tests mix bare (`import confighelper`, `from utils import ServerError`) and package imports (`from moonraker.confighelper import ConfigError`); relative imports require package resolution.
3. **Moved module**: `tests/test_klippy_connection.py` imports `moonraker.klippy_connection` (now `moonraker.components.klippy_connection`).
4. **Missing deps**: `pytest-asyncio` and `pytest-timeout` appear only in `required_plugins`.

Local `vendor/moonraker/conftest.py` patch (`PHOBOS VENDOR PATCH`, gitignored, not distributed) aliases the three legacy names to package submodules to collect all 473 tests:
```
cd vendor/moonraker
# Historical reproducer pins (2026-10-21); pytest-asyncio 0.21.2 predates the event-loop model.
uv run --with 'pytest==9.1.1' --with 'pytest-asyncio==0.21.2' --with 'pytest-timeout==2.4.0' \
  pytest -o "pythonpath=scripts tests"
```

## Fixture setup failure (466 errors)

`tests/conftest.py`'s synchronous class-scoped `base_server` calls `EventLoop()` outside a running loop (with a pre-0.23 custom `event_loop` fixture), while `EventLoop.reset()` (`moonraker/eventloop.py:52`) calls `asyncio.get_running_loop()`. Pinning `pytest-asyncio==0.21.2` does not fix this. Rewriting `conftest.py` was deliberately skipped to reflect unmodified upstream behavior.

| Signature | Count |
|---|---|
| `RuntimeError: no running event loop` | 460 |
| `TypeError: argument should be a str or os.PathLike ...` | ~16 |
| `AttributeError` | 8 |
| `AssertionError` (test body reached) | 5 |
| reported `FAILED` | 6 |
| passed | 1 |

| Test file | Tests | Result |
|---|---|---|
| `test_config.py` | 79 | 1 passed, 1 failed, 77 error |
| `test_database.py` | 310 | 310 error |
| `test_klippy_connection.py` | 24 | 24 error |
| `test_server.py` | 60 | 5 failed, 55 error |

## Consequences for phobos

1. Upstream's suite cannot be the parity oracle.
2. Parity uses a black-box oracle: `conformance/capture.py` records stock Moonraker; `conformance/replay.py` replays and asserts normalized equality.
3. API contract: Moonraker source + [`docs/api/API_SURFACE.md`](api/API_SURFACE.md). Upstream nominal coverage: [`TEST_COVERAGE.md`](TEST_COVERAGE.md).

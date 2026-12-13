"""Tests for the `table` subcommand (per-call API coverage table generator)."""

from __future__ import annotations

from api_scanner.table import (
    S_FULL,
    S_MISSING,
    S_NOOP,
    S_PARTIAL,
    classify_extra,
    generate,
)

BASELINE = {
    "summary": {
        "moonraker_version": "0.10.1.test",
        "moonraker_commit": "abc123def4567890",
        "endpoint_count": 4,
        "jsonrpc_method_count": 4,
        "notification_count": 2,
        "remote_method_count": 1,
    },
    "endpoints": [
        {"path": "/server/info", "request_types": ["GET"], "transports": ["HTTP", "WEBSOCKET"],
         "component": "application", "jsonrpc_methods": ["server.info"]},
        {"path": "/machine/reboot", "request_types": ["POST"], "transports": ["HTTP", "WEBSOCKET"],
         "component": "machine", "jsonrpc_methods": ["machine.reboot"]},
        {"path": "/server/analysis/status", "request_types": ["GET"], "transports": ["HTTP"],
         "component": "analysis", "jsonrpc_methods": ["server.analysis.status"]},
        {"path": "<dynamic>", "request_types": ["GET"], "transports": ["HTTP"],
         "component": "klippy_connection", "jsonrpc_methods": ["<dynamic>"]},
    ],
    "jsonrpc_methods": [
        {"method": "server.info", "transports": ["HTTP"], "component": "application"},
        {"method": "machine.reboot", "transports": ["HTTP"], "component": "machine"},
        {"method": "server.analysis.status", "transports": ["HTTP"], "component": "analysis"},
        {"method": "server.missing", "transports": ["HTTP"], "component": "server"},
    ],
    "notifications": [
        {"name": "notify_klippy_ready", "component": "klippy_connection"},
        {"name": "notify_status_update", "component": "klippy_connection"},
    ],
    "remote_methods": [
        {"name": "set_wled", "component": "wled"},
    ],
}

PHOBOS = {
    "endpoints": [
        {"path": "/server/info"},
        {"path": "/machine/reboot"},
        {"path": "/server/analysis/status"},
    ],
    # server.missing absent → ❌; plus two extras (a remote method + a printer.* proxy)
    "jsonrpc_methods": ["server.info", "machine.reboot", "server.analysis.status",
                        "set_wled", "printer.info"],
    "notifications": ["notify_klippy_ready", "notify_status_update"],
    "router_routes": [],
}


def test_generate_marks_status_and_deltas():
    md = generate(BASELINE, PHOBOS)
    # No-op delta for reboot.
    assert "machine.reboot" in md
    assert S_NOOP in md
    # Partial delta for analysis.
    assert S_PARTIAL in md
    # Missing method gets ❌ Missing.
    assert "`server.missing`" in md
    assert S_MISSING in md
    # Dynamic endpoint is not reported missing.
    assert "Dynamic endpoint registration" in md
    # Full + matches for the plain endpoint.
    assert S_FULL in md


def test_extension_classification():
    # set_wled is a baseline remote method (also exposed as JSON-RPC).
    assert "remote method" in classify_extra("set_wled", {"set_wled"})
    # printer.* is the is_remote proxied path.
    assert "is_remote" in classify_extra("printer.info", set())
    # anything else is a genuine phobos shim.
    assert "shim" in classify_extra("server.weird_internal", set())
    assert "Forge-X" in classify_extra("machine.timelapse.render", set())


def test_forge_x_extensions_are_not_classified_as_internal():
    dump = {**PHOBOS, "notifications": ["notify_timelapse_event"],
            "jsonrpc_methods": ["machine.timelapse.render"]}
    md = generate(BASELINE, dump)
    assert "| `notify_timelapse_event` | Forge-X timelapse extension |" in md
    assert "| `machine.timelapse.render` | Forge-X timelapse extension |" in md


def test_extensions_section_lists_extras():
    md = generate(BASELINE, PHOBOS)
    assert "beyond the static baseline" in md
    assert "`set_wled`" in md
    assert "`printer.info`" in md


def test_table_check_detects_stale(tmp_path):
    import json

    from api_scanner import __main__ as cli

    base = tmp_path / "baseline.json"
    base.write_text(json.dumps(BASELINE))
    dump = tmp_path / "dump.json"
    dump.write_text(json.dumps(PHOBOS))
    out = tmp_path / "API_COVERAGE.md"

    # Generate → writes the file, exit 0.
    rc = cli.main(["table", "--baseline", str(base), "--phobos", str(dump), "--output", str(out)])
    assert rc == 0
    assert out.is_file()
    # --check on the fresh file passes.
    rc = cli.main(["table", "--baseline", str(base), "--phobos", str(dump), "--output", str(out), "--check"])
    assert rc == 0
    # Corrupt the file → --check fails (exit 1).
    out.write_text("stale\n")
    rc = cli.main(["table", "--baseline", str(base), "--phobos", str(dump), "--output", str(out), "--check"])
    assert rc == 1


def test_no_crash_on_empty_inputs():
    md = generate({"summary": {}, "endpoints": [], "jsonrpc_methods": [],
                   "notifications": [], "remote_methods": []},
                  {"endpoints": [], "jsonrpc_methods": [], "notifications": []})
    assert "phobos API Coverage" in md
    assert "_Endpoints: 0 full, 0 partial, 0 no-op, 0 missing._" in md
    assert "## HTTP endpoints" in md
    assert "## JSON-RPC methods" in md
    assert "## Notifications" in md

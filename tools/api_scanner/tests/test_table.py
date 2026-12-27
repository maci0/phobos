"""Tests of the `table` subcommand, which makes the API coverage table."""

from __future__ import annotations

import random

import pytest

from api_scanner.table import (
    S_FULL,
    S_MISSING,
    S_NOOP,
    S_PARTIAL,
    classify_extra,
    generate,
    undocumented_unsent,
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
    # server.missing is not here, so its status is ❌. Two calls are not in the
    # baseline: a remote method and a printer.* call that goes to Klipper.
    "jsonrpc_methods": ["server.info", "machine.reboot", "server.analysis.status",
                        "set_wled", "printer.info"],
    "notifications": ["notify_klippy_ready", "notify_status_update"],
    "router_routes": [],
}


def test_generate_marks_status_and_deltas():
    md = generate(BASELINE, PHOBOS)
    # DELTAS lists reboot as partial (CLI rather than D-Bus logind).
    assert "machine.reboot" in md
    assert S_PARTIAL in md
    # A missing method has the status ❌ Missing.
    assert "`server.missing`" in md
    assert S_MISSING in md
    # A dynamic endpoint does not count as missing.
    assert "Dynamic endpoint registration" in md
    # An endpoint without an entry in DELTAS is Full.
    assert S_FULL in md
    # The no-op legend entry is always emitted.
    assert S_NOOP in md


def test_extension_classification():
    # set_wled is a remote method of the baseline and is also in JSON-RPC.
    assert "remote method" in classify_extra("set_wled", {"set_wled"})
    # printer.* is an is_remote endpoint that goes to Klipper.
    assert "is_remote" in classify_extra("printer.info", set())
    # Everything else exists only in phobos.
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


def write_source(root, names, files):
    """A phobos `src` directory with the notification `names` and `files`."""
    (root / "server").mkdir(parents=True)
    declared = "".join(f'    pub const {n} = "notify_{n}";\n' for n in names)
    (root / "server" / "notify.zig").write_text(
        f"pub const names = struct {{\n{declared}}};\n// names.{names[0]}\n"
    )
    for name, text in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    return root


def test_unsent_notification_needs_a_reason(tmp_path):
    names = ["sent", "only_tested", "only_testutil", "nowhere", "agent_event", "sudo_alert"]
    source = write_source(tmp_path / "src", names, {
        "components/a.zig": "test { _ = names.only_tested; }\n\n"
        'test "a" {\n    if (x) {\n    }\n    _ = names.only_tested;\n}\n\n'
        "fn b() void {\n    bus.emit(io, notify.names.sent, x);\n}\n",
        "testutil/server.zig": "const n = names.only_testutil;\n",
    })
    # sudo_alert has a reason in DELTAS. The agent_event entry says Full.
    assert undocumented_unsent(source) == [
        "notify_agent_event", "notify_nowhere", "notify_only_tested", "notify_only_testutil",
    ]


def test_unsent_check_refuses_a_registry_it_cannot_read(tmp_path):
    source = write_source(tmp_path / "src", ["a"], {})
    (source / "server" / "notify.zig").write_text("pub const names = .{};\n")
    with pytest.raises(ValueError, match="declares no notification"):
        undocumented_unsent(source)


def test_unsent_check_finds_every_name_in_random_sources(tmp_path):
    rng = random.Random(1234)
    noise = ["", "// comment\n", "const tested = 1;\n", "\u00fc\n", "names .x\n", '"names"\n']
    for case in range(100):
        names = [f"n{i}" for i in range(rng.randint(1, 8))]
        sent = {n for n in names if rng.random() < 0.5}
        files = {
            f"d{i}/{n}.zig": "".join(rng.sample([
                rng.choice(noise),
                f"fn f() void {{\n    x(names.{n});\n}}\n" if n in sent else "",
                f"test {{\n    _ = names.{rng.choice(names)};\n}}\n",
                f"test {{ _ = names.{rng.choice(names)}; }}\n",
            ], 4))
            for i, n in enumerate(names)
        }
        source = write_source(tmp_path / str(case), names, files)
        assert undocumented_unsent(source) == sorted(f"notify_{n}" for n in names if n not in sent)


def test_table_check_detects_stale(tmp_path):
    import json

    from api_scanner import __main__ as cli

    base = tmp_path / "baseline.json"
    base.write_text(json.dumps(BASELINE))
    dump = tmp_path / "dump.json"
    dump.write_text(json.dumps(PHOBOS))
    out = tmp_path / "API_COVERAGE.md"
    source = write_source(tmp_path / "src", ["klippy_ready"], {"a.zig": "names.klippy_ready"})
    paths = ["--baseline", str(base), "--phobos", str(dump), "--phobos-source", str(source),
             "--output", str(out)]

    # This writes the file and exits with 0.
    rc = cli.main(["table", *paths])
    assert rc == 0
    assert out.is_file()
    # --check accepts the new file.
    rc = cli.main(["table", *paths, "--check"])
    assert rc == 0
    # After a change in the file, --check exits with 1.
    out.write_text("stale\n")
    rc = cli.main(["table", *paths, "--check"])
    assert rc == 1
    # A notification that nobody sends is an error before the file is compared.
    cli.main(["table", *paths])
    (source / "a.zig").write_text("")
    assert cli.main(["table", *paths, "--check"]) == 1


def test_no_crash_on_empty_inputs():
    md = generate({"summary": {}, "endpoints": [], "jsonrpc_methods": [],
                   "notifications": [], "remote_methods": []},
                  {"endpoints": [], "jsonrpc_methods": [], "notifications": []})
    assert "phobos API Coverage" in md
    assert "_Endpoints: 0 full, 0 partial, 0 no-op, 0 missing._" in md
    assert "## HTTP endpoints" in md
    assert "## JSON-RPC methods" in md
    assert "## Notifications" in md

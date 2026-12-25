"""Unit tests of the comparison in conformance/replay.py."""

from __future__ import annotations

import socket
from typing import TYPE_CHECKING

import pytest

from conformance import capture, replay

if TYPE_CHECKING:
    from pathlib import Path
    from types import ModuleType


@pytest.mark.parametrize("method", ["machine.proc_stats", "server.database.list"])
def test_masked_result_does_not_match_an_error(method: str) -> None:
    golden = {"result": {"value": 1}}
    assert replay.responses_match(golden, {"result": {"value": 2}}, method)
    assert not replay.responses_match(
        golden, {"error": {"code": 500, "message": "failed"}}, method
    )


def test_unmasked_results_are_compared() -> None:
    golden = {"result": {"roots": ["a"]}}
    assert replay.responses_match(golden, {"result": {"roots": ["a"]}}, "x.y")
    assert not replay.responses_match(golden, {"result": {"roots": ["b"]}}, "x.y")


@pytest.mark.parametrize("module", [replay, capture])
def test_an_occupied_port_is_refused(module: ModuleType) -> None:
    with socket.socket() as other:
        other.bind(("127.0.0.1", 0))
        other.listen()
        with pytest.raises(RuntimeError, match="is not available"):
            module.require_free_port(other.getsockname()[1])


def test_replay_reports_a_phobos_that_exits_during_startup(tmp_path: Path) -> None:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    binary = tmp_path / "phobos"
    binary.write_text("#!/bin/sh\nexit 3\n")
    binary.chmod(0o755)
    with pytest.raises(RuntimeError, match="exited with status 3"):
        replay.PhobosRunner(binary, port, tmp_path).start()

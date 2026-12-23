"""Unit tests for the conformance replay comparison."""

from __future__ import annotations

import pytest

from conformance import replay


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

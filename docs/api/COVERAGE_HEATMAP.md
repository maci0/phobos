# API coverage and verification limits

The [per-call API table](API_COVERAGE.md) is generated from the Moonraker baseline, phobos API dump, and reviewed deltas in `tools/api_scanner/table.py`.

`tools/coverage.sh` checks endpoint, JSON-RPC, notification, and router name registration (including partial implementations). Passing does not prove response fidelity, notification timing, hardware control, load safety, or cross-target ABI (it rebuilds the default native target). Target-specific evidence lives in [BUILDS.md](../BUILDS.md).

![Recorded differences from Moonraker per component: 94 calls behave differently, 8 do nothing or are never sent, 194 have no recorded difference; authorization and machine have the most](coverage_heatmap.png)

The picture counts the statuses in the per-call table; it is not a completeness score. Redraw it when the table changes: `uv run --locked python -m tools.heatmap_png docs/api/API_COVERAGE.md docs/api/coverage_heatmap.png`.

Hand-assigned heatmap depth scores are retired; `tools/coverage_heatmap.py` is archival only. Track remaining gaps in [TODO.md](../../TODO.md), verified changes in [PROVENANCE.md](../PROVENANCE.md), and archived benchmarks/limits in [MEMORY.md](../MEMORY.md) and [PERFORMANCE.md](../PERFORMANCE.md). Physical drivers and the real Klippy bridge require target-hardware verification.

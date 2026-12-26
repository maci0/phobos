# API coverage and verification limits

The [per-call API table](API_COVERAGE.md) is generated from the Moonraker baseline, phobos `--dump-api`, and reviewed differences in `tools/api_scanner/table.py`, marking registration and partial/missing behavior per call.

![Recorded differences from Moonraker per component: 139 calls behave differently, 8 do nothing or are never sent, 149 have no recorded difference; authorization and database have the most](coverage_heatmap.png)

Counts table statuses only (not a completeness score). Redraw when the table changes:

```sh
uv run --locked python -m tools.heatmap_png docs/api/API_COVERAGE.md docs/api/coverage_heatmap.png
```

`tools/coverage_heatmap.py` is retired (reproduces old reports only; hand-assigned depth scores are retired).

## What the coverage gate proves

`tools/coverage.sh` checks registered endpoint, JSON-RPC method, notification, and router-route names on the native host target (including partial implementations). It does not prove response fidelity, notification timing, hardware control, load safety, or cross-target ABI (tracked per target in [BUILDS.md](../BUILDS.md)). Physical drivers and real-Klippy bridging require on-hardware verification.

## Where to look next

- [TODO.md](../../TODO.md): remaining differences and open work.
- [PROVENANCE.md](../PROVENANCE.md): verified changes and commands.
- [MEMORY.md](../MEMORY.md), [PERFORMANCE.md](../PERFORMANCE.md): measurements and limits.

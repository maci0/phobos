# API coverage and verification limits

The [per-call API table](API_COVERAGE.md) is generated from the Moonraker baseline,
the current phobos API dump, and the reviewed differences in
`tools/api_scanner/table.py`. It says for each call whether phobos registers it and
whether its behavior is partial or missing.

![Recorded differences from Moonraker per component: 139 calls behave differently, 8 do nothing or are never sent, 149 have no recorded difference; authorization and database have the most](coverage_heatmap.png)

The picture counts the statuses in that table. It is not a completeness score.
Redraw it when the table changes:

```sh
uv run --locked python -m tools.heatmap_png docs/api/API_COVERAGE.md docs/api/coverage_heatmap.png
```

`tools/coverage_heatmap.py` only reproduces old reports. The hand-assigned depth
scores that it prints are retired.

## What the coverage gate proves

`tools/coverage.sh` checks the names of endpoints, JSON-RPC methods, notifications
and router routes. When it passes, phobos registers every name, including names
whose implementation is partial. It does not prove response fidelity, notification
timing, hardware control or safety under load.

The gate builds only the default native target. Cross-compilation does not run a
target binary, and a matching set of names does not validate its ABI. The
[build matrix](../BUILDS.md) records compilation, execution and measurements
separately for each target.

The physical drivers and the bridge to the real Klippy need separate checks on their
target hardware, because local test doubles cannot prove those paths.

## Where to look next

- [TODO.md](../../TODO.md) lists the remaining differences.
- [PROVENANCE.md](../PROVENANCE.md) records verified changes and the commands used.
- [MEMORY.md](../MEMORY.md) and [PERFORMANCE.md](../PERFORMANCE.md) hold historical
  measurements and their limits.

"""Moonraker API-surface scanner.

Extracts Moonraker's HTTP/JSON-RPC/notification surface from its source tree
into a deterministic, diffable JSON artifact so phobos can track API drift when
the vendored Moonraker is bumped.
"""

# Re-exported via __all__ below, so no F401 noqa is needed (RUF100: the
# previous bare suppressions were stale once __all__ listed these names).
from .coverage import compute_coverage, format_missing, format_summary
from .differ import diff, has_drift, render
from .scanner import scan

__all__ = [
    "compute_coverage",
    "diff",
    "format_missing",
    "format_summary",
    "has_drift",
    "render",
    "scan",
]

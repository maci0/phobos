"""Find the API of Moonraker in its source code.

The scanner reads the source tree and writes all HTTP endpoints, JSON-RPC methods
and notifications to a JSON file. The same source always gives the same file, so
a diff shows what changed when Moonraker is updated.
"""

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

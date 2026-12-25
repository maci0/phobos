"""Print the resident memory of Python after it has imported a few standard modules."""

import asyncio
import json
import logging
import os
import resource
import sqlite3
import sys
from pathlib import Path


def main() -> None:
    # The documented numbers for a bare interpreter have these modules loaded.
    _modules = (asyncio, json, logging, sqlite3)
    version = sys.version.split()[0]
    proc_status = Path(f"/proc/{os.getpid()}/status")
    if proc_status.exists():
        status = proc_status.read_text(encoding="utf-8")
        rss = next(line for line in status.splitlines() if line.startswith("VmRSS:"))
        print(f"Python {version} stdlib baseline {rss}")
        return
    # macOS and BSD have no /proc. getrusage gives ru_maxrss in bytes on macOS
    # and in kilobytes elsewhere.
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if sys.platform == "darwin":
        rss = rss // 1024
    print(f"Python {version} stdlib baseline VmRSS: {rss} kB")


if __name__ == "__main__":
    main()

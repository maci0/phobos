"""Print resident memory after importing the standard-library baseline modules."""

import asyncio
import json
import logging
import os
import resource
import sqlite3
import sys
from pathlib import Path


def main() -> None:
    # Keep these modules loaded to match the documented interpreter baseline.
    _modules = (asyncio, json, logging, sqlite3)
    version = sys.version.split()[0]
    proc_status = Path(f"/proc/{os.getpid()}/status")
    if proc_status.exists():
        status = proc_status.read_text(encoding="utf-8")
        rss = next(line for line in status.splitlines() if line.startswith("VmRSS:"))
        print(f"Python {version} stdlib baseline {rss}")
        return
    # Non-Linux dev hosts (macOS/BSD) have no /proc; resource.getrusage
    # gives ru_maxrss in kilobytes on Linux and bytes on macOS/BSD.
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if sys.platform == "darwin":
        rss = rss // 1024
    print(f"Python {version} stdlib baseline VmRSS: {rss} kB")


if __name__ == "__main__":
    main()

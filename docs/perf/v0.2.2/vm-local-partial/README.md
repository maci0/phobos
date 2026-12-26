# First KVM attempt, incomplete study

Retains first-PC (Ryzen 9 9950X, Linux 7.2.10-1-cachyos) 30 complete populated-history trials (863,990/863,990 requests succeeded; published v0.2.2 vs pinned Moonraker; exclusive cores, 4 pinned FIFO vCPUs, 4 GiB locked RAM, guest loopback).

Empty-history capture filled the private 4 GiB disk before finishing (unmatched `BEGIN` kept in `host-events.json`, no result row; later second-PC study uses 16 GiB disk + 2 GiB free-space guard). Nonzero steal/scheduling delays remain recorded; excluded from active charts. `status.json` and `cleanup.json` record failure and host restoration; raw DBs/captures stay private.

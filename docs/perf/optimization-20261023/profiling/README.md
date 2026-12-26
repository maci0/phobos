# Ten profiling rounds

Diagnostic optimized builds with symbols and frame pointers (not release benchmarks): 997 Hz CPU samples over 20 s, fixed-arrival drivers, paired core-pinned runs without exclusive CPU partition or fixed frequency (3 alternating pairs, all results kept). Lower CPU/latency/RSS better; requested bytes/mmap != RSS; trial maxima are sampled.

`rounds.json` logs all 10 rounds; CPU summaries keep top 30 leaf/inclusive counts (inclusive overlap). Rejected regressions retained: direct SMP startup, initial SQL parser extension, generic Unicode substring search. Accepted: round 5 `scalar`, round 7 `exact`.

Round 8: default 50-conn cap returns HTTP 503 at 200/s (overload diagnostic, not timing trial); allocation stress used private 100-conn cap. Round 9 validates large WS replies (outbound TLS tested separately). Round 10 ran alongside a compiler (CPU attribution only). Rounds 8–10 justified no further code changes; unloaded optional components unprofiled.

All fixtures use private DBs and fake Klippy sockets (no hardware). Final uninstrumented release comparisons use isolated VMs and physical Forge-X; raw traces/logs/DBs stay in `.scratch/`.

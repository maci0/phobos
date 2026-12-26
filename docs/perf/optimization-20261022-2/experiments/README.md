# Earlier and rejected experiments

Preserves intermediate and negative runs (active charts use 64 KiB reader, standard startup allocator, and longer min-count VM trials; never pool across durations/collectors).

SIMD encoder CPU microbenchmarks (fixed inputs, 3 reps) are diagnostics only; ARM `ru_maxrss` is a rolling child max, not a valid per-variant RSS comparison. Parser pre-sizing/inlining gave no consistent gain (not merged); `firstTrue` was slower than mask/`ctz` on ARM.

Invalid FIFO/idle-poll and mixed-clock printer runs are harness failures, not daemon crashes (partial rows excluded). Private seeds, bodies, logs, binary captures, and per-request streams stay in `.scratch/` (identified by source JSON hashes); printer exports retain all per-trial CPU/RSS/latency/throughput/affinity stats.

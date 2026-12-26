# Memory footprint

RSS comparison of **phobos v0.16.0 (`db176e8`) vs Moonraker, measured 2026-12-26**. Programs, hashes, test data, and limits: [METHOD.md](perf/20261226-db176e8/METHOD.md); CPU/latency from the same runs: [PERFORMANCE.md](PERFORMANCE.md).

Figures are RSS in KiB (1,024 B); **lower is better**. RSS includes resident code and allocator-retained pages (not heap sum or private memory). Idle = median of 3 fresh-process trials `(min–max)`; load = peak sample across all workloads/repetitions (sampled every 250 ms idle, 100 ms under load — brief spikes may be missed).

## Printer

FlashForge Adventurer 5M (117,664 KiB RAM), Forge-X 1.4.2, Forge-X Moonraker on Python 3.11.10; identical minimal config, 169-job history, 64 KiB DB item; normal server stopped.

| Process | Median idle KiB ↓ (trial range) | Max sampled load KiB ↓ | Peak swap KiB ↓ |
| --- | ---: | ---: | ---: |
| phobos v0.16.0 (`db176e8`) | 4,088 (3,848–5,600) | 8,868 | 0 |
| Moonraker | 28,064 (27,876–29,584) | 32,828 | 5,408 |

![Memory on the printer: phobos v0.16.0 between 3.99 and 6.64 MiB, Moonraker between 26.9 and 28.0 MiB in HTTP loads plus swap, idle and under five loads](perf/20261226-db176e8/printer/memory.png)

phobos peaked at 8,868 KiB during `klippy-config-2` (280-object WS subscriptions peaked at 6,708 KiB; excluded from HTTP chart). Idle RSS is 1,508 KiB `RssAnon` + resident binary pages (0 KiB `RssFile` on tmpfs/squashfs; trial 1 was 5,600 KiB before reclaim, trials 2–3 settled at 3,848–4,088 KiB). Moonraker peaked at 32,828 KiB during subscriptions (HTTP peak 28,736 KiB) and swapped out 3,928 KiB idle (2,780–4,320 KiB) and up to 5,408 KiB under load (uncounted in RSS); phobos swapped 0. Available RAM stayed >24,156 KiB (Moonraker) vs >36,980 KiB (phobos).

With full Forge-X config, v0.14.8 used 6,108 KiB after startup, 9,476 KiB after uploads + 3 web UIs (peak 10,496 KiB).

## Warm-boot memory optimization

Warm-DB measurements (cached `misc/usb.ids`, `enable_moonlight: false`, `ReleaseFast` with hot/cold linker scripts) vs live AD5M production `v0.15.x` (`6,904 KiB` RSS / `7,680 KiB` HWM / `1,556 KiB` `RssAnon` / 11 threads) and 4-CPU VM baseline `0f1956d` (`6,076 KiB` RSS / `6,736 KiB` HWM / `1,260 KiB` `RssAnon` / 12 threads):

| Host / mode (`ReleaseFast`) | Idle RSS KiB ↓ | `RssAnon` KiB ↓ | Post-HTTP / 280-obj WS RSS KiB ↓ | Threads ↓ | Delta vs baseline |
| --- | ---: | ---: | ---: | ---: | ---: |
| AD5M printer (`sqlite`, live `/tmp/uds`) | 2,392 | 340 | 2,664 | 5 | -65.4% RSS (-78.1% anon) |
| AD5M printer (`file`, live `/tmp/uds`) | 1,932 | 232 | 2,204 | 5 | -72.0% RSS (-85.1% anon) |
| 4-CPU VM (`sqlite`, live stub) | 2,076 | 472 | 2,252 | 6 | -65.8% RSS (-62.5% anon) |
| 4-CPU VM (`file`, live stub) | 1,616 | 364 | 1,792 | 6 | -73.4% RSS (-71.1% anon) |

In alternating 3-trial cold-DB `e2e_bench.py` runs on the 4-CPU VM (cold DDL, live TLS `usb.ids` fetch, 18 workloads up to 16 clients and 280-object WS subscriptions), median idle RSS dropped `6,772 -> 3,848 KiB` (`-43.2%`), `ws-subscribe-280` dropped `9,920 -> 5,788 KiB`, peak HWM dropped `12,004 -> 8,120 KiB`, and stripped x86_64 binary size dropped `6,750 -> 5,566 KB` (`-17.5%`). Remaining idle floor is dominated by resident hot code/SQLite pages (~1.2–2.0 MiB), PIE relocations (`.rela.dyn` + `.data.rel.ro`, ~156 KiB on x86_64), and thread stacks.

## PC

4-CPU cloud VM, Moonraker `73e8d797660c` on Python 3.12.11, empty history, Klipper stub.

| Process | Median idle KiB ↓ (trial range) | Max sampled load KiB ↓ |
| --- | ---: | ---: |
| phobos v0.16.0 (`db176e8`) | 4,904 (4,900–4,984) | 9,316 |
| Moonraker | 55,592 (55,528–61,068) | 61,692 |

![Memory on the PC: phobos v0.16.0 between 4.79 and 8.80 MiB, Moonraker between 54.3 and 56.2 MiB, idle and under four loads](perf/20261226-db176e8/pc/memory.png)

## Earlier releases

On the same printer: v0.2.3 (2026-10-23) idled at 4,512 KiB vs Moonraker 37,536 KiB; v0.15.0 (2026-12-26) idled at 6,096 KiB vs Moonraker 36,608 KiB (PC: 6,088 vs 55,352 KiB). Archived trials: [October](perf/optimization-20261023/METHOD.md), [2026-12-25](perf/idle-20261225.json), [v0.15.0](perf/20261226-v0.15.0/METHOD.md).

## Allocation and ownership

### Allocator and SQLite

Release builds run `CompactAllocator` (`src/util/alloc.zig`: 4 KiB page buckets for 16–1024 B, direct `page_allocator` for >1024 B with a bounded 16-slot 64 KiB-step reuse cache capped at `512 KiB/block` / `2 MiB` total so bursts avoid repeated `mmap`/`munmap` minor page faults, purged via `util_alloc.purge()` after startup and initial Klippy handshake); Debug and test builds use `std.heap.SafeAllocator` / `std.testing.allocator`. Non-debug/non-test builds also wire `CompactAllocator` into SQLite via `SQLITE_CONFIG_MALLOC` (`src/store/sqlite_c.zig`), compile SQLite with `-DSQLITE_DEFAULT_LOOKASIDE=0,0`, `-DSQLITE_DEFAULT_CACHE_SIZE=-64`, `-DSQLITE_MAX_MMAP_SIZE=0`, and `-Oz` in `ReleaseFast`, run `PRAGMA temp_store=MEMORY` and `sqlite3_db_release_memory` after open, and skip DDL/`pragma_table_info` on warm-boot schema validation.

### Binary layout, startup, and lazy state

Release builds omit unwind tables (`-fno-unwind-tables`, `-fno-asynchronous-unwind-tables`) and release segfault/signal stacks (`.tbss` `256.5 KiB -> 572 B`), enable `-ffunction-sections`/`-fdata-sections`, replace monomorphized `std.mem.sort` sites with type-erased `src/util/sort.zig`, use zero-relocation comptime Base64 (`src/util/b64.zig`) and packed `Registry` descriptors (`src/server/registry.zig`), place CLI schema/help text in `.rodata.cold` (`src/util/cold.zig`), and order hot pages first on Linux x86_64/ARM via `src/linux-x86_64.ld` and `src/linux-arm.ld` (generated by `tools/perf_harness/gen_linker_script.py`).

All 33 core components share one `ComponentBundle` allocation (`src/app.zig`). `PanelDue`, `GcodeRingBuffer`, temperature `Series` (initial cap 16, growing up to `temp_capacity`), `server.config` response cache, `usb_ids` cache refresh, and the `announcements` timer worker allocate or spawn lazily; `announcements` folds notification delivery into its refresh timer thread.

### Replies from Klippy

Permanent 16 KiB reader buffer (`readWithHint` avoids per-frame realloc on large payloads). Raw JSON paths (`klippy-config`, `printer.objects.subscribe`) scan frames with 16-byte SIMD `src/json/raw_scan.zig` and forward/filter raw JSON bytes directly without building a `std.json.Value` DOM (`KlippyCtx.subscribeRaw` strips `configfile.{config,settings}` and empty objects in a single pass), while non-raw callers parse once into a dedicated arena, copy into the caller's allocator, and free the arena. Active HTTP keep-alive connections retain up to 512 KiB of arena capacity across requests. Initial 256 KiB reply test allocated 594,223 B (<2.5× + 4 KiB); a block-copying long-ASCII reader tightened the 256 KiB Klippy and SQLite JSON decode tests to <=2× + 4 KiB.

### Worker stacks

Background threads pass explicit stacks (`1 MiB` general workers, `64 KiB` `proc_stat`, `512 KiB` ephemeral startup announcements; large scratch buffers in `paneldue.zig` and `sensor_template.zig` allocate on the heap and free on return). Across 3 alternating pinned-core PC trials (non-VM, host THP unchanged), capping general worker stacks from 16 MiB to 1 MiB dropped median peak RSS 10,016 -> 5,952 KiB while CPU rose 1.020 -> 1.063 ms/req and p99 1.862 -> 1.917 ms; `smaps_rollup` showed 4,096 and 6,144 KiB anon huge pages in two old-stack runs vs 0 in new-stack runs (third pair had none and similar RSS).

### Status and console

Klippy stores 16 B per subscribed status field (<=4,096 fields: 136 KiB max, ~34 KiB for 1,500 fields; overflow treated as changed; freed on disconnect) so new subscriptions send other clients only diffs.

Console history reserves only requested entries (3 fields each) without copying the full ring; tests cap 1-entry requests at 8 KiB and 1,000-entry requests at 512 KiB (including arena growth), freeing cleanly on OOM. Allocation bounds only, not RSS.

### JSON output

Long valid UTF-8 strings serialize via a 1 KiB stack buffer, comptime-generated 896 B escape table, and SIMD unescaped-run scans (other options/invalid UTF-8 use stdlib). Status updates batch before per-client filtering (preserving connection refs, deadlines, auth, field selection).

### History

Migrated SQL histories without KV shadows read only the requested page via SQL `LIMIT`/`OFFSET` (10,000-job, 1-row test caps request allocation at <64 KiB). Mixed histories collect IDs up to page end and decode only the page; filtered limited lists read 64 jobs per batch; unlimited lists decode all. Temperature rings are fixed-size.

File backend still links SQLite, is unmeasured, and parses/rewrites whole namespaces per read/write (memory/time proportional to stored history).

## What these figures do not cover

`ReleaseFast` binaries are larger than `ReleaseSmall` and may hold more code in RAM; some RAM was traded for lower request CPU. Published studies for [v0.2.2](perf/v0.2.2/) and earlier remain unchanged. Figures do not cover active printing, uploads, long-running stability, or all ARM/AArch64 hardware.

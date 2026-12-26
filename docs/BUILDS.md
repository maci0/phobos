# Linux build profiles

`scripts/build-release.sh` builds static musl binaries with Zig 0.17.1 and `ReleaseFast` (v0.2.2 used `ReleaseSmall`, still selectable in direct Zig builds when size beats speed).

SQLite and libc are linked statically (no host glibc, musl, or dynamic loader required). Runtime compatibility still depends on CPU ISA, Linux kernel execution mode/interfaces, config, and device permissions.

## Profiles and minimum CPU features

| Profile | Zig target | Zig CPU | Minimum CPU and floating point |
| --- | --- | --- | --- |
| `armv6-hardfp` | `arm-linux-musleabihf` | `arm1176jzf_s` | ARM1176JZF-S ARMv6 + VFPv2; hardware FP args |
| `armv7-soft` | `arm-linux-musleabi` | `generic+has_v7+aclass+soft_float` | ARMv7-A; software FP, integer-register args; no FPU needed |
| `armv7-softfp-c` | `arm-linux-musleabi` | `generic+has_v7+aclass+vfp3` | ARMv7-A + VFPv3-D32; C uses hardware FP w/ integer args, Zig uses soft helpers |
| `armv7-hardfp` | `arm-linux-musleabihf` | `generic+has_v7+aclass+vfp3d16` | ARMv7-A + VFPv3-D16; hardware FP args; no NEON |
| `cortex-a7-hardfp` | `arm-linux-musleabihf` | `cortex_a7` | Cortex-A7 (NEON + VFPv4); Forge-X profile |
| `aarch64` | `aarch64-linux-musl` | `baseline` | Baseline AArch64 (FP + Advanced SIMD) |
| `x86_64` | `x86_64-linux-musl` | `baseline` | Baseline x86-64 (SSE2) |
| `ad5x-mipsel` | `mipsel-linux-musleabihf` | `mips32r5+fp64+nan2008` | Little-endian MIPS32r5, o32 hard float, FP64, NaN2008; experimental AD5X |

Generic ARMv7 profiles set `has_v7` and `aclass` separately because Zig 0.17's `v7a` implies NEON and VFPv3-D32.

ARM32 binaries require a 32-bit-capable Linux kernel (64-bit kernels need CPU/kernel AArch32 support); hardfp also requires kernel FPU context support. AArch64 requires a 64-bit kernel. Distro `armel` vs `armhf` naming does not matter for static binaries.

No minimum kernel version is guaranteed; release validation checks ELF/ABI only and does not execute foreign binaries or verify optional kernel interfaces. Real-hardware measurements with kernel versions: [PERFORMANCE.md](PERFORMANCE.md).

### What was verified

- **v0.2.3**: all 7 profiles passed ELF/ABI/static/checksum checks; native CI ran full suites + smoke tests on x86-64 and AArch64; all 5 ARM32 binaries ran inside Forge-X 1.4.2 chroot with real Klippy (262-object subscriptions, private Fluidd DB keys, dir capacity, history, advancing temperature stores) plus C/Zig FP probes; Cortex-A7 installed on printer ([verification.json](perf/optimization-20261023/verification.json)).
- **v0.16.0**: all 8 static profiles built, ELF/ABI/reproducibility/checksum verified, native-smoked on x86-64 and AArch64, and SLSA-attested in CI; Cortex-A7 and x86-64 benchmarked at `db176e8` vs Moonraker on printer and 4-CPU VM on 2026-12-26 ([PERFORMANCE.md](PERFORMANCE.md), [MEMORY.md](MEMORY.md)). Other models uncertified.
- **v0.15.0**: Cortex-A7 and x86-64 benchmarked vs Moonraker on printer and VM on 2026-12-26 ([v0.15.0 METHOD](perf/20261226-v0.15.0/METHOD.md)). Other models uncertified.
- **v0.2.1**: all 5 ARM32 binaries passed Forge-X 1.4.2 chroot smoke tests on Cortex-A7 / Linux 5.4.61 (startup, Klippy queries, SQLite history/FP checks, dir stats; [arm32-smoke-v0.2.1.json](perf/arm32-smoke-v0.2.1.json)). Running ARMv6 on ARMv7 does not certify native ARMv6; v0.2.1 AArch64 was ELF-checked only (native AArch64 CI is not a printer test).

## Soft, softfp and hardfp

Soft and softfp pass FP args in integer registers (base ABI); hardfp uses VFP registers. Static linkage decouples binary ABI from distro libraries.

`-Dsoftfp=true` applies to C code only (SQLite, both C shims, local-time C test fixture), passing `-mfloat-abi=softfp`. Accepts only little-endian `arm-linux-musleabi` with VFPv3-D32 and rejects `soft_float`. Zig code on `musleabi` still calls software helpers (`__aeabi_dadd`) while C uses VFP instructions (`VMOV`/`VADD.F64`).

`armv7-softfp-c` disables full LTO because Zig 0.17 full LTO moves C FP args to VFP registers while Zig callers keep base ABI; all other release profiles use full LTO.

Example C verification:

```sh
zig cc -target arm-linux-musleabi -mcpu=generic+has_v7+aclass+vfp3 \
  -mfloat-abi=softfp -O2 -S float_probe.c -o float_probe.s
```

Without `-mfloat-abi=softfp`, C emitted software helpers. Use `armv7-soft` without an FPU, or `armv7-hardfp` (needs only D16) as generic hardware profile.

## Build and validate artifacts

Requires Zig 0.17.1, Bash, GNU `readelf` (binutils), and `sha256sum` (or BSD `shasum -a 256`). Version comes from `build.zig.zon`.

On macOS, install binutils (`brew install binutils`) for `readelf`; the script auto-detects Homebrew `gtimeout`/`grealpath`/`greadelf` (warns and runs unbounded if `timeout` is missing; falls back cleanly without GNU `realpath -m`).

```sh
ZIG=/path/to/zig scripts/build-release.sh
ZIG=/path/to/zig scripts/build-release.sh armv7-soft armv7-softfp-c aarch64
scripts/build-release.sh --verify-only
```

Writes to `.scratch/release-v<version>/` (`--output DIR` must stay under `.scratch/`), isolating per-profile prefixes/logs in `profiles/<profile>/`. Verifies ELF32/64, machine, static linkage, ARM FP ABI/FPU and MIPS ISA/FP ABI, emits ELF reports, `profiles.tsv`, `SHA256SUMS`, and verifies checksums (partial builds rewrite manifests for the selection). `--verify-only` re-checks without compiling, running, or requiring `timeout`.

Env: `BUILD_JOBS` (default: all cores), `BUILD_TIMEOUT_SECONDS` (default: 600). Never publishes, deploys, runs QEMU, starts a server, or touches `zig-out/bin/phobos`.

| Profile | Asset name (`<version>` from `build.zig.zon`) |
| --- | --- |
| `armv6-hardfp` | `phobos-v<version>-armv6-linux-musleabihf` |
| `armv7-soft` | `phobos-v<version>-armv7-linux-musleabi-soft` |
| `armv7-softfp-c` | `phobos-v<version>-armv7-linux-musleabi-softfp-c` |
| `armv7-hardfp` | `phobos-v<version>-armv7-linux-musleabihf` |
| `cortex-a7-hardfp` | `phobos-v<version>-arm-linux-musleabihf` (legacy name) |
| `aarch64` | `phobos-v<version>-aarch64-linux-musl` |
| `x86_64` | `phobos-v<version>-x86_64-linux-musl` |
| `ad5x-mipsel` | `phobos-v<version>-mipsel-linux-musleabihf` |

Direct builds & option tests:

```sh
# Cortex-A7
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 \
  -Doptimize=ReleaseFast --prefix .scratch/cortex-a7

# Mixed C softfp
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabi -Dcpu=generic+has_v7+aclass+vfp3 \
  -Dsoftfp=true -Doptimize=ReleaseFast --prefix .scratch/armv7-softfp-c

# Build-option unit + fuzz tests
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target native-native-musl build.zig

# Optional C/Zig FP ABI hardware probe (same C flags/LTO as phobos; checks 4 double returns + 1 FP arg/return)
zig build --seed=0 --cache-dir .scratch/zig-cache float-abi-probe -Dtarget=arm-linux-musleabi \
  -Dcpu=generic+has_v7+aclass+vfp3 -Dsoftfp=true \
  -Doptimize=ReleaseFast --prefix .scratch/armv7-softfp-c
```

Run `.scratch/armv7-softfp-c/bin/float-abi-probe` only on matching target hardware (never build host); exit 0 + matching hex pairs = pass. Not built or run by default builds.

## AD5X MIPS

`ad5x-mipsel` matches BusyBox ELF ABI attributes in [Z-Mod 1.7.4 AD5X](https://github.com/ghzserg/zmod/releases/tag/1.7.4): little-endian MIPS32r5, o32, NaN2008, FP64 hard float, no MSA/extensions. Static musl (ignores `/lib/ld-linux-mipsn8.so.1`). Generic MIPS32r2 or legacy NaN does not match (`file`/ELF header report MIPS32r2; `readelf -A` shows MIPS32r5). Added in unpublished v0.4.0; first released in v0.4.1.

```sh
scripts/build-release.sh --output .scratch/ad5x-build ad5x-mipsel
scripts/build-release.sh --verify-only --output .scratch/ad5x-build ad5x-mipsel

# Direct Zig build
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=mipsel-linux-musleabihf -Dcpu=mips32r5+fp64+nan2008 \
  -Doptimize=ReleaseFast --prefix .scratch/ad5x-mips
```

Validates endianness, o32/NaN2008, MIPS32r5, FP64 hard float, absence of extensions, static linkage, and checksum; regression tests verify malformed ELFs (wrong endianness/NaN/FP ABI/ISA/MSA) are rejected. Shared serial code uses Linux baud bits because MIPS `termios` lacks speed fields.

Build/ABI checks do not certify AD5X hardware; `float-abi-probe` must pass on hardware first. Z-Mod gaps: [README](../README.md#try-on-a-z-mod-ad5m-printer). A MIPS build adds no Z-Mod profile and installs nothing.

## Board examples

Candidate profiles by CPU family (not a compatibility guarantee or recommendation):

| Host family | Candidate profile & kernel condition |
| --- | --- |
| Raspberry Pi 1, Zero, Zero W (ARM1176JZF-S) | `armv6-hardfp` (32-bit ARM kernel + VFP) |
| Early Raspberry Pi 2 (Cortex-A7) | `cortex-a7-hardfp` or `armv7-hardfp` (32-bit ARM kernel) |
| Later Pi 2, Pi 3, Zero 2 W (Cortex-A53) | `aarch64` (64-bit kernel) or `armv7-hardfp` (AArch32 enabled) |
| Pi 4, Pi 5 (Cortex-A72 / Cortex-A76) | `aarch64` (64-bit kernel) |
| BIGTREETECH CB1 / CB1 eMMC (Allwinner H616, Cortex-A53) | `aarch64` (64-bit kernel; verify board image) |
| x86-64 Linux | `x86_64` |
| FlashForge AD5X + Z-Mod | `ad5x-mipsel` (experimental; hardware/kernel/firmware unverified) |

Sources: [Raspberry Pi processors](https://www.raspberrypi.com/documentation/computers/processors.html), [BIGTREETECH CB1](https://github.com/bigtreetech/docs/blob/master/docs/CB1.md). [Klipper FAQ](https://www.klipper3d.org/FAQ.html#can-i-run-klipper-on-something-other-than-a-raspberry-pi-3) recommends Zero 2 W and Pi 3/4/5, advising against Pi 1/2/original Zero (too slow) and noting Klipper needs hardware double-precision FP on low-end hosts (a soft-float phobos does not change Klipper's requirement).

## Moonraker ZIP packages

`tools/release/prepare.py` wraps each verified binary into an unversioned `phobos-<target-suffix>.zip` (AD5M: `phobos-arm-linux-musleabihf.zip`) for native update manager. Version lives in the release URL and `release_info.json`, not the executable name.

Flat archive containing `phobos` (`0755`, byte-identical to raw binary), `release_info.json` (`project_owner`, `project_name`, `version`, `asset_name` — used to preserve arch on updates), `.version`, and `LICENSE`, with fixed timestamps/permissions. Combined `SHA256SUMS` covers raw binaries and ZIPs.

Unpack into a dedicated directory (e.g. `/data/phobos`, never `/data`, since Moonraker replaces the configured app directory on ZIP updates). Starting and boot integration are separate steps ([Forge-X installation guide](../README.md#run-on-a-forge-x-printer)).

# Linux build profiles

`scripts/build-release.sh` builds static musl binaries with Zig 0.17.1 and
`ReleaseFast`. The published v0.2.2 files used `ReleaseSmall`. You can still choose
`ReleaseSmall` in a direct Zig build when a small file matters more than speed.

SQLite and libc are inside the executable. It needs no glibc, no musl library and no
dynamic loader on the host. Whether a particular printer can run it still depends on the
CPU instructions, the execution mode and interfaces of the Linux kernel, the
configuration, and the device permissions.

## Profiles and minimum CPU features

| Profile | Zig target | Zig CPU | Minimum CPU and floating point |
| --- | --- | --- | --- |
| `armv6-hardfp` | `arm-linux-musleabihf` | `arm1176jzf_s` | ARM1176JZF-S class ARMv6 with VFPv2; hardware floating-point arguments |
| `armv7-soft` | `arm-linux-musleabi` | `generic+has_v7+aclass+soft_float` | ARMv7-A; software floating-point operations and integer-register arguments; no FPU requirement for phobos |
| `armv7-softfp-c` | `arm-linux-musleabi` | `generic+has_v7+aclass+vfp3` | ARMv7-A with VFPv3-D32; C uses hardware floating point with integer-register arguments, while Zig retains software helpers |
| `armv7-hardfp` | `arm-linux-musleabihf` | `generic+has_v7+aclass+vfp3d16` | ARMv7-A with VFPv3-D16; hardware floating-point arguments; no NEON requirement |
| `cortex-a7-hardfp` | `arm-linux-musleabihf` | `cortex_a7` | Cortex-A7 CPU features, including NEON and VFPv4; current Forge-X build profile |
| `aarch64` | `aarch64-linux-musl` | `baseline` | Baseline AArch64 with floating point and Advanced SIMD |
| `x86_64` | `x86_64-linux-musl` | `baseline` | Baseline x86-64, including SSE2 |
| `ad5x-mipsel` | `mipsel-linux-musleabihf` | `mips32r5+fp64+nan2008` | Little-endian MIPS32r5, o32 hard float, 64-bit FPU registers and NaN2008; experimental AD5X profile |

The generic ARMv7 profiles select the instruction set (`has_v7`) and the Application
profile (`aclass`) separately. The `v7a` feature of Zig 0.17 also adds NEON and VFPv3-D32,
which the software and D16 profiles do not require.

The ARM32 profiles need a Linux kernel that can run 32-bit ARM programs. The hardware
floating-point profiles also need kernel support for the FPU context. An AArch64 binary
needs an AArch64 kernel. A 64-bit kernel runs an ARM32 binary only when the CPU and the
kernel enable AArch32. Whether the distribution calls itself `armel` or `armhf` makes no
difference to these static executables.

This table does not promise a minimum kernel version. The build checks the ELF format and
the target. It does not run foreign binaries, and it does not prove that a board has every
optional kernel interface. Measurements on real hardware, with their exact kernels, are in
[PERFORMANCE.md](PERFORMANCE.md).

### What was verified

For v0.2.3, all seven release files passed the ELF, ABI, static-link and checksum checks.
CI ran the complete test suites and the smoke checks of the release files on native x86-64
and AArch64. All five ARM32 files ran inside the Forge-X 1.4.2 chroot with real Klippy,
full subscriptions to 262 objects, private Fluidd database keys, directory capacity,
history, and temperature stores that advanced. Separate C/Zig floating-point probes passed
for all five. The Cortex-A7 file was installed on the printer.
[Verification](perf/optimization-20261023/verification.json) records the hashes of the
files and what each check covers.

The [v0.2.3 benchmarks](PERFORMANCE.md) compare those binaries with Moonraker in two
isolated KVM studies and on a physical printer, on 2026-10-23. Scheduling delays are
recorded there. A fixed CPU frequency and zero steal time throughout were not established.
Other printer models are not certified.

For v0.2.1, all five ARM32 files passed the following checks inside the Forge-X 1.4.2 chroot
on Cortex-A7 with Linux 5.4.61: startup, object queries to real Klippy, comparisons of
SQLite history and floating-point values on a copied database, and directory statistics.
The [smoke record](perf/arm32-smoke-v0.2.1.json) has the exact hashes. The ARMv6 file ran on
ARMv7 there, which does not certify it on native ARMv6 hardware. The v0.2.1 AArch64 file was
built and its ELF format checked, but it was not run. The native AArch64 CI of today is a
separate check and not a test on a printer.

## Soft, softfp and hardfp

Soft and softfp use the ARM base calling convention, in which floating-point arguments
travel through integer registers. Hardfp uses VFP registers for them and is a different
ABI. Because the executable is static, its ABI does not depend on the libraries of the
installed distribution.

`-Dsoftfp=true` is an option for the C code only. It passes `-mfloat-abi=softfp` to SQLite,
to both C shims of phobos, and to the local-time C test fixture. It accepts only
little-endian `arm-linux-musleabi` with VFPv3-D32 and rejects `soft_float`. It does not
change how Zig compiles floating-point code: with the pinned compiler, Zig arithmetic for
`musleabi` still calls software helpers such as `__aeabi_dadd`, while the same arithmetic
in C uses VFP instructions.

The name `armv7-softfp-c` describes this mixture. It does not promise that every
floating-point operation uses the hardware, or that this profile is faster than the others.
The profile is built without full LTO. With Zig 0.17, full LTO moves the floating-point
arguments of C calls to VFP registers while the Zig callers keep the base calling
convention. The other release profiles use full LTO.

For example, `double add(double a, double b) { return a + b; }` compiled with these C flags
gives `VMOV` from integer registers, `VADD.F64`, and `VMOV` back:

```sh
zig cc -target arm-linux-musleabi -mcpu=generic+has_v7+aclass+vfp3 \
  -mfloat-abi=softfp -O2 -S float_probe.c -o float_probe.s
```

Without the explicit softfp flag, the tested C code used software helpers. The name of a CPU
feature alone does not tell you the floating-point mode. Use `armv7-soft` if the host has no
FPU. Use `armv7-hardfp` as the generic hardware profile, which needs only D16.

## Build and validate artifacts

You need a checkout, Zig 0.17.1, Bash, GNU `readelf` (binutils), and `sha256sum` (GNU
coreutils) or BSD `shasum -a 256`. The helper finds the checkout through `build.zig.zon` and
takes the version in the file names from there.

On macOS, install binutils first, for example with `brew install binutils`, because there is
no replacement for `readelf`. The helper also finds the names that Homebrew uses
(`gtimeout`, `grealpath`, `greadelf`), so you do not have to add `gnubin` to `PATH`. Without
`timeout` the builds run without a time limit, and the helper warns about it. `realpath -m`
exists only in the GNU version. Without it the helper creates the output directory and
resolves it, or starts from `$PWD` when there is no `realpath` or `grealpath`.

```sh
ZIG=/path/to/zig scripts/build-release.sh
ZIG=/path/to/zig scripts/build-release.sh armv7-soft armv7-softfp-c aarch64
scripts/build-release.sh --verify-only
```

The output goes to `.scratch/release-v<version>/`. Each profile has its own install prefix
and build log under `profiles/<profile>/`. `--output DIR` chooses another place, which must
be below the ignored `.scratch/` directory of this checkout.

The helper checks ELF32 or ELF64, the machine type, static linkage, the ARM floating-point
argument ABI and FPU requirements, and the MIPS instruction set and floating-point ABI of the
AD5X build. It writes ELF reports, `profiles.tsv` and `SHA256SUMS`, and then checks every
selected checksum. A build of selected profiles replaces the manifest with one for that
selection.

`--verify-only` repeats these checks and leaves the manifest as it is. It compiles and runs
nothing, so it does not look for `timeout`.

`BUILD_JOBS` limits the number of parallel compiler jobs. Without it, Zig uses all cores.
`BUILD_TIMEOUT_SECONDS` limits each build (default 600 seconds). The helper does not publish
or deploy anything, does not run QEMU, and starts no server. It does not change
`zig-out/bin/phobos`.

The file names follow the profile:

| Profile | Asset name (`<version>` comes from `build.zig.zon`) |
| --- | --- |
| `armv6-hardfp` | `phobos-v<version>-armv6-linux-musleabihf` |
| `armv7-soft` | `phobos-v<version>-armv7-linux-musleabi-soft` |
| `armv7-softfp-c` | `phobos-v<version>-armv7-linux-musleabi-softfp-c` |
| `armv7-hardfp` | `phobos-v<version>-armv7-linux-musleabihf` |
| `cortex-a7-hardfp` | `phobos-v<version>-arm-linux-musleabihf` (retained legacy filename) |
| `aarch64` | `phobos-v<version>-aarch64-linux-musl` |
| `x86_64` | `phobos-v<version>-x86_64-linux-musl` |
| `ad5x-mipsel` | `phobos-v<version>-mipsel-linux-musleabihf` |

The direct Cortex-A7 build is:

```sh
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 \
  -Doptimize=ReleaseFast --prefix .scratch/cortex-a7
```

The mixed C softfp build needs the extra option:

```sh
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=arm-linux-musleabi -Dcpu=generic+has_v7+aclass+vfp3 \
  -Dsoftfp=true -Doptimize=ReleaseFast --prefix .scratch/armv7-softfp-c
```

The checks of the build options have their own unit tests and bounded fuzz tests:

```sh
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target native-native-musl build.zig
```

There is also an optional probe that tests floating-point calls on real hardware. It uses
the same C flags and the same LTO rules as phobos. It compares four C `double` return values
and one call with a floating-point argument and result with the values that Zig sees. Build
it for the target:

```sh
zig build --seed=0 --cache-dir .scratch/zig-cache float-abi-probe -Dtarget=arm-linux-musleabi \
  -Dcpu=generic+has_v7+aclass+vfp3 -Dsoftfp=true \
  -Doptimize=ReleaseFast --prefix .scratch/armv7-softfp-c
```

Copy `.scratch/armv7-softfp-c/bin/float-abi-probe` to matching ARM hardware and run it there
without arguments. Do not run this ARM executable on the build host. Exit status 0 and
matching hex pairs mean that all five checks passed.

The build step never runs the probe, and a normal build of phobos does not build or install
it.

## AD5X MIPS

The `ad5x-mipsel` profile has the same ELF ABI attributes as the BusyBox binary in the
official [Z-Mod 1.7.4 AD5X archive](https://github.com/ghzserg/zmod/releases/tag/1.7.4). It
needs MIPS32r5, little-endian o32, NaN2008 and FP64 hard float, and no MSA or other
extension. phobos is a static musl binary and does not use the loader of the archive,
`/lib/ld-linux-mipsn8.so.1`. A generic MIPS32r2 build or one with legacy NaN is not this
profile. `file` and the ELF header call this family MIPS32r2. `readelf -A` shows the stricter
MIPS32r5 requirement in the MIPS ABI attributes.

```sh
scripts/build-release.sh --output .scratch/ad5x-build ad5x-mipsel
scripts/build-release.sh --verify-only --output .scratch/ad5x-build ad5x-mipsel
```

The file name ends in `mipsel-linux-musleabihf`. The profile was added in v0.4.0, which was
never published. v0.4.1 is the first release with a MIPS file next to the other profiles. A
build from source takes the version in its file name from `build.zig.zon`. The direct build
is:

```sh
zig build --seed=0 --cache-dir .scratch/zig-cache -Dtarget=mipsel-linux-musleabihf -Dcpu=mips32r5+fp64+nan2008 \
  -Doptimize=ReleaseFast --prefix .scratch/ad5x-mips
```

The helper checks the byte order, the o32 and NaN2008 flags, the MIPS32r5 instruction set,
the FP64 hard-float attributes, the absence of extensions, static linkage, and the checksum
of the finished file. Regression tests build real ELF files with a wrong byte order, NaN
mode, floating-point ABI, instruction set or MSA requirement, and the helper must reject
them. The serial code that all builds share uses the baud bits of Linux, because `termios` on
MIPS has no speed fields.

These checks cover the build and the ABI. They do not certify the AD5X hardware. You can build
the C/Zig floating-point probe with the same target and CPU arguments, but it must run on
matching hardware before anyone can say that the ABI works there. The print macros and
integration gaps of Z-Mod are described in the
[README](../README.md#try-on-a-z-mod-ad5m-printer). A MIPS binary does not add a compatibility
profile for Z-Mod. These commands do not install phobos on an AD5X or switch a printer over to
it.

## Board examples

The table maps processor families to profiles that you can try. It is not a list of
compatible printers and does not recommend an installation.

| Host family | Candidate profile and kernel condition |
| --- | --- |
| Raspberry Pi 1, original Zero and Zero W (ARM1176JZF-S) | `armv6-hardfp` with a 32-bit ARM kernel and VFP support |
| Early Raspberry Pi 2 (Cortex-A7) | `cortex-a7-hardfp` or `armv7-hardfp` with a 32-bit ARM kernel |
| Later Pi 2, Pi 3 and Zero 2 W (Cortex-A53 family) | `aarch64` with a 64-bit kernel; `armv7-hardfp` when AArch32 execution is enabled |
| Pi 4 and Pi 5 (Cortex-A72 and Cortex-A76) | `aarch64` with a 64-bit kernel |
| BIGTREETECH CB1 / CB1 eMMC (Allwinner H616, Cortex-A53) | `aarch64` with a 64-bit kernel; check the installed kernel and board image |
| x86-64 Linux hosts | `x86_64` |
| FlashForge AD5X with Z-Mod | `ad5x-mipsel`; experimental build, hardware/kernel execution and firmware integration unverified |

The processors are taken from the
[Raspberry Pi processor documentation](https://www.raspberrypi.com/documentation/computers/processors.html)
and [BIGTREETECH's CB1 specifications](https://github.com/bigtreetech/docs/blob/master/docs/CB1.md).
The [Klipper FAQ](https://www.klipper3d.org/FAQ.html#can-i-run-klipper-on-something-other-than-a-raspberry-pi-3)
recommends Zero 2 W and Pi 3/4/5. It advises against Pi 1, Pi 2 and the original Zero, because
they are too slow and prints can stall. Klipper also needs double-precision floating-point
hardware on low-end hosts. A phobos build with software floating point does not change what
Klipper needs.

## Moonraker ZIP packages

`tools/release/prepare.py` also puts each verified binary in a ZIP file for the native update
manager. Its name is `phobos-<target-suffix>.zip` and does not contain the version. For the
Adventurer 5M (Cortex-A7) it is `phobos-arm-linux-musleabihf.zip`. The version is in the
release URL and in `release_info.json`, and not in the name of the installed executable.

The archive has no subdirectories. It contains `phobos` (0755), `release_info.json`,
`.version`, and `LICENSE`. `release_info.json` has the fields `project_owner`, `project_name`,
`version`, and `asset_name`. phobos uses `asset_name` to pick the same architecture at the next
update. The bytes of the binary are the same as in the raw file. ZIP timestamps and permissions
are fixed, and the combined SHA256SUMS covers the raw files and the ZIP files.

Unpack the verified ZIP into a directory of its own, such as `/data/phobos`. Never use `/data`
itself, because Moonraker replaces the configured application directory during a ZIP update. The
optional updater entry for Forge-X uses that directory and an explicit asset name. Making
phobos the API server is a separate step. The
[Forge-X installation guide](../README.md#run-on-a-forge-x-printer) shows how to start the
installed binary inside the chroot and how to enable its boot service.

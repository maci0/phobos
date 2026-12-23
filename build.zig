const std = @import("std");
pub fn build(b: *std.Build) void {
    // phobos is a musl-only project: it links its (vendored) C dependencies
    // against Zig's bundled musl libc rather than the host's libc. We therefore
    // default the *native* target to the musl ABI. An explicit `-Dtarget=...`
    // (e.g. arm-linux-musleabihf) still overrides this default.
    const target = b.standardTargetOptions(.{
        .default_target = .{ .abi = .musl },
    });
    const optimize = b.standardOptimizeOption(.{});
    const softfp = b.option(bool, "softfp", "Use VFPv3 softfp in C sources; Zig keeps software floating point") orelse false;
    if (softfp) validateSoftfp(target.result) catch |err| std.process.fatal("-Dsoftfp: {s}", .{switch (err) {
        error.UnsupportedTarget => "requires little-endian arm-linux-musleabi",
        error.UnsupportedFloatFeatures => "requires VFPv3 with 32 registers and no soft_float CPU feature",
    }});
    const moonraker_version = b.option([]const u8, "moonraker_version", "Reported server software version") orelse "phobos";
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this text (substring match, same as `zig test --test-filter`)");

    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "moonraker_version", moonraker_version);
    build_opts.addOption([]const u8, "phobos_version", @import("build.zig.zon").version);

    // Strip debug info from the shipped binary in any release mode (smaller
    // on-disk binary; tests keep symbols for readable failure traces).
    // `-Dprofile` keeps symbols in a release build so perf/flamegraphs resolve
    // function names (see tools/perf_harness).
    const profile = b.option(bool, "profile", "Keep symbols in release builds for profiling") orelse false;
    const release = optimize != .debug and !profile;

    // phobos's DataStore is backed by the vendored SQLite amalgamation
    // (Moonraker `moonraker-sql.db`-compatible), compiled in + linked against
    // Zig's bundled musl libc. The pure-Zig atomic-rename file backend
    // (`store/file_store.zig`) is the dependency-free alternative.
    const mkmod = struct {
        fn f(bb: *std.Build, t: std.Build.ResolvedTarget, o: std.builtin.Optimize, opts: *std.Build.Step.Options, strip: bool, c_softfp: bool) *std.Build.Module {
            const m = bb.createModule(.{
                .root_source_file = bb.path("src/main.zig"),
                .target = t,
                .optimize = o,
                .link_libc = true,
                .strip = strip,
                // Explicit hardening (musl defaults already enable these;
                // pin them so a default change cannot silently drop
                // PIE/stack-protector from shipped binaries). Zig 0.17.1
                // rejects stack_protector on x86_64 targets, so only pin
                // it where supported (ARM); elsewhere leave the libc
                // default. Ceiling: if Zig gains x86 support, gate widens.
                .pic = true,
                .stack_protector = hasStackProtector(t.result),
                // Keep frame pointers when unstripped (profiling/tests) so perf's
                // frame-pointer call-graph unwinds cleanly for flamegraphs.
                .omit_frame_pointer = strip,
            });
            // Map the absolute checkout path out of C debug info (__FILE__,
            // assert paths) so a build from another directory is
            // byte-identical. Zig adds these itself only under --seed=0
            // (reproducible-build mode); make every build explicit.
            // SQLite gets them too: its C flags previously lacked any
            // prefix-map, so sqlite3.c __FILE__ paths (asserts) leaked
            // the checkout path into shipped binaries.
            const build_root = bb.root.root_dir.path orelse ".";
            const prefix_map = bb.allocator.print("-ffile-prefix-map={s}=/build", .{build_root}) catch @panic("OOM");
            const debug_prefix_map = bb.allocator.print("-fdebug-prefix-map={s}=/build", .{build_root}) catch @panic("OOM");
            addVendoredSqlite(bb, m, c_softfp, prefix_map, debug_prefix_map);
            const c_flags: []const []const u8 = if (c_softfp) &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", "-mfloat-abi=softfp", prefix_map, debug_prefix_map } else &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", prefix_map, debug_prefix_map };
            m.addCSourceFile(.{ .file = bb.path("src/disk_usage.c"), .flags = c_flags });
            m.addCSourceFile(.{ .file = bb.path("src/local_time.c"), .flags = c_flags });
            m.addOptions("build_options", opts);
            return m;
        }
    }.f;

    const exe = b.addExecutable(.{ .name = "phobos", .root_module = mkmod(b, target, optimize, build_opts, release, softfp) });
    // Link-time optimization in release: lets the linker drop unreachable code
    // across the Zig + vendored-C boundary and inline across objects (smaller
    // binary, tighter code). Skipped in Debug (slow, and we want fast iteration).
    // Pin PIE explicitly: module `pic=true` alone yields EXEC on some
    // musl targets (compiler default), DYN on others. `pie` is a
    // Compile-step field (no addExecutable option in 0.17.1), same
    // pattern as `lto` here.
    exe.pie = true;
    // Pin full RELRO explicitly: `link_z_relro=true` + `link_z_lazy=false`
    // maps to `-Wl,-z,relro,-z,now` (no lazy binding; BIND_NOW) so a Zig
    // default change cannot silently drop it from a plain `zig build`
    // (scripts/build-release.sh verifies GNU_RELRO+BIND_NOW post-hoc).
    // Ceiling: Zig 0.17.1 lld emits no GNU_RELRO segment on at least
    // x86_64-musl and MIPS even with this set (verified on a probe
    // build), so those targets rely on BIND_NOW only.
    exe.link_z_relro = true;
    exe.link_z_lazy = false;
    exe.lto = releaseLtoMode(optimize, softfp);
    b.installArtifact(exe);

    const build_root = b.root.root_dir.path orelse ".";
    const probe_prefix_map = b.allocator.print("-ffile-prefix-map={s}=/build", .{build_root}) catch @panic("OOM");
    const probe_debug_prefix_map = b.allocator.print("-fdebug-prefix-map={s}=/build", .{build_root}) catch @panic("OOM");
    const float_probe_module = b.createModule(.{
        .root_source_file = b.path("tests/fixtures/float_abi_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = release,
        .pic = true,
        .stack_protector = hasStackProtector(target.result),
    });
    float_probe_module.addCSourceFile(.{
        .file = b.path("tests/fixtures/float_abi_probe.c"),
        .flags = if (softfp) &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", "-mfloat-abi=softfp", probe_prefix_map, probe_debug_prefix_map } else &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", probe_prefix_map, probe_debug_prefix_map },
    });
    const float_probe = b.addExecutable(.{ .name = "float-abi-probe", .root_module = float_probe_module });
    float_probe.pie = true;
    float_probe.link_z_relro = true;
    float_probe.link_z_lazy = false;
    float_probe.lto = releaseLtoMode(optimize, softfp);
    // Named step (like local-time-probe below) so gates can compile this
    // artifact in the unoptimized edit-loop mode directly, instead of
    // only reaching it through the release matrix. Not a default
    // install: `zig build` alone still installs only `phobos`.
    b.step("float-abi-probe", "Build the C/Zig floating-point ABI runtime check (not installed by default)").dependOn(&b.addInstallArtifact(float_probe, .{}).step);

    const timezone_probe_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .pic = true, .stack_protector = hasStackProtector(target.result) });
    timezone_probe_module.addCSourceFiles(.{ .files = &.{ "src/local_time.c", "tests/fixtures/local_time_probe.c" }, .flags = if (softfp) &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", "-mfloat-abi=softfp", probe_prefix_map, probe_debug_prefix_map } else &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", probe_prefix_map, probe_debug_prefix_map } });
    const timezone_probe = b.addExecutable(.{ .name = "local-time-probe", .root_module = timezone_probe_module });
    // Pin PIE+LTO like the main executable and float probe: module pic=true
    // alone yields EXEC on some musl targets, so without this the probe
    // ships non-PIE on x86_64/musl and ships unoptimized in release.
    timezone_probe.pie = true;
    timezone_probe.link_z_relro = true;
    timezone_probe.link_z_lazy = false;
    timezone_probe.lto = releaseLtoMode(optimize, softfp);
    // Named build step (like float-abi-probe) so gates can compile this
    // artifact in the unoptimized edit-loop mode directly, instead of
    // only reaching it transitively through the test binary. Not a
    // default install: `zig build` alone still installs only `phobos`.
    b.step("local-time-probe", "Build the C local-time runtime probe (not installed by default)").dependOn(&b.addInstallArtifact(timezone_probe, .{}).step);
    const test_opts = b.addOptions();
    test_opts.addOption([]const u8, "moonraker_version", moonraker_version);
    test_opts.addOption([]const u8, "phobos_version", @import("build.zig.zon").version);
    test_opts.addOptionPath("local_time_probe", timezone_probe.getEmittedBin());
    // `zig build test --fuzz` runs the std.testing.fuzz harnesses in this
    // artifact with coverage-guided input.
    const unit = b.addTest(.{ .root_module = mkmod(b, target, optimize, test_opts, false, softfp), .filters = if (test_filter) |filter| &.{filter} else &.{} });
    // Compile-only twin of the test step over the same artifact
    // (incl. the local-time-probe path input), built but never run
    // or installed. Sharing `unit` (not a second addTest) avoids a
    // cold full recompile+relink of the whole module when a filter
    // makes the twin's key diverge. A caller needing a compile check
    // without spending the test run (and without overwriting
    // zig-out/) names this step; `test` stays the run-one-test path
    // on both sides of this split.
    b.step("test-check", "Compile the test binary without running it (installs nothing)").dependOn(&unit.step);
    // Graph-wide compile check for the unoptimized edit-loop mode:
    // depends on the default install (phobos) and every off-default
    // artifact's compile step (both probes, test binary) so a new
    // artifact joins by construction here instead of by a hand-kept
    // list in scripts/check.sh. Probe compile steps (not their
    // install wrappers) keep compile-all install-nothing beyond the
    // default deliverable under --prefix.
    const compile_all = b.step("compile-all", "Compile every artifact in the current mode (probes and test binary included)");
    compile_all.dependOn(b.getInstallStep());
    compile_all.dependOn(&float_probe.step);
    compile_all.dependOn(&timezone_probe.step);
    compile_all.dependOn(&unit.step);
    const run_unit = b.addRunArtifact(unit);
    if (test_filter != null) {
        // The filter is baked into the test binary at compile time, so
        // run the emitted binary once under a shell guard. The runner
        // always executes main's refAllDecls sentinel (main.test_0) even
        // when the filter matches nothing else, and exits 0 either way,
        // so a typoed single-test loop reads as a pass. Fail unless at
        // least one non-sentinel test line ran ("<n>/<total> ..." with
        // n>0 and a line that is not the sentinel).
        const guard = b.addSystemCommand(&.{
            "sh", "-c",
            "out=$(mktemp) || exit 1; trap 'rm -f \"$out\"' EXIT; " ++
                "\"$@\" --cache-dir=.scratch/zig-cache >\"$out\" 2>&1; rc=$?; cat \"$out\"; " ++
                "nonsentinel=$(grep -E '^[0-9]+/[0-9]+ ' \"$out\" | grep -vc 'main\\.test_0\\.\\.\\.' || true); test $rc -eq 0 && test ${nonsentinel:-0} -ge 1",
            "sh",
        });
        guard.addArtifactArg2(unit, .{});
        b.step("test", "Run unit tests").dependOn(&guard.step);
    } else {
        b.step("test", "Run unit tests").dependOn(&run_unit.step);
    }
    b.step("test-artifact", "Install test binary without running it").dependOn(&b.addInstallBinFile(unit.getEmittedBin(), "phobos-tests").step);
    // `zig build --help` is the discoverable entry point; surface the
    // checks contributors are told to run there instead of leaving them
    // to grep scripts. `fmt` is check-only (CI rejects unformatted code,
    // formatting stays an explicit edit); `check` shells out to the
    // same script CI runs rather than duplicating its steps here.
    const fmt_step = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--check", "build.zig", "build.zig.zon", "src", "tests", "examples", "tools", "conformance", "api" });
    b.step("fmt", "Check formatting (same file set as scripts/check.sh)").dependOn(&fmt_step.step);
    const check_step = b.addSystemCommand(&.{ "bash", "scripts/check.sh" });
    check_step.setEnvironmentVariable("ZIG", b.graph.zig_exe);
    b.step("check", "Run the full local CI gate (scripts/check.sh)").dependOn(&check_step.step);
}

/// Compile the vendored SQLite amalgamation into `module`. Built with
/// size/feature-reducing defines (no extension loading, no deprecated APIs, no
/// shared cache) to keep the static binary small — SQLite is the heaviest part
/// of the binary, so trim what phobos doesn't use. No -O flag: the module's
/// optimize mode applies, so ReleaseSmall builds SQLite for size (an -O2
/// override made the ReleaseSmall cortex_a7 binary 284,112 bytes larger).
fn addVendoredSqlite(b: *std.Build, module: *std.Build.Module, softfp: bool, prefix_map: []const u8, debug_prefix_map: []const u8) void {
    const flags = &[_][]const u8{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_DEFAULT_MEMSTATUS=0",
        "-DSQLITE_DQS=0",
        "-DSQLITE_OMIT_LOAD_EXTENSION",
        "-DSQLITE_OMIT_DEPRECATED",
        "-DSQLITE_OMIT_SHARED_CACHE",
        "-DSQLITE_OMIT_PROGRESS_CALLBACK",
        "-DSQLITE_OMIT_AUTOINIT",
        "-DSQLITE_USE_ALLOCA",
        "-DSQLITE_ENABLE_API_ARMOR",
        "-Wno-unused-parameter",
        "-D_FORTIFY_SOURCE=2",
    };
    module.addIncludePath(b.path("vendor/sqlite"));
    module.addCSourceFiles(.{
        .root = b.path("vendor/sqlite"),
        .files = &.{"sqlite3.c"},
        .flags = if (softfp) flags ++ &[_][]const u8{ "-mfloat-abi=softfp", prefix_map, debug_prefix_map } else flags ++ &[_][]const u8{ prefix_map, debug_prefix_map },
    });
}

/// Zig 0.17.1 stack-protector support: ARM targets accept it; x86_64
/// targets fail module creation with "selected target does not support
/// stack protection". Return null (libc default) elsewhere.
fn hasStackProtector(target: std.Target) ?bool {
    return switch (target.cpu.arch) {
        .arm, .aarch64 => true,
        else => null,
    };
}

fn validateSoftfp(target: std.Target) error{ UnsupportedTarget, UnsupportedFloatFeatures }!void {
    if (target.cpu.arch != .arm or target.os.tag != .linux or target.abi != .musleabi) return error.UnsupportedTarget;
    if (!target.cpu.hasAll(.arm, &.{ .vfp3, .d32 }) or target.cpu.has(.arm, .soft_float)) return error.UnsupportedFloatFeatures;
}

fn releaseLtoMode(optimize: std.builtin.Optimize, softfp: bool) std.zig.LtoMode {
    // Zig 0.17 full LTO changes C softfp calls to VFP registers while Zig keeps the base ABI.
    return if (optimize == .debug or softfp) .none else .full;
}

test "release LTO preserves the mixed C softfp calling convention" {
    for (std.enums.values(std.builtin.Optimize)) |optimize| {
        try std.testing.expectEqual(std.zig.LtoMode.none, releaseLtoMode(optimize, true));
        try std.testing.expectEqual(if (optimize == .debug) std.zig.LtoMode.none else .full, releaseLtoMode(optimize, false));
    }
}

test "fuzz release LTO policy keeps every mixed C softfp build out of LTO" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [1]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const softfp = bytes[0] & 1 != 0;
            const modes = std.enums.values(std.builtin.Optimize);
            const optimize = modes[bytes[0] % modes.len];
            switch (releaseLtoMode(optimize, softfp)) {
                .none => try std.testing.expect(softfp or optimize == .debug),
                .full => try std.testing.expect(!softfp and optimize != .debug),
                .thin => return error.UnexpectedThinLto,
            }
        }
    }.run, .{});
}

test "C softfp accepts VFPv3 soft ABI and rejects incompatible targets" {
    var target = @import("builtin").target;
    target.cpu = std.Target.arm.cpu.generic.toCpu(.arm);
    target.cpu.features = std.Target.arm.featureSet(&.{ .v7a, .vfp3, .d32 });
    target.os.tag = .linux;
    target.abi = .musleabi;
    try validateSoftfp(target);
    target.abi = .musleabihf;
    try std.testing.expectError(error.UnsupportedTarget, validateSoftfp(target));
    target.abi = .musleabi;
    target.cpu.arch = .aarch64;
    try std.testing.expectError(error.UnsupportedTarget, validateSoftfp(target));
    target.cpu.arch = .arm;
    target.cpu.features = std.Target.arm.featureSet(&.{ .v7a, .vfp3d16 });
    try std.testing.expectError(error.UnsupportedFloatFeatures, validateSoftfp(target));
    target.cpu.features = std.Target.arm.featureSet(&.{ .v7a, .soft_float });
    try std.testing.expectError(error.UnsupportedFloatFeatures, validateSoftfp(target));
}

test "hasStackProtector pins ARM only; x86_64 uses libc default" {
    var target = @import("builtin").target;
    target.cpu.arch = .arm;
    try std.testing.expectEqual(@as(?bool, true), hasStackProtector(target));
    target.cpu.arch = .aarch64;
    try std.testing.expectEqual(@as(?bool, true), hasStackProtector(target));
    target.cpu.arch = .x86_64;
    try std.testing.expectEqual(@as(?bool, null), hasStackProtector(target));
}

test "fuzz hasStackProtector: only ARM arches pin true" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [1]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var target = @import("builtin").target;
            const arches = [_]std.Target.Cpu.Arch{ .arm, .aarch64, .x86_64, .x86, .riscv64 };
            target.cpu.arch = arches[bytes[0] % arches.len];
            const got = hasStackProtector(target);
            if (target.cpu.arch == .arm or target.cpu.arch == .aarch64) {
                try std.testing.expectEqual(@as(?bool, true), got);
            } else {
                try std.testing.expectEqual(@as(?bool, null), got);
            }
        }
    }.run, .{});
}

test "fuzz C softfp validation accepts only the declared ARM ABI and FPU" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [8]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var target = @import("builtin").target;
            target.cpu = std.Target.arm.cpu.generic.toCpu(.arm);
            target.cpu.arch = if (bytes[0] & 1 == 0) .arm else .aarch64;
            target.os.tag = if (bytes[1] & 1 == 0) .linux else .windows;
            target.abi = if (bytes[2] & 1 == 0) .musleabi else .musleabihf;
            if (bytes[3] & 1 == 0) target.cpu.features.addFeature(@backingInt(std.Target.arm.Feature.vfp3));
            if (bytes[4] & 1 == 0) target.cpu.features.addFeature(@backingInt(std.Target.arm.Feature.d32));
            if (bytes[5] & 1 == 0) target.cpu.features.addFeature(@backingInt(std.Target.arm.Feature.soft_float));
            validateSoftfp(target) catch return;
            try std.testing.expectEqual(std.Target.Cpu.Arch.arm, target.cpu.arch);
            try std.testing.expectEqual(std.Target.Os.Tag.linux, target.os.tag);
            try std.testing.expectEqual(std.Target.Abi.musleabi, target.abi);
            try std.testing.expect(target.cpu.hasAll(.arm, &.{ .vfp3, .d32 }));
            try std.testing.expect(!target.cpu.has(.arm, .soft_float));
        }
    }.run, .{});
}

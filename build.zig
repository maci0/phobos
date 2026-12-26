const std = @import("std");
pub fn build(b: *std.Build) void {
    // Default native target to Zig's musl (incl. vendored C); `-Dtarget=...` overrides.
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

    // Strip debug info in release modes unless `-Dprofile` (keeps symbols for perf/flamegraphs; tests always keep).
    const profile = b.option(bool, "profile", "Keep symbols in release builds for profiling") orelse false;
    const release = optimize != .debug and !profile;

    // Default DataStore uses vendored SQLite (musl, Moonraker `moonraker-sql.db` compatible);
    // `store/file_store.zig` is a pure-Zig atomic-rename alternative.
    const mkmod = struct {
        fn f(bb: *std.Build, t: std.Build.ResolvedTarget, o: std.builtin.Optimize, opts: *std.Build.Step.Options, strip: bool, c_softfp: bool) *std.Build.Module {
            const m = bb.createModule(.{
                .root_source_file = bb.path("src/main.zig"),
                .target = t,
                .optimize = o,
                .link_libc = true,
                .strip = strip,
                .unwind_tables = if (strip) .none else null,
                // Pin PIE and stack protector explicitly (Zig 0.17.1 supports stack_protector on ARM only; see hasStackProtector).
                .pic = true,
                .stack_protector = hasStackProtector(t.result),
                // Tests and profiling builds keep the frame pointers, because
                // perf needs them for the call graph of a flamegraph.
                .omit_frame_pointer = strip,
            });
            // Strip checkout path from C debug/__FILE__/asserts (incl. sqlite3.c) for path-independent reproducible builds.
            const build_root = bb.root.root_dir.path orelse ".";
            const prefix_map = bb.allocator.print("-ffile-prefix-map={s}=/build", .{build_root}) catch @panic("OOM");
            const debug_prefix_map = bb.allocator.print("-fdebug-prefix-map={s}=/build", .{build_root}) catch @panic("OOM");
            addVendoredSqlite(bb, m, o, strip, c_softfp, prefix_map, debug_prefix_map);
            const c_flags: []const []const u8 = if (c_softfp)
                (if (strip)
                    &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables", "-mfloat-abi=softfp", prefix_map, debug_prefix_map }
                else
                    &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", "-mfloat-abi=softfp", prefix_map, debug_prefix_map })
            else
                (if (strip)
                    &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables", prefix_map, debug_prefix_map }
                else
                    &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", prefix_map, debug_prefix_map });
            m.addCSourceFile(.{ .file = bb.path("src/disk_usage.c"), .flags = c_flags });
            m.addCSourceFile(.{ .file = bb.path("src/local_time.c"), .flags = c_flags });
            m.addOptions("build_options", opts);
            return m;
        }
    }.f;

    const exe = b.addExecutable(.{ .name = "phobos", .root_module = mkmod(b, target, optimize, build_opts, release, softfp) });
    // `pic=true` alone still emits ET_EXEC on some musl targets; 0.17.1 sets `pie` post-init like `lto`.
    exe.pie = true;
    // Pin full RELRO (`-Wl,-z,relro,-z,now`, verified by scripts/build-release.sh).
    exe.link_z_relro = true;
    exe.link_z_lazy = false;
    // Cross-Zig/C LTO shrinks release binaries; disabled in Debug for build speed.
    exe.lto = releaseLtoMode(optimize, softfp);
    // Function/data sections enable LLD dead-section GC and hot/cold section ordering.
    if (release) {
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        if (optimize == .fast and target.result.os.tag == .linux) switch (target.result.cpu.arch) {
            .x86_64 => exe.setLinkerScript(b.path("src/linux-x86_64.ld")),
            .arm => exe.setLinkerScript(b.path("src/linux-arm.ld")),
            else => {},
        };
    }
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
    // Named step so checks can compile the probe in Debug; plain `zig build` installs `phobos` only.
    b.step("float-abi-probe", "Build the C/Zig floating-point ABI runtime check (not installed by default)").dependOn(&b.addInstallArtifact(float_probe, .{}).step);

    const timezone_probe_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .pic = true, .stack_protector = hasStackProtector(target.result) });
    timezone_probe_module.addCSourceFiles(.{ .files = &.{ "src/local_time.c", "tests/fixtures/local_time_probe.c" }, .flags = if (softfp) &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", "-mfloat-abi=softfp", probe_prefix_map, probe_debug_prefix_map } else &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-error=gcc-install-dir-libstdcxx", "-D_FORTIFY_SOURCE=2", probe_prefix_map, probe_debug_prefix_map } });
    const timezone_probe = b.addExecutable(.{ .name = "local-time-probe", .root_module = timezone_probe_module });
    // Match phobos/float-probe hardening (PIE on x86_64 musl, release LTO).
    timezone_probe.pie = true;
    timezone_probe.link_z_relro = true;
    timezone_probe.link_z_lazy = false;
    timezone_probe.lto = releaseLtoMode(optimize, softfp);
    // Named step for standalone Debug compilation in checks; not installed by default.
    b.step("local-time-probe", "Build the C local-time runtime probe (not installed by default)").dependOn(&b.addInstallArtifact(timezone_probe, .{}).step);
    const test_opts = b.addOptions();
    test_opts.addOption([]const u8, "moonraker_version", moonraker_version);
    test_opts.addOption([]const u8, "phobos_version", @import("build.zig.zon").version);
    test_opts.addOptionPath("local_time_probe", timezone_probe.getEmittedBin());
    // `zig build test --fuzz` runs the std.testing.fuzz tests of this binary with
    // input that is guided by coverage.
    const unit = b.addTest(.{ .root_module = mkmod(b, target, optimize, test_opts, false, softfp), .filters = if (test_filter) |filter| &.{filter} else &.{} });
    // Reuse `unit` (avoiding a second addTest cache key) to compile test binary with local-time-probe without running/installing.
    b.step("test-check", "Compile the test binary without running it (installs nothing)").dependOn(&unit.step);
    // Used by scripts/check.sh to compile all Debug artifacts (phobos, probes, test binary); installs only phobos.
    const compile_all = b.step("compile-all", "Compile every artifact in the current mode (probes and test binary included)");
    compile_all.dependOn(b.getInstallStep());
    compile_all.dependOn(&float_probe.step);
    compile_all.dependOn(&timezone_probe.step);
    compile_all.dependOn(&unit.step);
    const run_unit = b.addRunArtifact(unit);
    if (test_filter != null) {
        // `main.test_0` always runs even when `-Dtest-filter` matches nothing, exiting 0;
        // fail unless at least one non-`main.test_0` `<n>/<total> ...` line ran.
        const guard = b.addSystemCommand(&.{
            "sh", "-c",
            "out=$(mktemp) || exit 1; trap 'rm -f \"$out\"' EXIT; " ++
                "\"$@\" --cache-dir=.scratch/zig-cache >\"$out\" 2>&1; rc=$?; cat \"$out\"; " ++
                "nonsentinel=$(grep -aE '^[0-9]+/[0-9]+ ' \"$out\" | grep -avc 'main\\.test_0\\.\\.\\.' || true); test $rc -eq 0 && test ${nonsentinel:-0} -ge 1",
            "sh",
        });
        guard.addArtifactArg2(unit, .{});
        b.step("test", "Run unit tests").dependOn(&guard.step);
    } else {
        b.step("test", "Run unit tests").dependOn(&run_unit.step);
    }
    b.step("test-artifact", "Install test binary without running it").dependOn(&b.addInstallBinFile(unit.getEmittedBin(), "phobos-tests").step);
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("tools/perf_harness/bench_micro.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = release,
        .pic = true,
        .stack_protector = hasStackProtector(target.result),
        .omit_frame_pointer = release,
    });
    bench_mod.addImport("phobos", mkmod(b, target, optimize, build_opts, release, softfp));
    const bench_exe = b.addExecutable(.{ .name = "phobos-bench-micro", .root_module = bench_mod });
    bench_exe.pie = true;
    bench_exe.link_z_relro = true;
    bench_exe.link_z_lazy = false;
    bench_exe.lto = releaseLtoMode(optimize, softfp);
    b.step("bench-micro", "Build the standalone microbenchmark and 1->100B scaling binary").dependOn(&b.addInstallArtifact(bench_exe, .{}).step);

    // Expose `fmt` (check-only) and `check` (CI checks script) in `zig build --help`.
    const fmt_step = b.addSystemCommand(&.{ b.graph.zig_exe, "fmt", "--check", "build.zig", "build.zig.zon", "src", "tests", "examples", "tools", "conformance", "api" });
    b.step("fmt", "Check formatting (same file set as scripts/check.sh)").dependOn(&fmt_step.step);
    const check_step = b.addSystemCommand(&.{ "bash", "scripts/check.sh" });
    check_step.setEnvironmentVariable("ZIG", b.graph.zig_exe);
    b.step("check", "Run the checks of CI on this machine (scripts/check.sh)").dependOn(&check_step.step);
}

/// Compile vendored SQLite into `module`, omitting unused features (extensions, deprecated APIs, shared cache).
/// Use `-Oz` in ReleaseFast to cut cold SQLite `.text`; omit `-O` otherwise (`-O2` inflated cortex_a7 ReleaseSmall).
fn addVendoredSqlite(b: *std.Build, module: *std.Build.Module, optimize: std.builtin.Optimize, strip: bool, softfp: bool, prefix_map: []const u8, debug_prefix_map: []const u8) void {
    const base_flags = &[_][]const u8{
        "-DSQLITE_THREADSAFE=1",
        "-DSQLITE_DEFAULT_MEMSTATUS=0",
        "-DSQLITE_DEFAULT_LOOKASIDE=0,0",
        "-DSQLITE_DEFAULT_CACHE_SIZE=-64",
        "-DSQLITE_MAX_MMAP_SIZE=0",
        "-DSQLITE_DQS=0",
        "-DSQLITE_OMIT_LOAD_EXTENSION",
        "-DSQLITE_OMIT_DEPRECATED",
        "-DSQLITE_OMIT_SHARED_CACHE",
        "-DSQLITE_OMIT_PROGRESS_CALLBACK",
        "-DSQLITE_OMIT_AUTOINIT",
        "-DSQLITE_OMIT_UTF16",
        "-DSQLITE_OMIT_EXPLAIN",
        "-DSQLITE_OMIT_TRACE",
        "-DSQLITE_OMIT_COMPLETE",
        "-DSQLITE_OMIT_GET_TABLE",
        "-DSQLITE_OMIT_TCL_VARIABLE",
        "-DSQLITE_OMIT_INCRBLOB",
        "-DSQLITE_OMIT_DESERIALIZE",
        "-DSQLITE_OMIT_AUTOVACUUM",
        "-DSQLITE_OMIT_DATETIME_FUNCS",
        "-DSQLITE_OMIT_COMPILEOPTION_DIAGS",
        "-DSQLITE_OMIT_TRUNCATE_OPTIMIZATION",
        "-DSQLITE_LIKE_DOESNT_MATCH_BLOBS",
        "-DSQLITE_USE_ALLOCA",
        "-DSQLITE_ENABLE_API_ARMOR",
        "-Wno-unused-parameter",
        "-D_FORTIFY_SOURCE=2",
    };
    var flags: std.ArrayList([]const u8) = .empty;
    flags.appendSlice(b.allocator, base_flags) catch @panic("OOM");
    if (optimize == .fast) flags.append(b.allocator, "-Oz") catch @panic("OOM");
    if (strip) flags.appendSlice(b.allocator, &.{ "-fno-unwind-tables", "-fno-asynchronous-unwind-tables" }) catch @panic("OOM");
    if (softfp) flags.append(b.allocator, "-mfloat-abi=softfp") catch @panic("OOM");
    flags.appendSlice(b.allocator, &.{ prefix_map, debug_prefix_map }) catch @panic("OOM");
    module.addIncludePath(b.path("vendor/sqlite"));
    module.addCSourceFiles(.{
        .root = b.path("vendor/sqlite"),
        .files = &.{"sqlite3.c"},
        .flags = flags.items,
    });
}

/// Enable stack protector on ARM only; Zig 0.17.1 rejects it on x86_64 (null keeps libc default).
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
    // Zig 0.17 full LTO moves C softfp args to VFP registers while Zig keeps base ABI.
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

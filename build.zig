const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version stamped into the binary (default: 0.3.0)") orelse "0.3.0";
    const sanitize_thread = b.option(bool, "sanitize-thread", "Build the binary and tests with ThreadSanitizer") orelse false;
    const fuzz_target = b.option([]const u8, "fuzz-target", "Run only the fuzz test whose name contains this string");
    const test_filter = b.option([]const u8, "test-filter", "Run only unit tests whose name contains this string");

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    // Kernel module: embeddable core without TUI/frontends/CLI shells.
    const kernel_mod = b.addModule("jig-core", .{
        .root_source_file = b.path("src/kernel.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = sanitize_thread,
    });
    kernel_mod.addOptions("build_options", options);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = sanitize_thread,
    });
    mod.addOptions("build_options", options);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug and !sanitize_thread,
        .sanitize_thread = sanitize_thread,
    });
    exe_mod.addImport("jig", mod);
    const exe = b.addExecutable(.{ .name = "jig", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run jig").dependOn(&run_cmd.step);

    // Cross-target compile check that never overwrites zig-out/bin/jig.
    const check_exe = b.addExecutable(.{ .name = "jig-check", .root_module = exe_mod });
    const check_step = b.step("check", "Compile for the selected target without installing");
    check_step.dependOn(&check_exe.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = sanitize_thread,
    });
    test_mod.addOptions("build_options", options);
    const test_filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = test_mod, .filters = test_filters }));
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Kernel-only tests: proves the embeddable core compiles and passes without
    // any terminal, CLI, or HTTP frontend layered on top.
    const core_tests = b.addTest(.{ .name = "core-test", .root_module = kernel_mod });
    const run_core_tests = b.addRunArtifact(core_tests);
    const core_test_step = b.step("test-core", "Run kernel-only unit tests (no frontends or TUI)");
    core_test_step.dependOn(&run_core_tests.step);

    // Fuzz targets live in `src/fuzz.zig` with inline seeds. `zig build fuzz`
    // replays the seeds; `zig build fuzz --fuzz=N` searches N inputs per target.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = sanitize_thread,
    });
    fuzz_mod.addOptions("build_options", options);
    // Zig 0.17.1's self-hosted x86_64 backend records no fuzz coverage; LLVM is required.
    // Restrict the binary to `fuzz:` tests so imported modules' unit tests do not run here.
    const fuzz_filters: []const []const u8 = if (fuzz_target) |target_name|
        &.{target_name}
    else
        &.{"fuzz:"};
    const fuzz_tests = b.addTest(.{
        .name = "fuzz",
        .root_module = fuzz_mod,
        .filters = fuzz_filters,
        .use_llvm = true,
    });
    const run_fuzz = b.addRunArtifact(fuzz_tests);
    const fuzz_step = b.step("fuzz", "Replay fuzz seeds; pass --fuzz=N to search new inputs");
    fuzz_step.dependOn(&run_fuzz.step);

    // C ABI shared library for in-process embedding (include/jig.h).
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = true,
        .strip = optimize != .debug and !sanitize_thread,
        .sanitize_thread = sanitize_thread,
    });
    lib_mod.addOptions("build_options", options);
    const lib = b.addLibrary(.{ .name = "jig", .linkage = .dynamic, .root_module = lib_mod });
    const lib_step = b.step("lib", "Build libjig C ABI shared library and include/jig.h");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("include/jig.h"), "jig.h").step);

    // Architecture guard: layers, import closure, and SDK dependency rules.
    const arch_cmd = b.addSystemCommand(&.{ "python3", "scripts/check_arch.py" });
    arch_cmd.setCwd(b.path("."));
    const arch_step = b.step("arch", "Check architectural layer boundaries");
    arch_step.dependOn(&arch_cmd.step);
}

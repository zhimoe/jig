const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "Version stamped into the binary (default: 0.1.0)") orelse "0.1.0";

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addOptions("build_options", options);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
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
    });
    test_mod.addOptions("build_options", options);
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}

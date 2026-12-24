const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "zap-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run the end-to-end demo").dependOn(&run.step);

    const cli = b.addExecutable(.{
        .name = "zap",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(cli);

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    const tui_mod = b.createModule(.{
        .root_source_file = b.path("src/tui.zig"),
        .target = target,
        .optimize = optimize,
    });
    tui_mod.addImport("vaxis", vaxis.module("vaxis"));
    const tui = b.addExecutable(.{ .name = "zap-tui", .root_module = tui_mod });
    b.installArtifact(tui);
    const run_tui = b.addRunArtifact(tui);
    run_tui.step.dependOn(b.getInstallStep());
    b.step("tui", "Browse a live zap server in the terminal").dependOn(&run_tui.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.step("test", "Run unit and integration tests").dependOn(&b.addRunArtifact(tests).step);
}

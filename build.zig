const std = @import("std");
const Build = std.Build;

const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const scanner = Scanner.create(b, .{});
    const wayland = b.createModule(.{ .root_source_file = scanner.result });

    scanner.addCustomProtocol(b.path("protocols/river-window-management-v1.xml"));
    scanner.generate("river_window_manager_v1", 4);

    const exe = b.addExecutable(.{
        .name = "maximim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/maximim.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe.root_module.addImport("wayland", wayland);
    exe.linkLibC();
    exe.linkSystemLibrary("wayland-client");

    const run_exe = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the window manager.");
    run_step.dependOn(&run_exe.step);

    b.installArtifact(exe);
}

const std = @import("std");
const Build = std.Build;

const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const scanner = Scanner.create(b, .{});
    const wayland = b.createModule(.{ .root_source_file = scanner.result });

    scanner.addCustomProtocol(b.path("protocols/river-window-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocols/river-xkb-bindings-v1.xml"));
    scanner.generate("river_window_manager_v1", 4);
    scanner.generate("river_xkb_bindings_v1", 2);

    const xkbcommon = b.dependency("xkbcommon", .{});
    const xkbcommon_module = xkbcommon.module("xkbcommon");

    const exe = b.addExecutable(.{
        .name = "maximim",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/maximim.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe.root_module.addImport("wayland", wayland);
    exe.root_module.addImport("xkbcommon", xkbcommon_module);
    exe.linkLibC();
    exe.linkSystemLibrary("wayland-client");

    const launch_command = Build.Step.Run.create(b, "launch river");
    launch_command.addFileArg(b.path("external/river/zig-out/bin/river"));
    launch_command.addArg("-c");
    launch_command.addFileArg(exe.getEmittedBin());
    launch_command.step.dependOn(&exe.step);

    const run_step = b.step("run", "Run the window manager.");
    run_step.dependOn(&launch_command.step);

    b.installArtifact(exe);
}

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    if (target.result.os.tag != .macos) @panic("pluview currently requires macOS");

    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const clap = b.dependency("clap_zig", .{});
    app.addImport("clap", clap.module("clap_zig"));

    app.linkSystemLibrary("objc", .{});
    app.linkFramework("Foundation", .{});
    app.linkFramework("AppKit", .{ .needed = true });

    const exe = b.addExecutable(.{ .name = "pluview", .root_module = app });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run pluview").dependOn(&run.step);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = app }));
    b.step("test", "Run pluview tests").dependOn(&tests.step);
}

const std = @import("std");
const rc = @import("rc");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const clap = b.dependency("clap_zig", .{});
    app.addImport("clap", clap.module("clap_zig"));
    app.addAnonymousImport("build.zig.zon", .{
        .root_source_file = b.path("build.zig.zon"),
    });

    switch (target.result.os.tag) {
        .macos => {
            app.linkSystemLibrary("objc", .{});
            app.linkFramework("Foundation", .{});
            app.linkFramework("AppKit", .{ .needed = true });
        },
        .windows => {
            app.linkSystemLibrary("kernel32", .{});
            app.linkSystemLibrary("user32", .{});

            const resources: rc.Compiler = .init(b, b.dependency("rc", .{}), .{
                .target = target,
                .optimize = optimize,
                .rc_files = &.{},
                .manifest = .{
                    .file = b.path("src/platform/pluview.manifest"),
                    .for_dll = false,
                },
            });
            app.addObjectFile(resources.getObjectFile());
        },
        else => @panic("pluview requires macOS or Windows"),
    }

    const exe = b.addExecutable(.{
        .name = "pluview",
        .root_module = app,
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run pluview").dependOn(&run.step);

    const unit_tests = b.addTest(.{ .root_module = app });
    const tests = b.addRunArtifact(unit_tests);
    b.step("test", "Run pluview tests").dependOn(&tests.step);

    // Skip the lazy linter import at comptime when pluview is a dependency.
    if (@This() != @import("root").root) return;
    const lint = b.step("lint", "Lint Zig sources");
    const dependency = b.dependencyStep(lint, "zlinter", .{ .optimize = .safe }) orelse return;
    const zlinter = b.lazyImport(@This(), "zlinter") orelse return;
    var linter = zlinter.builder(b, dependency);
    linter.addRule(.{ .builtin = .field_naming }, .{
        .error_field_min_len = .off,
        .error_field_max_len = .off,
        .enum_field_min_len = .off,
        .enum_field_max_len = .off,
        .struct_field_min_len = .off,
        .struct_field_max_len = .off,
        .union_field_min_len = .off,
        .union_field_max_len = .off,
    });
    linter.addRule(.{ .builtin = .file_naming }, .{});
    linter.addRule(.{ .builtin = .function_naming }, .{ .exclude_export = true });
    linter.addRule(.{ .builtin = .no_comment_out_code }, .{});
    linter.addRule(.{ .builtin = .no_deprecated }, .{});
    linter.addRule(.{ .builtin = .no_empty_block }, .{});
    linter.addRule(.{ .builtin = .no_global_vars }, .{});
    linter.addRule(.{ .builtin = .no_hidden_allocations }, .{});
    linter.addRule(.{ .builtin = .no_literal_only_bool_expression }, .{});
    linter.addRule(.{ .builtin = .no_orelse_unreachable }, .{});
    linter.addRule(.{ .builtin = .no_swallow_error }, .{
        .detect_catch_unreachable = .off,
        .detect_else_unreachable = .off,
    });
    linter.addRule(.{ .builtin = .no_todo }, .{});
    linter.addRule(.{ .builtin = .no_unsafe_undefined }, .{});
    linter.addRule(.{ .builtin = .no_unused }, .{});
    linter.addRule(.{ .builtin = .require_braces }, .{});
    linter.addRule(.{ .builtin = .require_exhaustive_enum_switch }, .{});
    linter.addRule(.{ .builtin = .require_fmt }, .{});
    linter.addRule(.{ .builtin = .require_labeled_continue }, .{});
    linter.addRule(.{ .builtin = .switch_case_ordering }, .{});
    lint.dependOn(linter.build());
}

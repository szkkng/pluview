const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");

/// CLAP needs the bundle path. The loader needs the executable inside it.
/// The result borrows the input path for files or an autoreleased string for bundles.
pub fn executablePath(io: std.Io, path: [:0]const u8) ![*:0]const u8 {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind == .file) return path;
    if (stat.kind != .directory) return error.InvalidPluginPath;

    const dir = objc.fromUtf8(path) orelse return error.InvalidPluginPath;
    const bundle = objc.msg(?objc.Id, objc.class("NSBundle"), "bundleWithPath:", .{dir}) orelse return error.InvalidBundle;
    const executable = objc.msg(?objc.Id, bundle, "executablePath", .{}) orelse return error.InvalidBundle;
    return objc.msg([*:0]const u8, executable, "fileSystemRepresentation", .{});
}

test "use the executable named in Info.plist even when the bundle name differs" {
    const pool = objc.pushPool();
    defer objc.popPool(pool);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, "Effect.clap/Contents/MacOS");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "Effect.clap/Contents/Info.plist",
        .data =
        \\<plist version="1.0"><dict>
        \\<key>CFBundleExecutable</key><string>Engine</string>
        \\</dict></plist>
        ,
    });
    const file = "Effect.clap/Contents/MacOS/Engine";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = "", .flags = .{ .permissions = .executable_file } });

    const path = try tmp.dir.realPathFileAlloc(testing.io, "Effect.clap", testing.allocator);
    defer testing.allocator.free(path);

    const executable = std.mem.span(try executablePath(testing.io, path));
    try testing.expectStringEndsWith(executable, file);
    try testing.expectEqualStrings(executable, std.mem.span(try executablePath(testing.io, executable)));
}

test "reject an empty bundle" {
    const pool = objc.pushPool();
    defer objc.popPool(pool);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, "Empty.clap");
    const path = try tmp.dir.realPathFileAlloc(testing.io, "Empty.clap", testing.allocator);
    defer testing.allocator.free(path);
    try testing.expectError(error.InvalidBundle, executablePath(testing.io, path));
}

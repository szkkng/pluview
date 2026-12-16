const std = @import("std");
const testing = std.testing;
const objc = @import("objc.zig");
const nil: ?objc.Id = null;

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

/// Run on the main thread. Closing the window returns control to the caller.
pub fn run(title: [*:0]const u8) !void {
    const app = application();
    const regular: isize = 0;
    if (objc.msg(objc.Bool, app, "setActivationPolicy:", .{regular}) == objc.no) return error.AppKitInitFailed;

    const window = try createWindow(title);
    defer objc.release(window);

    const cls = try objc.subclass("NSWindowController", "PluviewDelegate", &.{
        .{ .selector = "applicationDidFinishLaunching:", .implementation = &applicationDidFinishLaunching, .types = "v@:@" },
        .{ .selector = "windowWillClose:", .implementation = &windowWillClose, .types = "v@:@" },
    });
    const allocated = objc.msg(objc.Id, cls, "alloc", .{});
    const delegate = objc.msg(?objc.Id, allocated, "initWithWindow:", .{window}) orelse return error.AppKitInitFailed;
    defer objc.release(delegate);

    objc.msg(void, app, "setDelegate:", .{delegate});
    defer objc.msg(void, app, "setDelegate:", .{nil});
    objc.msg(void, window, "setDelegate:", .{delegate});
    defer objc.msg(void, window, "setDelegate:", .{nil});

    objc.msg(void, app, "run", .{});
    std.debug.print("AppKit event loop stopped.\n", .{});
}

fn application() objc.Id {
    return objc.msg(objc.Id, objc.class("NSApplication"), "sharedApplication", .{});
}

const Rect = extern struct {
    origin: extern struct { x: f64 = 0, y: f64 = 0 } = .{},
    size: extern struct { width: f64, height: f64 },
};

fn createWindow(title: [*:0]const u8) !objc.Id {
    const name = objc.fromUtf8(title) orelse return error.InvalidString;
    const bounds = Rect{ .size = .{ .width = 480, .height = 300 } };
    const style: usize = 1 | 2 | 4; // Titled, closable, miniaturizable.
    const buffered: usize = 2;
    const allocated = objc.msg(objc.Id, objc.class("NSWindow"), "alloc", .{});
    const window = objc.msg(?objc.Id, allocated, "initWithContentRect:styleMask:backing:defer:", .{
        bounds, style, buffered, objc.no,
    }) orelse return error.WindowCreationFailed;
    objc.msg(void, window, "setTitle:", .{name});
    return window;
}

fn applicationDidFinishLaunching(self: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    const window = objc.msg(objc.Id, self, "window", .{});
    objc.msg(void, window, "center", .{});
    objc.msg(void, window, "makeKeyAndOrderFront:", .{nil});
    objc.msg(void, application(), "activateIgnoringOtherApps:", .{objc.yes});
}

fn windowWillClose(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    objc.msg(void, application(), "stop:", .{nil});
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

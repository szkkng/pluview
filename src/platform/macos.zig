const std = @import("std");
const testing = std.testing;
const dispatch = std.c.dispatch;
const gui = @import("clap").ext.gui;
const Host = @import("../Host.zig");
const Plugin = @import("../Plugin.zig");
const objc = @import("objc.zig");
const nil: ?objc.Id = null;

/// For files, returns `path` itself.
/// For bundles, the result is valid until the current autorelease pool drains.
pub fn executablePath(io: std.Io, path: [:0]const u8) ![*:0]const u8 {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    if (stat.kind == .file) return path;
    if (stat.kind != .directory) return error.InvalidPluginPath;

    const dir = objc.fromUtf8(path) orelse return error.InvalidPluginPath;
    const bundle = objc.msg(?objc.Id, objc.class("NSBundle"), "bundleWithPath:", .{dir}) orelse return error.InvalidBundle;
    const executable = objc.msg(?objc.Id, bundle, "executablePath", .{}) orelse return error.InvalidBundle;
    return objc.msg([*:0]const u8, executable, "fileSystemRepresentation", .{});
}

pub const MainThreadWaker = struct {
    source: dispatch.source_t,

    pub fn init() !MainThreadWaker {
        const source = dispatch.source_create(
            dispatch.SOURCE_TYPE_DATA_OR,
            0,
            .none,
            dispatch.get_main_queue(),
        ) orelse return error.DispatchSourceCreationFailed;

        return .{ .source = source };
    }

    pub fn deinit(self: MainThreadWaker) void {
        // Startup can fail before `run` activates the source.
        // Releasing the last reference to an inactive source is undefined behavior.
        self.source.as_object().activate();
        self.source.cancel();
        self.source.as_object().release();
    }

    pub fn wake(self: MainThreadWaker) void {
        self.source.merge_data(1);
    }
};

const UpdateContext = struct {
    host: *Host,
    plugin: *const Plugin,

    fn perform(context: ?*anyopaque) callconv(.c) void {
        const self: *const UpdateContext = @ptrCast(@alignCast(context.?));
        const pool = objc.pushPool();
        defer objc.popPool(pool);
        self.host.update(self.plugin.instance);
    }
};

/// Call on the main thread. Returns when the preview window closes.
pub fn run(plugin: *const Plugin, host: *Host) !void {
    const app = application();
    const regular: isize = 0;
    if (objc.msg(objc.Bool, app, "setActivationPolicy:", .{regular}) == objc.no) return error.AppKitInitFailed;

    const editor = try plugin.createEditor(gui.window_api.cocoa);
    const window = createWindow(plugin.descriptor.name, editor.width, editor.height) catch |err| {
        editor.destroy();
        return err;
    };
    // The window's content view must outlive the editor.
    defer objc.release(window);
    defer editor.destroy();

    objc.msg(void, window, "center", .{});
    const view = objc.msg(?objc.Id, window, "contentView", .{}) orelse return error.NoContentView;
    try editor.show(&.{ .api = gui.window_api.cocoa, .specific = .{ .cocoa = view } });
    defer editor.hide();

    const cls = try objc.subclass("NSWindowController", "PluviewDelegate", &.{
        .{
            .selector = "applicationDidFinishLaunching:",
            .implementation = &applicationDidFinishLaunching,
            .types = "v@:@",
        },
        .{
            .selector = "windowWillClose:",
            .implementation = &windowWillClose,
            .types = "v@:@",
        },
    });
    const allocated = objc.msg(objc.Id, cls, "alloc", .{});
    const delegate = objc.msg(?objc.Id, allocated, "initWithWindow:", .{window}) orelse return error.AppKitInitFailed;
    defer objc.release(delegate);

    objc.msg(void, app, "setDelegate:", .{delegate});
    defer objc.msg(void, app, "setDelegate:", .{nil});
    objc.msg(void, window, "setDelegate:", .{delegate});
    defer objc.msg(void, window, "setDelegate:", .{nil});

    var context: UpdateContext = .{ .host = host, .plugin = plugin };
    const source = host.waker.source;
    source.as_object().set_context(&context);
    source.set_event_handler(UpdateContext.perform);
    source.as_object().activate();
    defer source.cancel();

    objc.msg(void, app, "run", .{});
}

fn application() objc.Id {
    return objc.msg(objc.Id, objc.class("NSApplication"), "sharedApplication", .{});
}

const Rect = extern struct {
    origin: extern struct { x: f64 = 0, y: f64 = 0 } = .{},
    size: extern struct { width: f64, height: f64 },
};

fn createWindow(title: [*:0]const u8, width: u32, height: u32) !objc.Id {
    const name = objc.fromUtf8(title) orelse return error.InvalidString;
    const bounds = Rect{ .size = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) } };
    const style: usize = 1 | 2 | 4; // Titled, closable, miniaturizable.
    const buffered: usize = 2;
    const allocated = objc.msg(objc.Id, objc.class("NSWindow"), "alloc", .{});
    const window = objc.msg(
        ?objc.Id,
        allocated,
        "initWithContentRect:styleMask:backing:defer:",
        .{ bounds, style, buffered, objc.no },
    ) orelse return error.WindowCreationFailed;
    objc.msg(void, window, "setTitle:", .{name});
    return window;
}

fn applicationDidFinishLaunching(self: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    const window = objc.msg(objc.Id, self, "window", .{});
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

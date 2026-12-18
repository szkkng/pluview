const std = @import("std");
const testing = std.testing;
const dispatch = std.c.dispatch;
const clap = @import("clap");
const gui = clap.ext.gui;
const Host = @import("../Host.zig");
const Plugin = @import("../Plugin.zig");
const state = @import("../state.zig");
const objc = @import("objc.zig");
const nil: ?objc.Id = null;

pub const libraryLoadError = std.c.dlerror;

pub const App = struct {
    pool: objc.Id,

    pub fn init() App {
        return .{ .pool = objc.pushPool() };
    }

    pub fn deinit(self: App) void {
        objc.popPool(self.pool);
    }
};

pub fn loadEntry(io: std.Io, path: [:0]const u8) !*const clap.PluginEntry {
    return loadExecutable(try executablePath(io, path));
}

fn loadExecutable(executable: [*:0]const u8) !*const clap.PluginEntry {
    // AppKit may still reference plugin classes after teardown or a failed load.
    // Keep the library loaded until process exit.
    var lib = std.DynLib.openZ(executable) catch return error.LibraryLoadFailed;
    return lib.lookup(*const clap.PluginEntry, "clap_entry") orelse error.NoClapEntry;
}

/// For files, returns `path` itself.
/// For bundles, the result is valid until the current autorelease pool drains.
fn executablePath(io: std.Io, path: [:0]const u8) ![*:0]const u8 {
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
        ) orelse return error.DispatchSourceCreateFailed;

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
    editor: *Plugin.Editor,
    window: objc.Id,

    fn onWake(context: ?*anyopaque) callconv(.c) void {
        const self: *const UpdateContext = @ptrCast(@alignCast(context.?));
        const pool = objc.pushPool();
        defer objc.popPool(pool);
        self.host.update(self.editor.plugin);
        if (self.host.isEditorClosed()) return stop();

        const size = self.host.takePendingSize() orelse return;
        resize(context.?, size.width, size.height);
    }

    fn resize(context: *anyopaque, width: u32, height: u32) void {
        const self: *const UpdateContext = @ptrCast(@alignCast(context));
        if (width == self.editor.width and height == self.editor.height) return;

        self.editor.width = width;
        self.editor.height = height;
        objc.msg(void, self.window, "setContentSize:", .{contentSize(self.editor)});
    }
};

pub const Session = struct {
    plugin: *const Plugin,
    host: *Host,
    pool: objc.Id,

    pub fn init(plugin: *const Plugin, host: *Host) Session {
        return .{
            .plugin = plugin,
            .host = host,
            // Drain the pool before destroying the plugin. Autoreleased
            // objects may still reference it in dealloc.
            .pool = objc.pushPool(),
        };
    }

    pub fn deinit(self: Session) void {
        objc.popPool(self.pool);
    }

    /// Returns null if the editor closes during startup.
    pub fn run(self: Session, previous: ?state.Position) !?state.Position {
        const plugin = self.plugin;
        const host = self.host;
        const app = application();
        const regular: isize = 0;
        if (objc.msg(objc.Bool, app, "setActivationPolicy:", .{regular}) == objc.no) return error.AppKitInitFailed;

        const sigint = try SignalHandler.init(.INT);
        defer sigint.deinit();
        const sigterm = try SignalHandler.init(.TERM);
        defer sigterm.deinit();

        var editor = try plugin.createEditor(gui.window_api.cocoa);
        const window = createWindow(plugin.descriptor.name, contentSize(&editor)) catch |err| {
            editor.destroy();
            return err;
        };
        // The window's content view must outlive the editor.
        defer objc.release(window);
        defer editor.destroy();
        if (host.isEditorClosed()) return null;

        var context: UpdateContext = .{ .host = host, .editor = &editor, .window = window };
        host.resize_handler = .{ .context = &context, .apply = UpdateContext.resize };
        defer host.resize_handler = null;

        placeWindow(window, previous);
        const view = objc.msg(?objc.Id, window, "contentView", .{}) orelse return error.NoContentView;
        try editor.setParent(&.{ .api = gui.window_api.cocoa, .specific = .{ .cocoa = view } });
        if (host.isEditorClosed()) return null;
        try editor.show();
        if (host.isEditorClosed()) return null;
        defer if (!host.isEditorClosed()) editor.hide();

        const delegate = try createDelegate(window);
        defer objc.release(delegate);

        objc.msg(void, app, "setDelegate:", .{delegate});
        defer objc.msg(void, app, "setDelegate:", .{nil});
        objc.msg(void, window, "setDelegate:", .{delegate});
        defer objc.msg(void, window, "setDelegate:", .{nil});

        const menu = createMainMenu();
        defer objc.release(menu);

        objc.msg(void, app, "setMainMenu:", .{menu});
        defer objc.msg(void, app, "setMainMenu:", .{nil});

        const source = host.waker.source;
        source.as_object().set_context(&context);
        source.set_event_handler(UpdateContext.onWake);
        source.as_object().activate();
        defer source.cancel();

        objc.msg(void, app, "run", .{});
        const frame = objc.msg(Rect, window, "frame", .{});
        return .{
            .x = @intFromFloat(@round(frame.origin.x)),
            .y = @intFromFloat(@round(frame.origin.y + frame.size.height)),
        };
    }
};

fn application() objc.Id {
    return objc.msg(objc.Id, objc.class("NSApplication"), "sharedApplication", .{});
}

const Point = extern struct { x: f64 = 0, y: f64 = 0 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point = .{}, size: Size };

fn placeWindow(window: objc.Id, previous: ?state.Position) void {
    if (previous) |position| {
        const size = objc.msg(Rect, window, "frame", .{}).size;
        const screens = objc.msg(objc.Id, objc.class("NSScreen"), "screens", .{});
        const count = objc.msg(usize, screens, "count", .{});
        for (0..count) |index| {
            const screen = objc.msg(objc.Id, screens, "objectAtIndex:", .{index});
            const visible = objc.msg(Rect, screen, "visibleFrame", .{});
            const point = fitPosition(position, size, visible) orelse continue;
            objc.msg(void, window, "setFrameTopLeftPoint:", .{point});
            return;
        }
    }
    objc.msg(void, window, "center", .{});
}

// AppKit's screen coordinates increase upwards. Keep the title bar accessible
// even when the restored editor has grown beyond the available space.
fn fitPosition(position: state.Position, size: Size, visible: Rect) ?Point {
    const x: f64 = @floatFromInt(position.x);
    const y: f64 = @floatFromInt(position.y);
    const right = visible.origin.x + visible.size.width;
    const top = visible.origin.y + visible.size.height;
    if (x < visible.origin.x or x >= right or y <= visible.origin.y or y > top) return null;
    return .{
        .x = @max(visible.origin.x, @min(x, right - size.width)),
        .y = @min(top, @max(y, visible.origin.y + size.height)),
    };
}

fn contentSize(editor: *const Plugin.Editor) Size {
    return .{ .width = @floatFromInt(editor.width), .height = @floatFromInt(editor.height) };
}

fn createWindow(title: [*:0]const u8, size: Size) !objc.Id {
    const name = objc.fromUtf8(title) orelse return error.InvalidString;
    const content_rect = Rect{ .size = size };
    const style: usize = 1 | 2 | 4; // Titled, closable, miniaturizable.
    const buffered: usize = 2;
    const allocated = objc.msg(objc.Id, objc.class("NSWindow"), "alloc", .{});
    const window = objc.msg(
        ?objc.Id,
        allocated,
        "initWithContentRect:styleMask:backing:defer:",
        .{ content_rect, style, buffered, objc.no },
    ) orelse return error.WindowCreateFailed;
    objc.msg(void, window, "setTitle:", .{name});
    return window;
}

fn createDelegate(window: objc.Id) !objc.Id {
    const cls = try objc.subclass("NSWindowController", "PluviewDelegate", &.{
        .{
            .selector = "applicationDidFinishLaunching:",
            .implementation = &applicationDidFinishLaunching,
            .types = "v@:@",
        },
        .{
            .selector = "applicationShouldTerminate:",
            .implementation = &applicationShouldTerminate,
            .types = "Q@:@",
        },
        .{
            .selector = "windowWillClose:",
            .implementation = &windowWillClose,
            .types = "v@:@",
        },
    });
    const allocated = objc.msg(objc.Id, cls, "alloc", .{});
    return objc.msg(?objc.Id, allocated, "initWithWindow:", .{window}) orelse error.AppKitInitFailed;
}

fn createMainMenu() objc.Id {
    const menu = objc.msg(objc.Id, objc.class("NSMenu"), "new", .{});

    const app_menu = objc.msg(objc.Id, objc.class("NSMenu"), "new", .{});
    defer objc.release(app_menu);
    _ = addMenuItem(app_menu, "Hide pluview", objc.sel("hide:"), "h");
    _ = addMenuItem(app_menu, "Quit pluview", objc.sel("terminate:"), "q");
    objc.msg(void, addMenuItem(menu, "", null, ""), "setSubmenu:", .{app_menu});

    const window_menu = objc.msg(objc.Id, objc.class("NSMenu"), "new", .{});
    defer objc.release(window_menu);
    objc.msg(void, window_menu, "setTitle:", .{objc.fromUtf8("Window").?});
    _ = addMenuItem(window_menu, "Close", objc.sel("performClose:"), "w");
    _ = addMenuItem(window_menu, "Minimize", objc.sel("performMiniaturize:"), "m");
    objc.msg(void, addMenuItem(menu, "Window", null, ""), "setSubmenu:", .{window_menu});

    return menu;
}

fn addMenuItem(menu: objc.Id, title: [*:0]const u8, action: ?objc.Sel, key: [*:0]const u8) objc.Id {
    return objc.msg(objc.Id, menu, "addItemWithTitle:action:keyEquivalent:", .{
        objc.fromUtf8(title).?, action, objc.fromUtf8(key).?,
    });
}

fn applicationDidFinishLaunching(self: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    const window = objc.msg(objc.Id, self, "window", .{});
    objc.msg(void, window, "makeKeyAndOrderFront:", .{nil});
    objc.msg(void, application(), "activateIgnoringOtherApps:", .{objc.yes});
}

fn windowWillClose(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) void {
    stop();
}

fn applicationShouldTerminate(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) usize {
    stop();
    return 0; // NSTerminateCancel lets run return through Zig's defers.
}

fn stop() void {
    const app = application();
    objc.msg(void, app, "stop:", .{nil});

    // Outside event dispatch, AppKit needs another event to leave its run loop.
    const application_defined: usize = 15;
    const event = objc.msg(
        ?objc.Id,
        objc.class("NSEvent"),
        "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:",
        .{ application_defined, Point{}, @as(usize, 0), @as(f64, 0), @as(isize, 0), nil, @as(i16, 0), @as(isize, 0), @as(isize, 0) },
    ) orelse return;
    objc.msg(void, app, "postEvent:atStart:", .{ event, objc.yes });
}

const SignalHandler = struct {
    source: dispatch.source_t,
    signal: std.posix.SIG,
    previous: std.posix.Sigaction,

    fn init(signal: std.posix.SIG) !SignalHandler {
        const source = dispatch.source_create(
            dispatch.SOURCE_TYPE_SIGNAL,
            @backingInt(signal),
            .none,
            dispatch.get_main_queue(),
        ) orelse return error.DispatchSourceCreateFailed;

        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(signal, &.{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = 0,
            .flags = 0,
        }, &previous);
        source.set_event_handler(struct {
            fn f(_: ?*anyopaque) callconv(.c) void {
                stop();
            }
        }.f);
        source.as_object().activate();
        return .{ .source = source, .signal = signal, .previous = previous };
    }

    fn deinit(self: SignalHandler) void {
        self.source.cancel();
        self.source.as_object().release();
        std.posix.sigaction(self.signal, &self.previous, null);
    }
};

test "restore on a secondary screen and keep a larger editor visible" {
    const screen: Rect = .{
        .origin = .{ .x = -1200, .y = 20 },
        .size = .{ .width = 1200, .height = 800 },
    };
    const size: Size = .{ .width = 400, .height = 300 };
    try testing.expectEqual(Point{ .x = -960, .y = 800 }, fitPosition(.{ .x = -960, .y = 800 }, size, screen).?);
    try testing.expectEqual(Point{ .x = -400, .y = 320 }, fitPosition(.{ .x = -90, .y = 190 }, size, screen).?);
    try testing.expect(fitPosition(.{ .x = 10, .y = 400 }, size, screen) == null);
    const large: Size = .{ .width = 1600, .height = 1000 };
    try testing.expectEqual(Point{ .x = -1200, .y = 820 }, fitPosition(.{ .x = -400, .y = 500 }, large, screen).?);
}

test "reject a loadable library without clap_entry" {
    try testing.expectError(error.NoClapEntry, loadExecutable("/usr/lib/libSystem.B.dylib"));
}

test "use the executable named in Info.plist even when the bundle name differs" {
    const app = App.init();
    defer app.deinit();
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
    const app = App.init();
    defer app.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(testing.io, "Empty.clap");
    const path = try tmp.dir.realPathFileAlloc(testing.io, "Empty.clap", testing.allocator);
    defer testing.allocator.free(path);
    try testing.expectError(error.InvalidBundle, loadEntry(testing.io, path));
}

const std = @import("std");
const testing = std.testing;
const dispatch = std.c.dispatch;
const clap = @import("clap");
const gui = clap.ext.gui;
const geometry = @import("../geometry.zig");
const Position = geometry.Position;
const Size = geometry.Size;
const objc = @import("objc.zig");
const nil: ?objc.Id = null;

pub const App = AutoreleasePool;

// Drain this pool before destroying the plugin. Autoreleased objects
// may still reference it in dealloc.
pub const PluginScope = AutoreleasePool;

const AutoreleasePool = struct {
    pool: objc.Id,

    pub fn init() @This() {
        return .{ .pool = objc.pushPool() };
    }

    pub fn deinit(self: @This()) void {
        objc.popPool(self.pool);
    }
};

pub fn loadEntry(io: std.Io, path: [:0]const u8, diagnostic: *std.Io.Writer) !*const clap.PluginEntry {
    return loadExecutable(try executablePath(io, path), diagnostic);
}

fn loadExecutable(executable: [*:0]const u8, diagnostic: *std.Io.Writer) !*const clap.PluginEntry {
    // AppKit may still reference plugin classes after teardown or a failed load.
    // Keep the library loaded until process exit.
    var lib = std.DynLib.openZ(executable) catch {
        if (std.c.dlerror()) |message| try diagnostic.writeAll(std.mem.span(message));
        return error.LibraryLoadFailed;
    };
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

pub const EventLoop = struct {
    app: objc.Id,
    sigint: SignalHandler,
    sigterm: SignalHandler,

    pub fn init() !EventLoop {
        const app = application();
        const regular: isize = 0;
        if (objc.msg(objc.Bool, app, "setActivationPolicy:", .{regular}) == objc.no) return error.AppKitInitFailed;

        const sigint = try SignalHandler.init(.INT);
        errdefer sigint.deinit();
        return .{ .app = app, .sigint = sigint, .sigterm = try SignalHandler.init(.TERM) };
    }

    pub fn deinit(self: EventLoop) void {
        self.sigterm.deinit();
        self.sigint.deinit();
    }

    pub fn run(
        self: *const EventLoop,
        parent: *const Window,
        waker: MainThreadWaker,
        context: anytype,
        comptime onWake: fn (@TypeOf(context)) void,
        comptime onScale: fn (@TypeOf(context), f64) Size,
    ) !void {
        _ = onScale;

        const app = self.app;
        const window = parent.handle;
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

        const source = waker.source;
        source.as_object().set_context(context);
        source.set_event_handler(struct {
            fn f(raw: ?*anyopaque) callconv(.c) void {
                const pool = AutoreleasePool.init();
                defer pool.deinit();
                onWake(@ptrCast(@alignCast(raw.?)));
            }
        }.f);
        source.as_object().activate();
        defer source.cancel();

        objc.msg(void, app, "run", .{});
    }

    pub fn stop() void {
        const app = application();
        objc.msg(void, app, "stop:", .{nil});

        // Outside event dispatch, AppKit needs another event to leave its run loop.
        const application_defined: usize = 15;
        const event = objc.msg(
            ?objc.Id,
            objc.class("NSEvent"),
            "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:",
            .{ application_defined, NSPoint{}, @as(usize, 0), @as(f64, 0), @as(isize, 0), nil, @as(i16, 0), @as(isize, 0), @as(isize, 0) },
        ) orelse return;
        objc.msg(void, app, "postEvent:atStart:", .{ event, objc.yes });
    }
};

fn application() objc.Id {
    return objc.msg(objc.Id, objc.class("NSApplication"), "sharedApplication", .{});
}

const NSPoint = extern struct { x: f64 = 0, y: f64 = 0 };

const NSSize = extern struct {
    width: f64,
    height: f64,

    fn init(width: u32, height: u32) NSSize {
        return .{ .width = @floatFromInt(width), .height = @floatFromInt(height) };
    }
};

const NSRect = extern struct { origin: NSPoint = .{}, size: NSSize };

pub const Window = struct {
    handle: objc.Id,
    previous: ?Position,

    pub const api = gui.window_api.cocoa;

    pub fn init(title: [*:0]const u8, previous: ?Position) !Window {
        const name = objc.fromUtf8(title) orelse return error.InvalidString;
        const content_rect = NSRect{ .size = NSSize.init(0, 0) };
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
        return .{ .handle = window, .previous = previous };
    }

    pub fn deinit(self: Window) void {
        objc.release(self.handle);
    }

    pub fn parent(self: Window) !gui.Window {
        const view = objc.msg(?objc.Id, self.handle, "contentView", .{}) orelse return error.NoContentView;
        return .{ .api = api, .specific = .{ .cocoa = view } };
    }

    pub fn scale(_: Window) ?f64 {
        // Cocoa uses logical points. CLAP forbids set_scale for this API.
        return null;
    }

    pub fn setContentSize(self: Window, size: Size) !void {
        objc.msg(void, self.handle, "setContentSize:", .{NSSize.init(size.width, size.height)});
    }

    pub fn place(self: Window) void {
        const window = self.handle;
        if (self.previous) |saved| {
            const size = objc.msg(NSRect, window, "frame", .{}).size;
            const screens = objc.msg(objc.Id, objc.class("NSScreen"), "screens", .{});
            const count = objc.msg(usize, screens, "count", .{});
            for (0..count) |index| {
                const screen = objc.msg(objc.Id, screens, "objectAtIndex:", .{index});
                const visible = objc.msg(NSRect, screen, "visibleFrame", .{});
                const point = fitPosition(saved, size, visible) orelse continue;
                objc.msg(void, window, "setFrameTopLeftPoint:", .{point});
                return;
            }
        }
        objc.msg(void, window, "center", .{});
    }

    pub fn position(self: Window) Position {
        const frame = objc.msg(NSRect, self.handle, "frame", .{});
        return .{
            .x = @intFromFloat(@round(frame.origin.x)),
            .y = @intFromFloat(@round(frame.origin.y + frame.size.height)),
        };
    }
};

// AppKit's screen coordinates increase upwards. Keep the title bar accessible
// even when the restored editor has grown beyond the available space.
fn fitPosition(position: Position, size: NSSize, visible: NSRect) ?NSPoint {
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
    EventLoop.stop();
}

fn applicationShouldTerminate(_: objc.Id, _: objc.Sel, _: objc.Id) callconv(.c) usize {
    EventLoop.stop();
    return 0; // NSTerminateCancel lets run return through Zig's defers.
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
                EventLoop.stop();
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
    const screen: NSRect = .{
        .origin = .{ .x = -1200, .y = 20 },
        .size = .{ .width = 1200, .height = 800 },
    };
    const size: NSSize = .{ .width = 400, .height = 300 };
    try testing.expectEqual(NSPoint{ .x = -960, .y = 800 }, fitPosition(.{ .x = -960, .y = 800 }, size, screen).?);
    try testing.expectEqual(NSPoint{ .x = -400, .y = 320 }, fitPosition(.{ .x = -90, .y = 190 }, size, screen).?);
    try testing.expect(fitPosition(.{ .x = 10, .y = 400 }, size, screen) == null);
    const large: NSSize = .{ .width = 1600, .height = 1000 };
    try testing.expectEqual(NSPoint{ .x = -1200, .y = 820 }, fitPosition(.{ .x = -400, .y = 500 }, large, screen).?);
}

test "reject a loadable library without clap_entry" {
    var diagnostic = std.Io.Writer.failing;
    try testing.expectError(error.NoClapEntry, loadExecutable("/usr/lib/libSystem.B.dylib", &diagnostic));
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
    var diagnostic = std.Io.Writer.failing;
    try testing.expectError(error.InvalidBundle, loadEntry(testing.io, path, &diagnostic));
}

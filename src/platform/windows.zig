const std = @import("std");
const testing = std.testing;
const windows = std.os.windows;
const ntdll = windows.ntdll;
const win32 = @import("win32.zig");
const clap = @import("clap");
const gui = clap.ext.gui;
const geometry = @import("../geometry.zig");
const Position = geometry.Position;
const Size = geometry.Size;

pub const App = struct {
    previous_error_mode: u32,

    pub fn init() App {
        // Report loader failures to the CLI without a system error dialog.
        const previous = win32.GetThreadErrorMode();
        _ = win32.SetThreadErrorMode(previous | win32.SEM_FAILCRITICALERRORS, null);
        return .{ .previous_error_mode = previous };
    }

    pub fn deinit(self: App) void {
        _ = win32.SetThreadErrorMode(self.previous_error_mode, null);
    }
};

pub const PluginScope = struct {
    pub fn init() PluginScope {
        return .{};
    }

    pub fn deinit(_: PluginScope) void {
        // Win32 resources are released by their owners.
    }
};

pub fn loadEntry(_: std.Io, path: [:0]const u8, diagnostic: *std.Io.Writer) !*const clap.PluginEntry {
    var wide: [windows.PATH_MAX_WIDE:0]u16 = undefined;
    const len = try windows.wtf8ToWtf16Le(&wide, path);
    wide[len] = 0;

    // Resolve dependencies beside the plugin and in System32.
    const flags = win32.LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | win32.LOAD_LIBRARY_SEARCH_SYSTEM32;
    const module = win32.LoadLibraryExW(&wide, null, flags) orelse {
        try writeLoadError(diagnostic, windows.GetLastError());
        return error.LibraryLoadFailed;
    };
    const entry = win32.GetProcAddress(module, "clap_entry") orelse return error.NoClapEntry;
    return @ptrCast(@alignCast(entry));
}

fn writeLoadError(diagnostic: *std.Io.Writer, err: windows.Win32Error) !void {
    const code = @backingInt(err);
    const flags = win32.FORMAT_MESSAGE_FROM_SYSTEM | win32.FORMAT_MESSAGE_IGNORE_INSERTS;
    var buffer: [512]u16 = undefined;
    const len = win32.FormatMessageW(flags, null, code, 0, &buffer, buffer.len, null);
    try diagnostic.print("Win32 error {d}", .{code});
    if (len != 0) {
        const message = std.mem.trimEnd(u16, buffer[0..len], &.{ '\r', '\n' });
        try diagnostic.print(": {f}", .{std.unicode.fmtUtf16Le(message)});
    }
}

pub const MainThreadWaker = struct {
    event: windows.HANDLE,

    pub fn init() !MainThreadWaker {
        var event: windows.HANDLE = undefined;
        const access = windows.ACCESS_MASK.Specific.Event.ALL_ACCESS;
        // An auto-reset event keeps one wake pending until the main thread waits.
        if (ntdll.NtCreateEvent(&event, access, null, .Synchronization, .FALSE) != .SUCCESS) {
            return error.EventCreateFailed;
        }
        return .{ .event = event };
    }

    pub fn deinit(self: MainThreadWaker) void {
        windows.CloseHandle(self.event);
    }

    pub fn wake(self: MainThreadWaker) void {
        const status = ntdll.NtSetEvent(self.event, null);
        std.debug.assert(status == .SUCCESS);
    }

    fn takePending(self: MainThreadWaker) !bool {
        const no_wait: i64 = 0;
        return switch (ntdll.NtWaitForSingleObject(self.event, .FALSE, &no_wait)) {
            .SUCCESS => true,
            .TIMEOUT => false,
            else => error.MessageWaitFailed,
        };
    }
};

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("pluview");

fn consoleHandler(event: u32) callconv(.winapi) windows.BOOL {
    if (event != win32.CTRL_C_EVENT) return .FALSE;

    // The console handler runs on a separate thread and receives no context.
    // All pluview instances use the same window class, so check the process ID.
    var after: ?windows.HWND = null;
    while (win32.FindWindowExW(null, after, class_name, null)) |handle| {
        after = handle;
        var pid: u32 = 0;
        _ = win32.GetWindowThreadProcessId(handle, &pid);
        if (pid == windows.GetCurrentProcessId()) return win32.PostMessageW(handle, win32.WM_CLOSE, 0, 0);
    }
    return .FALSE;
}

const ScaleHandler = struct {
    context: *anyopaque,
    apply: *const fn (*anyopaque, f64) Size,

    const key = std.unicode.utf8ToUtf16LeStringLiteral("pluview.scale");
};

fn scaleFactor(dpi: u32) f64 {
    return @as(f64, @floatFromInt(dpi)) / win32.USER_DEFAULT_SCREEN_DPI;
}

fn instance() windows.HINSTANCE {
    return @ptrCast(windows.peb().ImageBaseAddress);
}

fn windowProc(
    handle: windows.HWND,
    message: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) isize {
    if (message == win32.WM_CLOSE) {
        // DefWindowProc would destroy the parent before the editor.
        EventLoop.stop();
        return 0;
    }
    if (message == win32.WM_DPICHANGED) {
        if (win32.GetPropW(handle, ScaleHandler.key)) |raw| {
            const handler: *const ScaleHandler = @ptrCast(@alignCast(raw));
            const dpi: u16 = @truncate(wparam);
            const suggested: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            // Use only the suggested position. The editor determines the client size.
            const size = handler.apply(handler.context, scaleFactor(dpi));
            const window: Window = .{ .handle = handle };
            window.setFrame(size, dpi, suggested) catch |err| {
                std.log.err("Cannot resize editor: {s}", .{@errorName(err)});
            };
            return 0;
        }
    }
    return win32.DefWindowProcW(handle, message, wparam, lparam);
}

pub const EventLoop = struct {
    pub fn init() !EventLoop {
        if (win32.RegisterClassW(&.{
            .procedure = windowProc,
            .instance = instance(),
            .cursor = win32.LoadCursorW(null, win32.IDC_ARROW),
            .name = class_name,
        }) == 0) return error.WindowClassRegistrationFailed;
        return .{};
    }

    pub fn deinit(_: EventLoop) void {
        _ = win32.UnregisterClassW(class_name, instance());
    }

    pub fn run(
        _: *const EventLoop,
        parent: *const Window,
        waker: MainThreadWaker,
        context: anytype,
        comptime onWake: fn (@TypeOf(context)) void,
        comptime onScale: fn (@TypeOf(context), f64) Size,
    ) !void {
        const handler: ScaleHandler = .{
            .context = context,
            .apply = struct {
                fn f(raw: *anyopaque, scale: f64) Size {
                    return onScale(@ptrCast(@alignCast(raw)), scale);
                }
            }.f,
        };
        if (!win32.SetPropW(parent.handle, ScaleHandler.key, &handler).toBool()) return error.WindowSetupFailed;
        defer _ = win32.RemovePropW(parent.handle, ScaleHandler.key);

        if (!win32.SetConsoleCtrlHandler(consoleHandler, .TRUE).toBool()) return error.ConsoleHandlerRegistrationFailed;
        defer _ = win32.SetConsoleCtrlHandler(consoleHandler, .FALSE);

        // Only expose the parent once the child editor is ready.
        _ = win32.ShowWindow(parent.handle, win32.SW_SHOW);
        defer _ = win32.ShowWindow(parent.handle, win32.SW_HIDE);
        try pump(waker, context, onWake);
    }

    fn pump(
        waker: MainThreadWaker,
        context: anytype,
        comptime onWake: fn (@TypeOf(context)) void,
    ) !void {
        while (true) {
            const result = win32.MsgWaitForMultipleObjectsEx(
                1,
                &.{waker.event},
                win32.INFINITE,
                win32.QS_ALLINPUT,
                win32.MWMO_INPUTAVAILABLE,
            );
            if (result > win32.WAIT_OBJECT_0 + 1) return error.MessageWaitFailed;

            // If the wait reports queued input, waker.event may still be signaled.
            if (result == win32.WAIT_OBJECT_0 or try waker.takePending()) onWake(context);

            var msg: win32.MSG = undefined;
            if (win32.PeekMessageW(&msg, null, 0, 0, win32.PM_REMOVE).toBool()) {
                if (msg.message == win32.WM_QUIT) return;
                _ = win32.TranslateMessage(&msg);
                _ = win32.DispatchMessageW(&msg);
            }
        }
    }

    pub fn stop() void {
        win32.PostQuitMessage(0);
    }
};

fn monitorInfo(monitor: ?win32.HMONITOR) ?win32.MONITORINFO {
    var info: win32.MONITORINFO = undefined;
    info.size = @sizeOf(win32.MONITORINFO);
    if (!win32.GetMonitorInfoW(monitor orelse return null, &info).toBool()) return null;
    return info;
}

const Placement = struct {
    saved: Position,
    work: win32.RECT,

    fn init(saved: Position) ?Placement {
        const point = win32.POINT{ .x = saved.x, .y = saved.y };
        const info = monitorInfo(win32.MonitorFromPoint(point, win32.MONITOR_DEFAULTTONULL)) orelse return null;
        return .{ .saved = saved, .work = info.work };
    }

    fn fit(self: Placement, frame: win32.RECT) Position {
        const work = self.work;
        const width = frame.right - frame.left;
        const height = frame.bottom - frame.top;
        return .{
            .x = @max(work.left, @min(self.saved.x, work.right - width)),
            .y = @max(work.top, @min(self.saved.y, work.bottom - height)),
        };
    }
};

pub const Window = struct {
    handle: windows.HWND,
    placement: ?Placement = null,

    pub const api = gui.window_api.win32;

    const style = win32.WS_CAPTION | win32.WS_SYSMENU | win32.WS_MINIMIZEBOX | win32.WS_CLIPCHILDREN;

    pub fn init(title: [*:0]const u8, previous: ?Position) !Window {
        var name: [windows.PATH_MAX_WIDE:0]u16 = undefined;
        const len = try windows.wtf8ToWtf16Le(&name, std.mem.span(title));
        name[len] = 0;

        // Create on the saved monitor so the first set_scale uses its DPI.
        // If the monitor is gone, let Windows choose the initial position.
        const placement = if (previous) |saved| Placement.init(saved) else null;
        const handle = win32.CreateWindowExW(
            0,
            class_name,
            &name,
            style,
            if (placement) |p| p.work.left else win32.CW_USEDEFAULT,
            if (placement) |p| p.work.top else win32.CW_USEDEFAULT,
            win32.CW_USEDEFAULT,
            win32.CW_USEDEFAULT,
            null,
            null,
            instance(),
            null,
        ) orelse return error.WindowCreateFailed;
        return .{ .handle = handle, .placement = placement };
    }

    pub fn deinit(self: Window) void {
        _ = win32.DestroyWindow(self.handle);
    }

    pub fn parent(self: Window) !gui.Window {
        return .{ .api = api, .specific = .{ .win32 = self.handle } };
    }

    pub fn scale(self: Window) ?f64 {
        return scaleFactor(win32.GetDpiForWindow(self.handle));
    }

    pub fn setContentSize(self: Window, size: Size) !void {
        try self.setFrame(size, win32.GetDpiForWindow(self.handle), null);
    }

    fn setFrame(self: Window, size: Size, dpi: u32, suggested: ?*const win32.RECT) !void {
        var frame: win32.RECT = .{
            .left = 0,
            .top = 0,
            .right = @intCast(size.width),
            .bottom = @intCast(size.height),
        };
        if (!win32.AdjustWindowRectExForDpi(&frame, style, .FALSE, 0, dpi).toBool()) return error.WindowSizeFailed;
        var flags: u32 = win32.SWP_NOZORDER | win32.SWP_NOACTIVATE;
        if (suggested == null) flags |= win32.SWP_NOMOVE;
        const ok = win32.SetWindowPos(
            self.handle,
            null,
            if (suggested) |rect| rect.left else 0,
            if (suggested) |rect| rect.top else 0,
            frame.right - frame.left,
            frame.bottom - frame.top,
            flags,
        );
        if (!ok.toBool()) return error.WindowSizeFailed;
    }

    pub fn place(self: Window) void {
        const placement = self.placement orelse return;
        var frame: win32.RECT = undefined;
        if (!win32.GetWindowRect(self.handle, &frame).toBool()) return;
        const point = placement.fit(frame);
        const flags = win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE;
        _ = win32.SetWindowPos(self.handle, null, point.x, point.y, 0, 0, flags);
    }

    pub fn position(self: Window) Position {
        var placement: win32.WINDOWPLACEMENT = undefined;
        placement.length = @sizeOf(win32.WINDOWPLACEMENT);
        if (!win32.GetWindowPlacement(self.handle, &placement).toBool()) return .{ .x = 0, .y = 0 };

        // Use the normal frame even if Ctrl+C arrives while minimized.
        const rect = placement.normal_position;
        var point = Position{ .x = rect.left, .y = rect.top };

        // WINDOWPLACEMENT uses workspace coordinates. Restore in screen coordinates.
        if (monitorInfo(win32.MonitorFromWindow(self.handle, win32.MONITOR_DEFAULTTONEAREST))) |info| {
            point.x += info.work.left - info.monitor.left;
            point.y += info.work.top - info.monitor.top;
        }
        return point;
    }
};

test "reject a loadable library without clap_entry" {
    const dir = windows.getSystemDirectoryWtf16Le();
    const path = try testing.allocator.printSentinel("{f}\\kernel32.dll", .{std.unicode.fmtUtf16Le(dir)}, 0);
    defer testing.allocator.free(path);

    var diagnostic = std.Io.Writer.failing;
    try testing.expectError(error.NoClapEntry, loadEntry(testing.io, path, &diagnostic));
}

test "coalesce wakes until the event is consumed" {
    const waker = try MainThreadWaker.init();
    defer waker.deinit();
    waker.wake();
    waker.wake();
    try testing.expect(try waker.takePending());
    try testing.expect(!(try waker.takePending()));
}

test "fit the restored frame inside a monitor left of the primary display" {
    const placement: Placement = .{
        .saved = .{ .x = -90, .y = 750 },
        .work = .{ .left = -1200, .top = 40, .right = 0, .bottom = 820 },
    };

    // Only 90 × 70 pixels remain at the saved position.
    // Align the 400 × 300 frame with the bottom-right corner.
    const frame: win32.RECT = .{ .left = 100, .top = 100, .right = 500, .bottom = 400 };
    try testing.expectEqual(Position{ .x = -400, .y = 520 }, placement.fit(frame));

    // Keep the title bar accessible when the frame exceeds the work area.
    const large: win32.RECT = .{ .left = 0, .top = 0, .right = 1400, .bottom = 900 };
    try testing.expectEqual(Position{ .x = -1200, .y = 40 }, placement.fit(large));
}

test "restore the saved window position" {
    const loop = try EventLoop.init();
    defer loop.deinit();

    const work = (monitorInfo(win32.MonitorFromPoint(.{ .x = 0, .y = 0 }, win32.MONITOR_DEFAULTTONULL)) orelse
        return error.NoPrimaryMonitor).work;
    const saved: Position = .{ .x = work.left + 32, .y = work.top + 48 };
    const window = try Window.init("pluview", saved);
    defer window.deinit();
    try window.setContentSize(.{ .width = 320, .height = 200 });
    window.place();

    try testing.expectEqual(saved, window.position());
}

test "ignore a saved position outside all monitors" {
    const offscreen: Position = .{ .x = std.math.maxInt(i32), .y = 0 };
    try testing.expect(Placement.init(offscreen) == null);
}

test "WM_DPICHANGED uses the suggested position and the editor's physical size" {
    const loop = try EventLoop.init();
    defer loop.deinit();
    const window = try Window.init("pluview", null);
    defer window.deinit();

    var scale: f64 = 0;
    const handler: ScaleHandler = .{
        .context = &scale,
        .apply = struct {
            fn f(context: *anyopaque, factor: f64) Size {
                const result: *f64 = @ptrCast(@alignCast(context));
                result.* = factor;
                return .{ .width = 431, .height = 257 };
            }
        }.f,
    };
    try testing.expect(win32.SetPropW(window.handle, ScaleHandler.key, &handler).toBool());
    defer _ = win32.RemovePropW(window.handle, ScaleHandler.key);

    const suggested: win32.RECT = .{ .left = 42, .top = 57, .right = 842, .bottom = 657 };
    for ([_]u32{ 144, 192, 96 }, [_]f64{ 1.5, 2, 1 }) |dpi, factor| {
        _ = windowProc(window.handle, win32.WM_DPICHANGED, (dpi << 16) | dpi, @bitCast(@intFromPtr(&suggested)));
        try testing.expectEqual(factor, scale);
        var actual: win32.RECT = undefined;
        try testing.expect(win32.GetWindowRect(window.handle, &actual).toBool());
        try testing.expectEqual(suggested.left, actual.left);
        try testing.expectEqual(suggested.top, actual.top);
        var frame: win32.RECT = .{ .left = 0, .top = 0, .right = 431, .bottom = 257 };
        try testing.expect(win32.AdjustWindowRectExForDpi(&frame, Window.style, .FALSE, 0, dpi).toBool());
        try testing.expectEqual(frame.right - frame.left, actual.right - actual.left);
        try testing.expectEqual(frame.bottom - frame.top, actual.bottom - actual.top);
    }
}

test "dispatch a pending wake and keep the resized parent alive after Ctrl+C" {
    const Check = struct {
        window: Window,
        wakes: usize = 0,
        resized: bool = false,

        fn onWake(self: *@This()) void {
            self.wakes += 1;
            self.window.setContentSize(.{ .width = 431, .height = 257 }) catch return;
            self.resized = true;
        }

        fn expectSize(window: Window, width: i32, height: i32) !void {
            var rect: win32.RECT = undefined;
            try testing.expect(win32.GetClientRect(window.handle, &rect).toBool());
            try testing.expectEqual(width, rect.right);
            try testing.expectEqual(height, rect.bottom);
        }
    };

    const loop = try EventLoop.init();
    defer loop.deinit();
    const window = try Window.init("pluview", null);
    defer window.deinit();
    try window.setContentSize(.{ .width = 320, .height = 200 });
    const parent = try window.parent();
    try testing.expectEqualStrings("win32", std.mem.span(parent.api));
    try testing.expectEqual(@as(?*anyopaque, window.handle), parent.specific.win32);
    try Check.expectSize(window, 320, 200);

    const waker = try MainThreadWaker.init();
    defer waker.deinit();
    var check: Check = .{ .window = window };
    waker.wake();
    try testing.expect(consoleHandler(win32.CTRL_C_EVENT).toBool());
    try EventLoop.pump(waker, &check, Check.onWake);
    try testing.expectEqual(1, check.wakes);
    try testing.expect(check.resized);
    try Check.expectSize(window, 431, 257);
}

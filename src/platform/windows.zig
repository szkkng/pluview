const std = @import("std");
const testing = std.testing;
const windows = std.os.windows;
const ntdll = windows.ntdll;
const clap = @import("clap");
const gui = clap.ext.gui;
const geometry = @import("../geometry.zig");
const Position = geometry.Position;
const Size = geometry.Size;

extern "kernel32" fn GetThreadErrorMode() callconv(.winapi) u32;
extern "kernel32" fn SetThreadErrorMode(u32, ?*u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn LoadLibraryExW(windows.LPCWSTR, ?windows.HANDLE, windows.DWORD) callconv(.winapi) ?windows.HMODULE;
extern "kernel32" fn GetProcAddress(windows.HMODULE, windows.LPCSTR) callconv(.winapi) ?windows.FARPROC;
extern "kernel32" fn FormatMessageW(u32, ?*const anyopaque, u32, u32, [*]u16, u32, ?*anyopaque) callconv(.winapi) u32;

const WNDCLASSW = extern struct {
    style: u32 = 0,
    procedure: *const fn (windows.HWND, u32, usize, isize) callconv(.winapi) isize,
    class_extra: i32 = 0,
    window_extra: i32 = 0,
    instance: windows.HINSTANCE,
    icon: ?windows.HICON = null,
    cursor: ?windows.HCURSOR,
    background: ?windows.HBRUSH = null,
    menu: ?windows.LPCWSTR = null,
    name: windows.LPCWSTR,
};

const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

const MSG = extern struct {
    window: ?windows.HWND,
    message: u32,
    wparam: usize,
    lparam: isize,
    time: u32,
    point: extern struct { x: i32, y: i32 },
};

extern "user32" fn RegisterClassW(*const WNDCLASSW) callconv(.winapi) windows.ATOM;
extern "user32" fn UnregisterClassW(windows.LPCWSTR, windows.HINSTANCE) callconv(.winapi) windows.BOOL;
extern "user32" fn LoadCursorW(?windows.HINSTANCE, windows.LPCWSTR) callconv(.winapi) ?windows.HCURSOR;
extern "user32" fn CreateWindowExW(u32, windows.LPCWSTR, windows.LPCWSTR, u32, i32, i32, i32, i32, ?windows.HWND, ?windows.HMENU, windows.HINSTANCE, ?*anyopaque) callconv(.winapi) ?windows.HWND;
extern "user32" fn DestroyWindow(windows.HWND) callconv(.winapi) windows.BOOL;
extern "user32" fn DefWindowProcW(windows.HWND, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn ShowWindow(windows.HWND, i32) callconv(.winapi) windows.BOOL;
extern "user32" fn GetDpiForWindow(windows.HWND) callconv(.winapi) u32;
extern "user32" fn AdjustWindowRectExForDpi(*RECT, u32, windows.BOOL, u32, u32) callconv(.winapi) windows.BOOL;
extern "user32" fn SetPropW(windows.HWND, windows.LPCWSTR, *const anyopaque) callconv(.winapi) windows.BOOL;
extern "user32" fn GetPropW(windows.HWND, windows.LPCWSTR) callconv(.winapi) ?*anyopaque;
extern "user32" fn RemovePropW(windows.HWND, windows.LPCWSTR) callconv(.winapi) ?*anyopaque;
extern "user32" fn GetWindowRect(windows.HWND, *RECT) callconv(.winapi) windows.BOOL;
extern "user32" fn SetWindowPos(windows.HWND, ?windows.HWND, i32, i32, i32, i32, u32) callconv(.winapi) windows.BOOL;
extern "user32" fn MsgWaitForMultipleObjectsEx(u32, [*]const windows.HANDLE, u32, u32, u32) callconv(.winapi) u32;
extern "user32" fn PeekMessageW(*MSG, ?windows.HWND, u32, u32, u32) callconv(.winapi) windows.BOOL;
extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) windows.BOOL;
extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) isize;
extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;

pub const App = struct {
    previous_error_mode: u32,

    pub fn init() App {
        // Report loader failures to the CLI without a system error dialog.
        const SEM_FAILCRITICALERRORS = 0x0001;
        const previous = GetThreadErrorMode();
        _ = SetThreadErrorMode(previous | SEM_FAILCRITICALERRORS, null);
        return .{ .previous_error_mode = previous };
    }

    pub fn deinit(self: App) void {
        _ = SetThreadErrorMode(self.previous_error_mode, null);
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
    const LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR = 0x100;
    const LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x800;
    const flags = LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32;
    const module = LoadLibraryExW(&wide, null, flags) orelse {
        try writeLoadError(diagnostic, windows.GetLastError());
        return error.LibraryLoadFailed;
    };
    const entry = GetProcAddress(module, "clap_entry") orelse return error.NoClapEntry;
    return @ptrCast(@alignCast(entry));
}

fn writeLoadError(diagnostic: *std.Io.Writer, err: windows.Win32Error) !void {
    const code = @backingInt(err);
    const FORMAT_MESSAGE_FROM_SYSTEM = 0x1000;
    const FORMAT_MESSAGE_IGNORE_INSERTS = 0x0200;
    const flags = FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS;
    var buffer: [512]u16 = undefined;
    const len = FormatMessageW(flags, null, code, 0, &buffer, buffer.len, null);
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
const WM_CLOSE = 0x0010;
const WM_QUIT = 0x0012;
const WM_DPICHANGED = 0x02e0;

const ScaleHandler = struct {
    context: *anyopaque,
    apply: *const fn (*anyopaque, f64) Size,

    const key = std.unicode.utf8ToUtf16LeStringLiteral("pluview.scale");
};

fn scaleFactor(dpi: u32) f64 {
    const USER_DEFAULT_SCREEN_DPI = 96;
    return @as(f64, @floatFromInt(dpi)) / USER_DEFAULT_SCREEN_DPI;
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
    if (message == WM_CLOSE) {
        // DefWindowProc would destroy the parent before the editor.
        EventLoop.stop();
        return 0;
    }
    if (message == WM_DPICHANGED) {
        if (GetPropW(handle, ScaleHandler.key)) |raw| {
            const handler: *const ScaleHandler = @ptrCast(@alignCast(raw));
            const dpi: u16 = @truncate(wparam);
            const suggested: *const RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            // Use only the suggested position. The editor determines the client size.
            const size = handler.apply(handler.context, scaleFactor(dpi));
            const window: Window = .{ .handle = handle };
            window.setFrame(size, dpi, suggested) catch |err| {
                std.log.err("Cannot resize editor: {s}", .{@errorName(err)});
            };
            return 0;
        }
    }
    return DefWindowProcW(handle, message, wparam, lparam);
}

pub const EventLoop = struct {
    pub fn init() !EventLoop {
        const IDC_ARROW: windows.LPCWSTR = @ptrFromInt(32512);
        if (RegisterClassW(&.{
            .procedure = windowProc,
            .instance = instance(),
            .cursor = LoadCursorW(null, IDC_ARROW),
            .name = class_name,
        }) == 0) return error.WindowClassRegistrationFailed;
        return .{};
    }

    pub fn deinit(_: EventLoop) void {
        _ = UnregisterClassW(class_name, instance());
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
        if (!SetPropW(parent.handle, ScaleHandler.key, &handler).toBool()) return error.WindowSetupFailed;
        defer _ = RemovePropW(parent.handle, ScaleHandler.key);

        // Only expose the parent once the child editor is ready.
        const SW_SHOW = 5;
        const SW_HIDE = 0;
        _ = ShowWindow(parent.handle, SW_SHOW);
        defer _ = ShowWindow(parent.handle, SW_HIDE);
        try pump(waker, context, onWake);
    }

    fn pump(
        waker: MainThreadWaker,
        context: anytype,
        comptime onWake: fn (@TypeOf(context)) void,
    ) !void {
        const INFINITE = 0xffffffff;
        const QS_ALLINPUT = 0x1cff;
        const MWMO_INPUTAVAILABLE = 0x0004;
        const WAIT_OBJECT_0 = 0;
        const PM_REMOVE = 0x0001;
        while (true) {
            const result = MsgWaitForMultipleObjectsEx(
                1,
                &.{waker.event},
                INFINITE,
                QS_ALLINPUT,
                MWMO_INPUTAVAILABLE,
            );
            if (result > WAIT_OBJECT_0 + 1) return error.MessageWaitFailed;

            // If the wait reports queued input, waker.event may still be signaled.
            if (result == WAIT_OBJECT_0 or try waker.takePending()) onWake(context);

            var msg: MSG = undefined;
            if (PeekMessageW(&msg, null, 0, 0, PM_REMOVE).toBool()) {
                if (msg.message == WM_QUIT) return;
                _ = TranslateMessage(&msg);
                _ = DispatchMessageW(&msg);
            }
        }
    }

    pub fn stop() void {
        PostQuitMessage(0);
    }
};

pub const Window = struct {
    handle: windows.HWND,

    pub const api = gui.window_api.win32;

    const WS_CAPTION = 0x00c00000;
    const WS_SYSMENU = 0x00080000;
    const WS_MINIMIZEBOX = 0x00020000;
    const WS_CLIPCHILDREN = 0x02000000;
    const style = WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;

    pub fn init(title: [*:0]const u8) !Window {
        var name: [windows.PATH_MAX_WIDE:0]u16 = undefined;
        const len = try windows.wtf8ToWtf16Le(&name, std.mem.span(title));
        name[len] = 0;
        const CW_USEDEFAULT = std.math.minInt(i32);
        const handle = CreateWindowExW(
            0,
            class_name,
            &name,
            style,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            null,
            null,
            instance(),
            null,
        ) orelse return error.WindowCreateFailed;
        return .{ .handle = handle };
    }

    pub fn deinit(self: Window) void {
        _ = DestroyWindow(self.handle);
    }

    pub fn parent(self: Window) !gui.Window {
        return .{ .api = api, .specific = .{ .win32 = self.handle } };
    }

    pub fn scale(self: Window) ?f64 {
        return scaleFactor(GetDpiForWindow(self.handle));
    }

    pub fn setContentSize(self: Window, size: Size) !void {
        try self.setFrame(size, GetDpiForWindow(self.handle), null);
    }

    fn setFrame(self: Window, size: Size, dpi: u32, suggested: ?*const RECT) !void {
        var frame: RECT = .{
            .left = 0,
            .top = 0,
            .right = @intCast(size.width),
            .bottom = @intCast(size.height),
        };
        if (!AdjustWindowRectExForDpi(&frame, style, .FALSE, 0, dpi).toBool()) return error.WindowSizeFailed;
        const SWP_NOMOVE = 0x0002;
        const SWP_NOZORDER = 0x0004;
        const SWP_NOACTIVATE = 0x0010;
        var flags: u32 = SWP_NOZORDER | SWP_NOACTIVATE;
        if (suggested == null) flags |= SWP_NOMOVE;
        const ok = SetWindowPos(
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

    pub fn place(_: Window, previous: ?Position) void {
        // Use the default placement chosen by CreateWindowExW.
        std.debug.assert(previous == null);
    }

    pub fn position(self: Window) Position {
        var rect: RECT = undefined;
        if (!GetWindowRect(self.handle, &rect).toBool()) return .{ .x = 0, .y = 0 };
        return .{ .x = rect.left, .y = rect.top };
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

test "WM_DPICHANGED uses the suggested position and the editor's physical size" {
    const loop = try EventLoop.init();
    defer loop.deinit();
    const window = try Window.init("pluview");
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
    try testing.expect(SetPropW(window.handle, ScaleHandler.key, &handler).toBool());
    defer _ = RemovePropW(window.handle, ScaleHandler.key);

    const suggested: RECT = .{ .left = 42, .top = 57, .right = 842, .bottom = 657 };
    for ([_]u32{ 144, 192, 96 }, [_]f64{ 1.5, 2, 1 }) |dpi, factor| {
        _ = windowProc(window.handle, WM_DPICHANGED, (dpi << 16) | dpi, @bitCast(@intFromPtr(&suggested)));
        try testing.expectEqual(factor, scale);
        var actual: RECT = undefined;
        try testing.expect(GetWindowRect(window.handle, &actual).toBool());
        try testing.expectEqual(suggested.left, actual.left);
        try testing.expectEqual(suggested.top, actual.top);
        var frame: RECT = .{ .left = 0, .top = 0, .right = 431, .bottom = 257 };
        try testing.expect(AdjustWindowRectExForDpi(&frame, Window.style, .FALSE, 0, dpi).toBool());
        try testing.expectEqual(frame.right - frame.left, actual.right - actual.left);
        try testing.expectEqual(frame.bottom - frame.top, actual.bottom - actual.top);
    }
}

test "dispatch a pending wake and keep the resized parent alive after WM_CLOSE" {
    const Check = struct {
        window: Window,
        wakes: usize = 0,
        resized: bool = false,

        extern "user32" fn PostMessageW(windows.HWND, u32, usize, isize) callconv(.winapi) windows.BOOL;
        extern "user32" fn GetClientRect(windows.HWND, *RECT) callconv(.winapi) windows.BOOL;

        fn onWake(self: *@This()) void {
            self.wakes += 1;
            self.window.setContentSize(.{ .width = 431, .height = 257 }) catch return;
            self.resized = true;
        }

        fn expectSize(window: Window, width: i32, height: i32) !void {
            var rect: RECT = undefined;
            try testing.expect(GetClientRect(window.handle, &rect).toBool());
            try testing.expectEqual(width, rect.right);
            try testing.expectEqual(height, rect.bottom);
        }
    };

    const loop = try EventLoop.init();
    defer loop.deinit();
    const window = try Window.init("pluview");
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
    try testing.expect(Check.PostMessageW(window.handle, WM_CLOSE, 0, 0).toBool());
    try EventLoop.pump(waker, &check, Check.onWake);
    try testing.expectEqual(1, check.wakes);
    try testing.expect(check.resized);
    try Check.expectSize(window, 431, 257);
}

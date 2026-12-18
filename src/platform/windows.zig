const std = @import("std");
const testing = std.testing;
const windows = std.os.windows;
const ntdll = windows.ntdll;
const clap = @import("clap");

extern "kernel32" fn GetThreadErrorMode() callconv(.winapi) u32;
extern "kernel32" fn SetThreadErrorMode(u32, ?*u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn LoadLibraryExW(windows.LPCWSTR, ?windows.HANDLE, windows.DWORD) callconv(.winapi) ?windows.HMODULE;
extern "kernel32" fn GetProcAddress(windows.HMODULE, windows.LPCSTR) callconv(.winapi) ?windows.FARPROC;
extern "kernel32" fn FormatMessageW(u32, ?*const anyopaque, u32, u32, [*]u16, u32, ?*anyopaque) callconv(.winapi) u32;

pub const App = struct {
    previous_error_mode: u32,

    pub fn init() App {
        // Report loader failures to the CLI without a system error dialog.
        const fail_critical_errors = 0x0001;
        const previous = GetThreadErrorMode();
        _ = SetThreadErrorMode(previous | fail_critical_errors, null);
        return .{ .previous_error_mode = previous };
    }

    pub fn deinit(self: App) void {
        _ = SetThreadErrorMode(self.previous_error_mode, null);
    }
};

pub fn loadEntry(_: std.Io, path: [:0]const u8, diagnostic: *std.Io.Writer) !*const clap.PluginEntry {
    var wide: [windows.PATH_MAX_WIDE:0]u16 = undefined;
    const len = try windows.wtf8ToWtf16Le(&wide, path);
    wide[len] = 0;

    // Resolve dependencies beside the plugin and in System32.
    const search_dll_load_dir = 0x100;
    const search_system32 = 0x800;
    const module = LoadLibraryExW(&wide, null, search_dll_load_dir | search_system32) orelse {
        try writeLoadError(diagnostic, windows.GetLastError());
        return error.LibraryLoadFailed;
    };
    const entry = GetProcAddress(module, "clap_entry") orelse return error.NoClapEntry;
    return @ptrCast(@alignCast(entry));
}

fn writeLoadError(diagnostic: *std.Io.Writer, err: windows.Win32Error) !void {
    const code = @backingInt(err);
    const from_system = 0x1000;
    const ignore_inserts = 0x0200;
    var buffer: [512]u16 = undefined;
    const len = FormatMessageW(from_system | ignore_inserts, null, code, 0, &buffer, buffer.len, null);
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
    const no_wait: i64 = 0;
    try testing.expectEqual(windows.NTSTATUS.SUCCESS, ntdll.NtWaitForSingleObject(waker.event, .FALSE, &no_wait));
    try testing.expectEqual(windows.NTSTATUS.TIMEOUT, ntdll.NtWaitForSingleObject(waker.event, .FALSE, &no_wait));
}

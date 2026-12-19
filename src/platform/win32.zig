const std = @import("std");
const windows = std.os.windows;

pub const SEM_FAILCRITICALERRORS = 0x0001;

pub extern "kernel32" fn GetThreadErrorMode() callconv(.winapi) u32;

pub extern "kernel32" fn SetThreadErrorMode(new_mode: u32, old_mode: ?*u32) callconv(.winapi) windows.BOOL;

pub const CTRL_C_EVENT = 0;

pub extern "kernel32" fn SetConsoleCtrlHandler(
    handler: *const fn (event: u32) callconv(.winapi) windows.BOOL,
    add: windows.BOOL,
) callconv(.winapi) windows.BOOL;

pub const LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR = 0x100;
pub const LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x800;

pub extern "kernel32" fn LoadLibraryExW(
    file_name: windows.LPCWSTR,
    file: ?windows.HANDLE,
    flags: windows.DWORD,
) callconv(.winapi) ?windows.HMODULE;

pub extern "kernel32" fn GetProcAddress(
    module: windows.HMODULE,
    proc_name: windows.LPCSTR,
) callconv(.winapi) ?windows.FARPROC;

pub const FORMAT_MESSAGE_FROM_SYSTEM = 0x1000;
pub const FORMAT_MESSAGE_IGNORE_INSERTS = 0x0200;

pub extern "kernel32" fn FormatMessageW(
    flags: u32,
    source: ?*const anyopaque,
    message_id: u32,
    language_id: u32,
    buffer: [*]u16,
    size: u32,
    arguments: ?*anyopaque,
) callconv(.winapi) u32;

pub const WNDCLASSW = extern struct {
    style: u32 = 0,
    procedure: *const fn (
        hwnd: windows.HWND,
        message: u32,
        wparam: usize,
        lparam: isize,
    ) callconv(.winapi) isize,
    class_extra: i32 = 0,
    window_extra: i32 = 0,
    instance: windows.HINSTANCE,
    icon: ?windows.HICON = null,
    cursor: ?windows.HCURSOR,
    background: ?windows.HBRUSH = null,
    menu: ?windows.LPCWSTR = null,
    name: windows.LPCWSTR,
};

pub const POINT = extern struct { x: i32, y: i32 };
pub const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

pub const MSG = extern struct {
    window: ?windows.HWND,
    message: u32,
    wparam: usize,
    lparam: isize,
    time: u32,
    point: POINT,
};

pub const IDC_ARROW: windows.LPCWSTR = @ptrFromInt(32512);

pub extern "user32" fn RegisterClassW(window_class: *const WNDCLASSW) callconv(.winapi) windows.ATOM;

pub extern "user32" fn UnregisterClassW(
    class_name: windows.LPCWSTR,
    instance: windows.HINSTANCE,
) callconv(.winapi) windows.BOOL;

pub extern "user32" fn LoadCursorW(
    instance: ?windows.HINSTANCE,
    cursor_name: windows.LPCWSTR,
) callconv(.winapi) ?windows.HCURSOR;

pub const CW_USEDEFAULT = std.math.minInt(i32);
pub const WS_CAPTION = 0x00c00000;
pub const WS_SYSMENU = 0x00080000;
pub const WS_MINIMIZEBOX = 0x00020000;
pub const WS_CLIPCHILDREN = 0x02000000;

pub extern "user32" fn CreateWindowExW(
    ex_style: u32,
    class_name: windows.LPCWSTR,
    window_name: windows.LPCWSTR,
    style: u32,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    parent: ?windows.HWND,
    menu: ?windows.HMENU,
    instance: windows.HINSTANCE,
    param: ?*anyopaque,
) callconv(.winapi) ?windows.HWND;

pub extern "user32" fn DestroyWindow(hwnd: windows.HWND) callconv(.winapi) windows.BOOL;

pub extern "user32" fn FindWindowExW(
    parent: ?windows.HWND,
    after: ?windows.HWND,
    class_name: ?windows.LPCWSTR,
    window_name: ?windows.LPCWSTR,
) callconv(.winapi) ?windows.HWND;

pub extern "user32" fn GetWindowThreadProcessId(hwnd: windows.HWND, process_id: *u32) callconv(.winapi) u32;

pub const SW_SHOW = 5;
pub const SW_HIDE = 0;

pub extern "user32" fn ShowWindow(hwnd: windows.HWND, command: i32) callconv(.winapi) windows.BOOL;

pub const USER_DEFAULT_SCREEN_DPI = 96;

pub extern "user32" fn GetDpiForWindow(hwnd: windows.HWND) callconv(.winapi) u32;

pub extern "user32" fn AdjustWindowRectExForDpi(
    rect: *RECT,
    style: u32,
    has_menu: windows.BOOL,
    ex_style: u32,
    dpi: u32,
) callconv(.winapi) windows.BOOL;

pub const HMONITOR = *opaque {};
pub const MONITOR_DEFAULTTONULL = 0;
pub const MONITOR_DEFAULTTONEAREST = 2;

pub const MONITORINFO = extern struct {
    size: u32,
    monitor: RECT,
    work: RECT,
    flags: u32,
};

pub extern "user32" fn MonitorFromPoint(point: POINT, flags: u32) callconv(.winapi) ?HMONITOR;

pub extern "user32" fn MonitorFromWindow(hwnd: windows.HWND, flags: u32) callconv(.winapi) ?HMONITOR;

pub extern "user32" fn GetMonitorInfoW(monitor: HMONITOR, info: *MONITORINFO) callconv(.winapi) windows.BOOL;

pub const WINDOWPLACEMENT = extern struct {
    length: u32,
    flags: u32,
    show_cmd: u32,
    min_position: POINT,
    max_position: POINT,
    normal_position: RECT,
};

pub extern "user32" fn GetWindowPlacement(hwnd: windows.HWND, placement: *WINDOWPLACEMENT) callconv(.winapi) windows.BOOL;

pub const SWP_NOSIZE = 0x0001;
pub const SWP_NOMOVE = 0x0002;
pub const SWP_NOZORDER = 0x0004;
pub const SWP_NOACTIVATE = 0x0010;

pub extern "user32" fn GetWindowRect(hwnd: windows.HWND, rect: *RECT) callconv(.winapi) windows.BOOL;

pub extern "user32" fn GetClientRect(hwnd: windows.HWND, rect: *RECT) callconv(.winapi) windows.BOOL;

pub extern "user32" fn SetWindowPos(
    hwnd: windows.HWND,
    insert_after: ?windows.HWND,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    flags: u32,
) callconv(.winapi) windows.BOOL;

pub extern "user32" fn SetPropW(
    hwnd: windows.HWND,
    name: windows.LPCWSTR,
    data: *const anyopaque,
) callconv(.winapi) windows.BOOL;

pub extern "user32" fn GetPropW(hwnd: windows.HWND, name: windows.LPCWSTR) callconv(.winapi) ?*anyopaque;

pub extern "user32" fn RemovePropW(hwnd: windows.HWND, name: windows.LPCWSTR) callconv(.winapi) ?*anyopaque;

pub const INFINITE = 0xffffffff;
pub const WAIT_OBJECT_0 = 0;
pub const QS_ALLINPUT = 0x1cff;
pub const MWMO_INPUTAVAILABLE = 0x0004;
pub const PM_REMOVE = 0x0001;

pub const WM_CLOSE = 0x0010;
pub const WM_QUIT = 0x0012;
pub const WM_DPICHANGED = 0x02e0;

pub extern "user32" fn MsgWaitForMultipleObjectsEx(
    count: u32,
    handles: [*]const windows.HANDLE,
    timeout_ms: u32,
    wake_mask: u32,
    flags: u32,
) callconv(.winapi) u32;

pub extern "user32" fn PeekMessageW(
    msg: *MSG,
    hwnd: ?windows.HWND,
    filter_min: u32,
    filter_max: u32,
    remove_flags: u32,
) callconv(.winapi) windows.BOOL;

pub extern "user32" fn TranslateMessage(msg: *const MSG) callconv(.winapi) windows.BOOL;

pub extern "user32" fn DispatchMessageW(msg: *const MSG) callconv(.winapi) isize;

pub extern "user32" fn DefWindowProcW(
    hwnd: windows.HWND,
    message: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) isize;

pub extern "user32" fn PostMessageW(
    hwnd: windows.HWND,
    message: u32,
    wparam: usize,
    lparam: isize,
) callconv(.winapi) windows.BOOL;

pub extern "user32" fn PostQuitMessage(exit_code: i32) callconv(.winapi) void;

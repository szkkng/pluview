const std = @import("std");
const clap = @import("clap");
const gui = clap.ext.gui;
const params = clap.ext.params;
const Plugin = @import("Plugin.zig");
const Size = @import("geometry.zig").Size;
const MainThreadWaker = @import("platform.zig").MainThreadWaker;
const Host = @This();

waker: MainThreadWaker,
main_thread_id: std.Thread.Id,

/// Set and used only on the main thread while the window is available.
resize_handler: ?struct {
    context: *anyopaque,
    apply: *const fn (context: *anyopaque, width: u32, height: u32) void,
} = null,

callback_requested: std.atomic.Value(bool) = .init(false),
flush_requested: std.atomic.Value(bool) = .init(false),
pending_size: std.atomic.Value(u32) = .init(0),
editor_closed: std.atomic.Value(bool) = .init(false),

/// Call on the main thread.
pub fn init() !Host {
    return .{
        .waker = try .init(),
        .main_thread_id = std.Thread.getCurrentId(),
    };
}

pub fn deinit(self: *Host) void {
    self.waker.deinit();
}

/// Keep the host at a stable address while the interface is in use.
pub fn interface(self: *Host) clap.Host {
    return .{
        .host_data = self,
        .name = "pluview",
        .vendor = "Kengo Suzuki",
        .url = null,
        .version = @import("build.zig.zon").version,
        .getExtension = getExtension,
        .requestRestart = ignoreProcessingRequest,
        .requestProcess = ignoreProcessingRequest,
        .requestCallback = requestCallback,
    };
}

fn getExtension(_: *const clap.Host, extension_id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const id = std.mem.span(extension_id);
    if (std.mem.eql(u8, id, gui.id)) return &host_gui;
    if (std.mem.eql(u8, id, params.id)) return &host_params;
    return null;
}

const host_gui: gui.Host = .{
    .resizeHintsChanged = struct {
        fn f(_: *const clap.Host) callconv(.c) void {}
    }.f,
    .requestResize = requestResize,
    .requestShow = rejectVisibilityRequest,
    .requestHide = rejectVisibilityRequest,
    .closed = onEditorClosed,
};

fn requestResize(host: *const clap.Host, width: u32, height: u32) callconv(.c) bool {
    const self = fromClap(host);
    if (!Plugin.Editor.isValidSize(width, height) or self.isEditorClosed()) return false;

    if (std.Thread.getCurrentId() == self.main_thread_id) {
        if (self.resize_handler) |handler| {
            // Supersede any older request before calling into the window system.
            self.pending_size.store(0, .monotonic);
            handler.apply(handler.context, width, height);
            return true;
        }
    }

    self.pending_size.store((width << 16) | height, .release);
    self.waker.wake();
    return true;
}

fn rejectVisibilityRequest(_: *const clap.Host) callconv(.c) bool {
    return false;
}

fn onEditorClosed(host: *const clap.Host, _: bool) callconv(.c) void {
    const self = fromClap(host);
    self.editor_closed.store(true, .release);
    self.waker.wake();
}

pub fn takePendingSize(self: *Host) ?Size {
    const size = self.pending_size.swap(0, .acquire);
    if (size == 0) return null;
    return .{ .width = size >> 16, .height = size & 0xffff };
}

pub fn isEditorClosed(self: *const Host) bool {
    return self.editor_closed.load(.acquire);
}

const host_params: params.Host = .{
    // No parameter cache to refresh or automation to clear.
    .rescan = struct {
        fn f(_: *const clap.Host, _: params.Host.RescanFlags) callconv(.c) void {}
    }.f,
    .clear = struct {
        fn f(_: *const clap.Host, _: clap.Id, _: params.Host.ClearFlags) callconv(.c) void {}
    }.f,

    .requestFlush = requestFlush,
};

fn ignoreProcessingRequest(_: *const clap.Host) callconv(.c) void {}

fn fromClap(host: *const clap.Host) *Host {
    return @ptrCast(@alignCast(host.host_data.?));
}

fn requestCallback(host: *const clap.Host) callconv(.c) void {
    const self = fromClap(host);
    self.callback_requested.store(true, .release);
    self.waker.wake();
}

fn requestFlush(host: *const clap.Host) callconv(.c) void {
    const self = fromClap(host);
    self.flush_requested.store(true, .release);
    self.waker.wake();
}

/// Call on the main thread while the plugin is inactive.
/// Does nothing once the editor has closed.
pub fn update(self: *Host, plugin: *const clap.Plugin) void {
    if (self.isEditorClosed()) return;
    const callback = self.callback_requested.swap(false, .acquire);
    const flush = self.flush_requested.swap(false, .acquire);
    if (callback) plugin.onMainThread(plugin);
    if (flush and !self.isEditorClosed()) flushParams(plugin);
}

/// Deliver the last edit if the window closed before the next wake.
pub fn flushPending(self: *Host, plugin: *const clap.Plugin) void {
    if (!self.isEditorClosed() and self.flush_requested.swap(false, .acquire)) flushParams(plugin);
}

fn flushParams(plugin: *const clap.Plugin) void {
    const raw = plugin.getExtension(plugin, params.id) orelse return;
    const api: *const params.Plugin = @ptrCast(@alignCast(raw));
    api.flush(plugin, &empty_input, &discard_output);
}

const empty_input: clap.event.InputEvents = .{
    .ctx = null,
    .size = struct {
        fn f(_: *const clap.event.InputEvents) callconv(.c) u32 {
            return 0;
        }
    }.f,
    .get = struct {
        fn f(_: *const clap.event.InputEvents, _: u32) callconv(.c) *const clap.event.Header {
            unreachable;
        }
    }.f,
};

const discard_output: clap.event.OutputEvents = .{
    .ctx = null,
    .tryPush = struct {
        fn f(_: *const clap.event.OutputEvents, _: *const clap.event.Header) callconv(.c) bool {
            return true;
        }
    }.f,
};

test "coalesce requests and defer new ones until the next update" {
    const Calls = struct { callbacks: usize = 0, flushes: usize = 0 };
    const State = struct {
        host: *const clap.Host,
        plugin_api: params.Plugin = undefined,
        calls: Calls = .{},

        fn get(plugin: *const clap.Plugin) *@This() {
            return @ptrCast(@alignCast(plugin.plugin_data.?));
        }

        fn extension(plugin: *const clap.Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
            if (!std.mem.eql(u8, std.mem.span(id), params.id)) return null;
            return &get(plugin).plugin_api;
        }

        fn onMainThread(plugin: *const clap.Plugin) callconv(.c) void {
            const self = get(plugin);
            self.calls.callbacks += 1;
            if (self.calls.callbacks == 1) {
                self.host.requestCallback(self.host);
                for (0..2) |_| host_params.requestFlush(self.host);
            }
        }

        fn flush(plugin: *const clap.Plugin, _: *const clap.event.InputEvents, _: *const clap.event.OutputEvents) callconv(.c) void {
            const self = get(plugin);
            self.calls.flushes += 1;
            if (self.calls.flushes == 1) host_params.requestFlush(self.host);
        }
    };

    var host = try init();
    defer host.deinit();
    const clap_host = host.interface();
    var state: State = .{ .host = &clap_host };
    state.plugin_api.flush = State.flush;
    var plugin: clap.Plugin = undefined;
    plugin.plugin_data = &state;
    plugin.onMainThread = State.onMainThread;
    plugin.getExtension = State.extension;

    for (0..2) |_| clap_host.requestCallback(&clap_host);
    try std.testing.expectEqual(Calls{}, state.calls);

    host.update(&plugin);
    try std.testing.expectEqual(Calls{ .callbacks = 1, .flushes = 0 }, state.calls);
    host.update(&plugin);
    try std.testing.expectEqual(Calls{ .callbacks = 2, .flushes = 1 }, state.calls);
    host.update(&plugin);
    try std.testing.expectEqual(Calls{ .callbacks = 2, .flushes = 2 }, state.calls);
    host.update(&plugin);
    try std.testing.expectEqual(Calls{ .callbacks = 2, .flushes = 2 }, state.calls);
}

test "skip a flush when the plugin has no parameter extension" {
    var queries: usize = 0;
    var plugin: clap.Plugin = undefined;
    plugin.plugin_data = &queries;
    plugin.getExtension = struct {
        fn f(instance: *const clap.Plugin, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
            const count: *usize = @ptrCast(@alignCast(instance.plugin_data.?));
            count.* += 1;
            return null;
        }
    }.f;

    var host = try init();
    defer host.deinit();
    const clap_host = host.interface();
    const raw = clap_host.getExtension(&clap_host, params.id) orelse return error.MissingHostParams;
    const host_api: *const params.Host = @ptrCast(@alignCast(raw));
    host_api.requestFlush(&clap_host);
    host.update(&plugin);
    host.update(&plugin);
    try std.testing.expectEqual(1, queries);

    host_api.requestFlush(&clap_host);
    host.flushPending(&plugin);
    host.flushPending(&plugin);
    try std.testing.expectEqual(2, queries);
}

test "keep the last valid resize until the main thread consumes it" {
    var host = try init();
    defer host.deinit();
    const clap_host = host.interface();
    const raw = clap_host.getExtension(&clap_host, gui.id) orelse return error.MissingHostGui;
    const host_api: *const gui.Host = @ptrCast(@alignCast(raw));

    try std.testing.expect(host_api.requestResize(&clap_host, 300, 200));
    try std.testing.expect(host_api.requestResize(&clap_host, 384, 252));
    try std.testing.expect(!host_api.requestResize(&clap_host, 0, 180));
    try std.testing.expect(!host_api.requestResize(&clap_host, 400, 8193));
    const size = host.takePendingSize() orelse return error.MissingResize;
    try std.testing.expectEqual(384, size.width);
    try std.testing.expectEqual(252, size.height);
    try std.testing.expect(host.takePendingSize() == null);
}

test "apply a main-thread resize immediately and drop the pending one" {
    const ResizeRecorder = struct {
        width: u32 = 0,
        height: u32 = 0,

        fn apply(context: *anyopaque, width: u32, height: u32) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.* = .{ .width = width, .height = height };
        }

        fn request(clap_host: *const clap.Host) void {
            _ = host_gui.requestResize(clap_host, 300, 200);
        }
    };

    var recorder: ResizeRecorder = .{};
    var host = try init();
    defer host.deinit();
    host.resize_handler = .{ .context = &recorder, .apply = ResizeRecorder.apply };
    const clap_host = host.interface();

    const worker = try std.Thread.spawn(.{}, ResizeRecorder.request, .{&clap_host});
    worker.join();
    try std.testing.expectEqual(ResizeRecorder{}, recorder);
    try std.testing.expect(host.pending_size.load(.monotonic) != 0);

    try std.testing.expect(host_gui.requestResize(&clap_host, 384, 252));
    try std.testing.expectEqual(ResizeRecorder{ .width = 384, .height = 252 }, recorder);
    try std.testing.expect(host.takePendingSize() == null);
}

test "skip a pending flush when the editor closes during a callback" {
    const State = struct {
        host: *const clap.Host,
        plugin_api: params.Plugin = undefined,
        flushes: usize = 0,

        fn get(plugin: *const clap.Plugin) *@This() {
            return @ptrCast(@alignCast(plugin.plugin_data.?));
        }

        fn extension(plugin: *const clap.Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
            if (!std.mem.eql(u8, std.mem.span(id), params.id)) return null;
            return &get(plugin).plugin_api;
        }

        fn onMainThread(plugin: *const clap.Plugin) callconv(.c) void {
            host_gui.closed(get(plugin).host, true);
        }

        fn flush(plugin: *const clap.Plugin, _: *const clap.event.InputEvents, _: *const clap.event.OutputEvents) callconv(.c) void {
            get(plugin).flushes += 1;
        }
    };

    var host = try init();
    defer host.deinit();
    const clap_host = host.interface();
    var state: State = .{ .host = &clap_host };
    state.plugin_api.flush = State.flush;
    var plugin: clap.Plugin = undefined;
    plugin.plugin_data = &state;
    plugin.onMainThread = State.onMainThread;
    plugin.getExtension = State.extension;

    clap_host.requestCallback(&clap_host);
    host_params.requestFlush(&clap_host);
    host.update(&plugin);
    try std.testing.expect(host.isEditorClosed());
    host_params.requestFlush(&clap_host);
    host.flushPending(&plugin);
    try std.testing.expectEqual(0, state.flushes);
    try std.testing.expect(!host_gui.requestResize(&clap_host, 300, 200));
}

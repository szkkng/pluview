const std = @import("std");
const clap = @import("clap");
const params = clap.ext.params;
const MainThreadWaker = @import("platform/macos.zig").MainThreadWaker;

waker: MainThreadWaker,
callback_requested: std.atomic.Value(bool) = .init(false),
flush_requested: std.atomic.Value(bool) = .init(false),

/// Keep the host at a stable address while the interface is in use.
pub fn interface(self: *@This()) clap.Host {
    return .{
        .host_data = self,
        .name = "pluview",
        .vendor = "Kengo Suzuki",
        .url = null,
        .version = "0.0.0",
        .getExtension = getExtension,
        .requestRestart = ignoreProcessingRequest,
        .requestProcess = ignoreProcessingRequest,
        .requestCallback = requestCallback,
    };
}

fn getExtension(_: *const clap.Host, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
    if (std.mem.eql(u8, std.mem.span(id), params.id)) return &host_params;
    return null;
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

fn fromClap(host: *const clap.Host) *@This() {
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
pub fn update(self: *@This(), plugin: *const clap.Plugin) void {
    const callback = self.callback_requested.swap(false, .acquire);
    const flush = self.flush_requested.swap(false, .acquire);
    if (callback) plugin.onMainThread(plugin);
    if (!flush) return;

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

    var host: @This() = .{ .waker = try .init() };
    defer host.waker.deinit();
    const api = host.interface();
    var state: State = .{ .host = &api };
    state.plugin_api.flush = State.flush;
    var plugin: clap.Plugin = undefined;
    plugin.plugin_data = &state;
    plugin.onMainThread = State.onMainThread;
    plugin.getExtension = State.extension;

    for (0..2) |_| api.requestCallback(&api);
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

    var host: @This() = .{ .waker = try .init() };
    defer host.waker.deinit();
    const api = host.interface();
    const raw = api.getExtension(&api, params.id) orelse return error.MissingHostParams;
    const host_api: *const params.Host = @ptrCast(@alignCast(raw));
    host_api.requestFlush(&api);
    host.update(&plugin);
    host.update(&plugin);
    try std.testing.expectEqual(1, queries);
}

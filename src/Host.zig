const std = @import("std");
const clap = @import("clap");

callback_requested: std.atomic.Value(bool) = .init(false),

/// Keep both the host and this interface alive until the plugin is destroyed.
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

fn getExtension(_: *const clap.Host, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
    return null;
}

fn ignoreProcessingRequest(_: *const clap.Host) callconv(.c) void {}

fn requestCallback(host: *const clap.Host) callconv(.c) void {
    const self: *@This() = @ptrCast(@alignCast(host.host_data.?));
    self.callback_requested.store(true, .release);
}

pub fn dispatchCallback(self: *@This(), plugin: *const clap.Plugin) void {
    if (self.callback_requested.swap(false, .acquire)) plugin.onMainThread(plugin);
}

test "defer callback requests until the main thread dispatches them" {
    const Counter = struct {
        fn onMainThread(plugin: *const clap.Plugin) callconv(.c) void {
            const count: *usize = @ptrCast(@alignCast(plugin.plugin_data.?));
            count.* += 1;
        }
    };
    var count: usize = 0;
    var plugin: clap.Plugin = undefined;
    plugin.plugin_data = &count;
    plugin.onMainThread = Counter.onMainThread;

    var host: @This() = .{};
    const api = host.interface();
    api.requestCallback(&api);
    api.requestCallback(&api);
    try std.testing.expectEqual(0, count);
    host.dispatchCallback(&plugin);
    try std.testing.expectEqual(1, count);
    host.dispatchCallback(&plugin);
    try std.testing.expectEqual(1, count);
}

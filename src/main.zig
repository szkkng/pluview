const std = @import("std");
const testing = std.testing;
const Host = @import("Host.zig");
const Plugin = @import("Plugin.zig");
const mac = @import("platform/macos.zig");
const objc = @import("platform/objc.zig");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const plugin_path = pluginPath(args) orelse {
        std.debug.print("Usage: pluview <path/to/plugin.clap>\n", .{});
        const help = args.len == 2 and
            (std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help"));
        return if (help) 0 else 2;
    };

    const pool = objc.pushPool();
    defer objc.popPool(pool);

    preview(init, plugin_path) catch |err| {
        const reason: [*:0]const u8 = switch (err) {
            error.LibraryLoadFailed => std.c.dlerror() orelse @errorName(err),
            else => @errorName(err),
        };
        std.log.err("{s}: {s}", .{ plugin_path, reason });
        return 1;
    };
    return 0;
}

fn preview(init: std.process.Init, plugin_path: []const u8) !void {
    const path = try std.Io.Dir.cwd().realPathFileAlloc(init.io, plugin_path, init.arena.allocator());
    const executable = try mac.executablePath(init.io, path);
    var host: Host = .{ .waker = try .init() };
    defer host.waker.deinit();
    const clap_host = host.interface();
    var plugin = try Plugin.open(path, executable, &clap_host);
    defer plugin.close();

    std.debug.print("Plugin: {s}\nExecutable: {s}\n", .{ path, executable });
    std.debug.print("Name: {s}\nID: {s}\n", .{ plugin.descriptor.name, plugin.descriptor.id });

    try mac.run(&plugin, &host);
}

fn pluginPath(args: []const [:0]const u8) ?[:0]const u8 {
    if (args.len != 2 or std.mem.startsWith(u8, args[1], "-")) return null;
    if (!std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, args[1], "/"), ".clap")) return null;
    return args[1];
}

test "accept one CLAP path" {
    try testing.expectEqualStrings("gain.clap", pluginPath(&.{ "pluview", "gain.clap" }).?);
    const path = "/tmp/An Effect.CLAP/";
    const got = pluginPath(&.{ "pluview", path });
    try testing.expect(got != null);
    try testing.expectEqualStrings(path, got.?);
}

test "reject missing, extra or invalid paths" {
    try testing.expect(pluginPath(&.{"pluview"}) == null);
    try testing.expect(pluginPath(&.{ "pluview", "a.clap", "b.clap" }) == null);
    try testing.expect(pluginPath(&.{ "pluview", "a.vst3" }) == null);
    try testing.expect(pluginPath(&.{ "pluview", "-x.clap" }) == null);
}

test {
    _ = Host;
    _ = Plugin;
    _ = mac;
    _ = objc;
}

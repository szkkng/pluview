const std = @import("std");
const testing = std.testing;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const plugin_path = pluginPath(args) orelse {
        std.debug.print("Usage: pluview <path/to/plugin.clap>\n", .{});
        const help = args.len == 2 and
            (std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help"));
        return if (help) 0 else 2;
    };

    std.debug.print("{s}\n", .{plugin_path});
    return 0;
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
    _ = @import("platform/objc.zig");
}

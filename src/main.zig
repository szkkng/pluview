const std = @import("std");
const testing = std.testing;
const Host = @import("Host.zig");
const Plugin = @import("Plugin.zig");
const mac = @import("platform/macos.zig");
const objc = @import("platform/objc.zig");
const state = @import("state.zig");

const usage = "Usage: pluview [--state <path>] <plugin.clap>\n";
const help = usage ++
    \\
    \\Preview a CLAP editor. By default, no state is loaded or saved.
    \\
    \\  -h, --help      Show this help.
    \\  --state <path>  Restore the window position and plugin state if present.
    \\                  Create or update the file on exit.
    \\
    \\Examples:
    \\  pluview gain.clap
    \\  pluview --state gain.state gain.clap
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = switch (parseArgs(args[1..])) {
        .help => {
            try std.Io.File.stdout().writeStreamingAll(init.io, help);
            return 0;
        },
        .invalid => |reason| {
            std.debug.print("error: {s}\n" ++ usage ++ "Try 'pluview --help' for examples.\n", .{reason});
            return 2;
        },
        .preview => |options| options,
    };

    const pool = objc.pushPool();
    defer objc.popPool(pool);

    return preview(init, options) catch |err| {
        const reason: [*:0]const u8 = switch (err) {
            error.LibraryLoadFailed => std.c.dlerror() orelse @errorName(err),
            else => @errorName(err),
        };
        std.log.err("{s}: {s}", .{ options.path, reason });
        return 1;
    };
}

fn preview(init: std.process.Init, options: Options) !u8 {
    const allocator = init.arena.allocator();
    const path = try std.Io.Dir.cwd().realPathFileAlloc(init.io, options.path, allocator);
    const executable = try mac.executablePath(init.io, path);

    // Resolve relative paths before loading plugin code that may change cwd.
    var state_path = options.state_path;
    if (state_path) |name| {
        if (!std.Io.Dir.path.isAbsolute(name)) {
            state_path = try std.Io.Dir.path.join(allocator, &.{ try std.process.currentPathAlloc(init.io, allocator), name });
        }
    }

    var host = try Host.init();
    defer host.deinit();
    const clap_host = host.interface();
    var plugin = try Plugin.open(path, executable, &clap_host);
    defer plugin.close();

    // Let AppKit release views while the plugin instance is still alive.
    const gui_pool = objc.pushPool();
    defer objc.popPool(gui_pool);

    const previous = if (state_path) |name|
        state.load(init.io, init.gpa, name, &plugin) catch |err| return stateError("restore", name, err)
    else
        null;

    const position = try mac.run(&plugin, &host, if (previous) |p| p.position else null) orelse return 0;
    if (state_path) |name| {
        host.flushPending(plugin.instance);
        state.save(init.io, name, &plugin, position, previous) catch |err| return stateError("save", name, err);
    }
    return 0;
}

fn stateError(action: []const u8, path: []const u8, err: anyerror) u8 {
    const reason = switch (err) {
        error.FileNotFound => "file not found",
        error.InvalidStateFile => "expected a regular pluview state file",
        error.UnsupportedStateVersion => "unsupported state file version",
        error.PluginMismatch => "state belongs to a different plugin",
        error.NoStateExtension => "plugin does not support clap.state",
        error.StateTooLarge, error.StreamTooLong => "state exceeds the size limit",
        error.StateChanged, error.PathAlreadyExists => "file changed during preview",
        error.StateLoadFailed => "plugin rejected the saved state",
        error.StateSaveFailed => "plugin state could not be written",
        else => @errorName(err),
    };
    std.log.err("Cannot {s} {s}: {s}", .{ action, path, reason });
    return 1;
}

const Options = struct {
    path: []const u8,
    state_path: ?[]const u8,
};

const Command = union(enum) {
    help,
    invalid: []const u8,
    preview: Options,
};

fn parseArgs(args: []const [:0]const u8) Command {
    if (args.len == 0) return .{ .invalid = "Missing plugin path" };
    const first = args[0];
    if (args.len == 1 and (std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help"))) return .help;

    var state_path: ?[]const u8 = null;
    if (std.mem.eql(u8, first, "--state")) {
        if (args.len != 3) return .{ .invalid = "Expected --state <path> <plugin.clap>" };
        const name = args[1];
        if (name.len == 0 or name[0] == '-' or name[name.len - 1] == '/') {
            return .{ .invalid = "--state requires a file path" };
        }
        state_path = name;
    } else if (args.len != 1) {
        return .{ .invalid = "Expected a single plugin path" };
    }

    const path = args[args.len - 1];
    if (std.mem.startsWith(u8, path, "-") or !std.ascii.endsWithIgnoreCase(std.mem.trimEnd(u8, path, "/"), ".clap")) {
        return .{ .invalid = "Expected a .clap plugin" };
    }
    return .{ .preview = .{ .path = path, .state_path = state_path } };
}

test "preview without state by default" {
    const options = parseArgs(&.{"gain.clap"}).preview;
    try testing.expectEqualStrings("gain.clap", options.path);
    try testing.expect(options.state_path == null);
    try testing.expectEqualStrings("./-gain.clap", parseArgs(&.{"./-gain.clap"}).preview.path);
}

test "accept --state before the plugin path" {
    const path = "/tmp/An Effect.CLAP/";
    const options = parseArgs(&.{ "--state", "My State", path }).preview;
    try testing.expectEqualStrings(path, options.path);
    try testing.expectEqualStrings("My State", options.state_path.?);
}

test "show help only when requested on its own" {
    try testing.expect(parseArgs(&.{"-h"}) == .help);
    try testing.expect(parseArgs(&.{"--help"}) == .help);
    try testing.expect(parseArgs(&.{ "--unknown", "--help" }) == .invalid);
    try testing.expect(parseArgs(&.{ "-h", "gain.clap" }) == .invalid);
}

test "reject invalid paths and unsupported argument forms" {
    for ([_][]const [:0]const u8{
        &.{},
        &.{ "a.clap", "b.clap" },
        &.{"a.vst3"},
        &.{"-x.clap"},
        &.{ "--", "-x.clap" },
        &.{ "--unknown", "a", "a.clap" },
        &.{"--state"},
        &.{ "--state", "a.state" },
        &.{ "--state", "", "a.clap" },
        &.{ "--state", "dir/", "a.clap" },
        &.{ "--state", "-x", "a.clap" },
        &.{ "--state", "a.state", "-x.clap" },
        &.{ "--state", "a.state", "a.vst3" },
        &.{ "--state=a.state", "a.clap" },
        &.{ "a.clap", "--state", "a.state" },
        &.{ "--state", "a", "--state", "b", "a.clap" },
    }) |args| try testing.expect(parseArgs(args) == .invalid);
}

test {
    _ = Host;
    _ = Plugin;
    _ = mac;
    _ = objc;
    _ = state;
}

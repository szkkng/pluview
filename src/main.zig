const std = @import("std");
const testing = std.testing;
const Dir = std.Io.Dir;
const Host = @import("Host.zig");
const Plugin = @import("Plugin.zig");
const Session = @import("Session.zig");
const platform = @import("platform.zig");
const state = @import("state.zig");

const usage = if (platform.supports_editor)
    "Usage: pluview [--state <path>] <plugin.clap> [plugin-id]\n"
else
    "Usage: pluview <plugin.clap> [plugin-id]\n";

const help = if (platform.supports_editor) preview_help else usage ++
    \\
    \\Load and initialize a CLAP plugin. Editor preview is not available yet.
    \\
    \\Examples:
    \\  pluview gain.clap
    \\  pluview effects.clap com.example.reverb
    \\
;

const preview_help = usage ++
    \\
    \\Preview a CLAP editor. By default, pluview opens the first plugin.
    \\If the ID doesn't match, pluview lists the available plugins.
    \\
    \\  -h, --help      Show this help.
    \\  --state <path>  Restore the window position and plugin state if present.
    \\                  Create or update the file on exit.
    \\
    \\Examples:
    \\  pluview gain.clap
    \\  pluview effects.clap com.example.reverb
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

    if (!platform.supports_editor and options.state_path != null) {
        std.debug.print("error: --state requires editor support\n" ++ usage, .{});
        return 2;
    }

    const app = platform.App.init();
    defer app.deinit();

    var diagnostic: std.Io.Writer.Allocating = .init(init.arena.allocator());
    return preview(init, options, &diagnostic.writer) catch |err| {
        const detail = diagnostic.written();
        std.log.err("{s}: {s}", .{ options.path, if (detail.len != 0) detail else @errorName(err) });
        return 1;
    };
}

fn preview(init: std.process.Init, options: Options, diagnostic: *std.Io.Writer) !u8 {
    const allocator = init.arena.allocator();
    const path = try Dir.cwd().realPathFileAlloc(init.io, options.path, allocator);

    // Resolve relative paths before loading plugin code that may change cwd.
    var state_path = options.state_path;
    if (state_path) |name| {
        if (!Dir.path.isAbsolute(name)) {
            const cwd = try std.process.currentPathAlloc(init.io, allocator);
            state_path = try Dir.path.join(allocator, &.{ cwd, name });
        }
    }

    const entry = try platform.loadEntry(init.io, path, diagnostic);
    const factory = try Plugin.Factory.init(entry, path);
    defer factory.deinit();
    const descriptor = if (options.plugin_id) |id|
        factory.find(id) orelse return unknownPluginId(factory, options.path, id)
    else
        factory.descriptor(0) orelse return error.InvalidDescriptor;

    var host = try Host.init();
    defer host.deinit();
    const clap_host = host.interface();
    const plugin = try factory.create(&clap_host, descriptor);
    defer plugin.destroy();

    if (!platform.supports_editor) {
        const message = try allocator.print("Loaded {s} ({s}). Editor preview is not available yet.\n", .{
            descriptor.name, descriptor.id,
        });
        try std.Io.File.stdout().writeStreamingAll(init.io, message);
        return 0;
    }

    const scope = platform.PluginScope.init();
    defer scope.deinit();

    const previous = if (state_path) |name|
        state.load(init.io, init.gpa, name, &plugin) catch |err| return stateError("restore", name, err)
    else
        null;

    const position = try Session.run(&plugin, &host, if (previous) |p| p.position else null) orelse return 0;
    if (state_path) |name| {
        host.flushPending(plugin.instance);
        state.save(init.io, name, &plugin, position, previous) catch |err| return stateError("save", name, err);
    }
    return 0;
}

fn unknownPluginId(factory: Plugin.Factory, path: []const u8, id: []const u8) u8 {
    std.log.err("{s}: unknown plugin ID '{s}'", .{ path, id });
    std.debug.print("Available plugins:\n", .{});
    for (0..factory.count) |i| {
        const desc = factory.descriptor(i) orelse continue;
        std.debug.print("  {s} ({s})\n", .{ desc.id, desc.name });
    }
    return 1;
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
    plugin_id: ?[]const u8,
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

    var positional = args;
    var state_path: ?[]const u8 = null;
    if (std.mem.eql(u8, first, "--state")) {
        if (args.len < 3) return .{ .invalid = "Expected a state file and a plugin path" };
        const name = args[1];
        if (name.len == 0 or name[0] == '-' or Dir.path.isSep(name[name.len - 1])) {
            return .{ .invalid = "--state requires a file path" };
        }
        state_path = name;
        positional = args[2..];
    }

    if (positional.len > 2) return .{ .invalid = "Too many arguments" };
    const path = positional[0];
    if (std.mem.startsWith(u8, path, "-") or !std.ascii.eqlIgnoreCase(Dir.path.extension(path), ".clap")) {
        return .{ .invalid = "Expected a .clap plugin" };
    }
    const plugin_id = if (positional.len == 2) positional[1] else null;
    if (plugin_id) |id| {
        if (id.len == 0 or id[0] == '-') return .{ .invalid = "Expected a plugin ID" };
    }
    return .{ .preview = .{ .path = path, .plugin_id = plugin_id, .state_path = state_path } };
}

test "preview without state by default" {
    const options = parseArgs(&.{"gain.clap"}).preview;
    try testing.expectEqualStrings("gain.clap", options.path);
    try testing.expect(options.plugin_id == null);
    try testing.expect(options.state_path == null);
    try testing.expectEqualStrings("./-gain.clap", parseArgs(&.{"./-gain.clap"}).preview.path);
}

test "require a name before the .clap extension" {
    try testing.expect(parseArgs(&.{".clap"}) == .invalid);
    try testing.expect(parseArgs(&.{"dir/.clap/"}) == .invalid);
    try testing.expect(parseArgs(&.{".hidden.clap"}) == .preview);
}

test "accept --state before the plugin path" {
    const path = "An Effect.CLAP" ++ Dir.path.sep_str;
    const options = parseArgs(&.{ "--state", "My State", path }).preview;
    try testing.expectEqualStrings(path, options.path);
    try testing.expect(options.plugin_id == null);
    try testing.expectEqualStrings("My State", options.state_path.?);
}

test "accept a plugin ID after the bundle path with or without --state" {
    const id = "com.example.reverb";
    const options = parseArgs(&.{ "effects.clap", id }).preview;
    try testing.expectEqualStrings(id, options.plugin_id.?);
    try testing.expect(options.state_path == null);

    const saved = parseArgs(&.{ "--state", "reverb.state", "effects.clap", id }).preview;
    try testing.expectEqualStrings("effects.clap", saved.path);
    try testing.expectEqualStrings(id, saved.plugin_id.?);
    try testing.expectEqualStrings("reverb.state", saved.state_path.?);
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
        &.{ "a.clap", "" },
        &.{ "a.clap", "--help" },
        &.{ "a.clap", "id", "extra" },
        &.{"a.vst3"},
        &.{"-x.clap"},
        &.{ "--", "-x.clap" },
        &.{ "--unknown", "a", "a.clap" },
        &.{"--state"},
        &.{ "--state", "a.state" },
        &.{ "--state", "", "a.clap" },
        &.{ "--state", "dir" ++ Dir.path.sep_str, "a.clap" },
        &.{ "--state", "-x", "a.clap" },
        &.{ "--state", "a.state", "-x.clap" },
        &.{ "--state", "a.state", "a.vst3" },
        &.{ "--state", "a.state", "a.clap", "id", "extra" },
        &.{ "--state=a.state", "a.clap" },
        &.{ "a.clap", "--state", "a.state" },
        &.{ "--state", "a", "--state", "b", "a.clap" },
    }) |args| try testing.expect(parseArgs(args) == .invalid);
}

test {
    _ = Host;
    _ = Plugin;
    _ = Session;
    _ = platform;
    _ = state;
}

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const clap = @import("clap");
const Plugin = @import("Plugin.zig");

// State file layout (byte offsets, little-endian integers).
//
// 0        4             8       12      16
// | "PLUV" | version u32 | x i32 | y i32 | CLAP ID | NUL | opaque plugin state (optional)
// |<---------- 16-byte header ---------->|
const magic = "PLUV";
const version = 1;
const header_size = 16;

const max_state_size = 64 * 1024 * 1024;

/// Top-left corner of the window frame in platform-specific screen coordinates.
pub const Position = struct { x: i32, y: i32 };

pub const Snapshot = struct {
    position: Position,
    inode: Io.File.INode,
    ctime: Io.Timestamp,
};

/// Returns null if the state file does not exist.
pub fn load(
    io: Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    plugin: *const Plugin,
) !?Snapshot {
    const dir = Io.Dir.cwd();
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file) return error.InvalidStateFile;

    const id = std.mem.span(plugin.descriptor.id);
    const limit = header_size + id.len + 1 + max_state_size;
    if (stat.size > limit) return error.StateTooLarge;

    const bytes = try dir.readFileAlloc(io, path, allocator, .limited(limit + 1));
    defer allocator.free(bytes);

    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], magic)) return error.InvalidStateFile;
    if (std.mem.readInt(u32, bytes[4..8], .little) != version) return error.UnsupportedStateVersion;

    const body = bytes[header_size..];
    const saved_id = std.mem.sliceTo(body, 0);
    if (saved_id.len == 0 or saved_id.len == body.len) return error.InvalidStateFile;
    if (!std.mem.eql(u8, saved_id, id)) return error.PluginMismatch;

    const payload = body[saved_id.len + 1 ..];
    if (payload.len > 0) try plugin.loadState(payload);

    return .{
        .position = .{
            .x = std.mem.readInt(i32, bytes[8..12], .little),
            .y = std.mem.readInt(i32, bytes[12..16], .little),
        },
        .inode = stat.inode,
        .ctime = stat.ctime,
    };
}

pub fn save(
    io: Io,
    path: []const u8,
    plugin: *const Plugin,
    position: Position,
    previous: ?Snapshot,
) !void {
    const dir = Io.Dir.cwd();
    var file = try dir.createFileAtomic(io, path, .{
        .make_path = true,
        .replace = previous != null,
        .permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o600) else .default_file,
    });
    defer file.deinit(io);

    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    const out = &writer.interface;
    try out.writeAll(magic);
    try out.writeInt(u32, version, .little);
    try out.writeInt(i32, position.x, .little);
    try out.writeInt(i32, position.y, .little);
    try out.writeAll(std.mem.span(plugin.descriptor.id));
    try out.writeByte(0);
    try plugin.saveState(out, max_state_size);
    try out.flush();

    // A file may have appeared or changed while the editor was open.
    const old = previous orelse return file.link(io);
    const current = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (current.inode != old.inode or current.ctime.nanoseconds != old.ctime.nanoseconds) {
        return error.StateChanged;
    }
    try file.replace(io);
}

const test_header =
    "PLUV" // magic
    ++ "\x01\x00\x00\x00" // version = 1
    ++ "\x88\xff\xff\xff" // x = -120
    ++ "\xc2\x01\x00\x00"; // y = 450

const test_position: Position = .{ .x = -120, .y = 450 };
const moved_position: Position = .{ .x = 0, .y = 0 };
const initial_value: u8 = 23;

const Mock = struct {
    id: [*:0]const u8 = "gain",
    value: u8 = initial_value,
    supports_state: bool = true,
    fail_save: bool = false,
    descriptor: clap.Plugin.Descriptor = undefined,
    instance: clap.Plugin = undefined,

    const api: clap.ext.state.Plugin = .{ .save = write, .load = read };

    fn plugin(self: *Mock) Plugin {
        self.descriptor.id = self.id;
        self.instance.getExtension = extension;
        self.instance.plugin_data = self;
        var result: Plugin = undefined;
        result.instance = &self.instance;
        result.descriptor = &self.descriptor;
        return result;
    }

    fn fromPlugin(instance: *const clap.Plugin) *Mock {
        return @ptrCast(@alignCast(instance.plugin_data.?));
    }

    fn extension(instance: *const clap.Plugin, id: [*:0]const u8) callconv(.c) ?*const anyopaque {
        if (!fromPlugin(instance).supports_state or !std.mem.eql(u8, std.mem.span(id), clap.ext.state.id)) return null;
        return &api;
    }

    fn write(instance: *const clap.Plugin, stream: *const clap.OStream) callconv(.c) bool {
        const self = fromPlugin(instance);
        if (stream.write(stream, &self.value, 1) != 1) return false;
        if (self.fail_save) return false; // Fail after a partial write.
        return stream.write(stream, "\x00\xff", 2) == 2;
    }

    fn read(instance: *const clap.Plugin, stream: *const clap.IStream) callconv(.c) bool {
        var bytes: [4]u8 = undefined;
        if (stream.read(stream, &bytes, 1) != 1 or stream.read(stream, bytes[1..], 3) != 2) return false;
        if (stream.read(stream, &bytes, 1) != 0 or !std.mem.eql(u8, bytes[1..3], "\x00\xff")) return false;
        fromPlugin(instance).value = bytes[0];
        return true;
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    path: []const u8,
    mock: Mock = .{},

    const subdir = "pluview";

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        const path = try Io.Dir.path.join(testing.allocator, &.{ dir, subdir, "gain.state" });
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn loadState(self: *Fixture) !?Snapshot {
        return load(testing.io, testing.allocator, self.path, &self.mock.plugin());
    }

    fn saveState(self: *Fixture, position: Position, previous: ?Snapshot) !void {
        return save(testing.io, self.path, &self.mock.plugin(), position, previous);
    }

    fn writeRaw(self: *Fixture, data: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, subdir);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = self.path, .data = data });
    }
};

test "save and restore window position and plugin state" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try testing.expect(try fixture.loadState() == null);
    try fixture.saveState(test_position, null);

    fixture.mock.value = 0;
    const restored = (try fixture.loadState()).?;
    try testing.expectEqual(test_position, restored.position);
    try testing.expectEqual(initial_value, fixture.mock.value);
}

test "preserve the previous state when saving fails" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try fixture.saveState(test_position, null);
    const previous = (try fixture.loadState()).?;

    fixture.mock.value = 42;
    fixture.mock.fail_save = true;
    try testing.expectError(error.StateSaveFailed, fixture.saveState(moved_position, previous));

    const restored = (try fixture.loadState()).?;
    try testing.expectEqual(test_position, restored.position);
    try testing.expectEqual(initial_value, fixture.mock.value);
}

test "reject a file created during preview" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const previous = try fixture.loadState();
    try fixture.saveState(test_position, null);
    try testing.expectError(error.PathAlreadyExists, fixture.saveState(moved_position, previous));
    try testing.expectEqual(test_position, (try fixture.loadState()).?.position);
}

test "reject state from a different plugin" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try fixture.saveState(test_position, null);
    fixture.mock.id = "other";
    try testing.expectError(error.PluginMismatch, fixture.loadState());
}

test "handle plugins without clap.state" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try fixture.saveState(test_position, null);
    const previous = (try fixture.loadState()).?;

    fixture.mock.supports_state = false;
    try testing.expectError(error.NoStateExtension, fixture.loadState());

    try fixture.saveState(moved_position, previous);
    try testing.expectEqual(moved_position, (try fixture.loadState()).?.position);
}

test "reject a stale snapshot" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try fixture.saveState(test_position, null);
    const previous = (try fixture.loadState()).?;
    try fixture.saveState(moved_position, previous);

    try testing.expectError(error.StateChanged, fixture.saveState(test_position, previous));
    try testing.expectEqual(moved_position, (try fixture.loadState()).?.position);
}

test "reject invalid plugin state" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try fixture.writeRaw(test_header ++ "gain\x00?");
    try testing.expectError(error.StateLoadFailed, fixture.loadState());
}

test "validate the state header and read the plugin ID from the file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try fixture.writeRaw(test_header ++ "gain\x00");
    try testing.expectEqual(test_position, (try fixture.loadState()).?.position);

    for ([_][]const u8{
        "unrelated", // unrelated file
        test_header[0..15], // truncated header
        "XXXX" ++ test_header[4..] ++ "gain\x00", // invalid magic
        test_header, // missing plugin ID
        test_header ++ "gain", // missing NUL terminator
        test_header ++ "\x00", // empty plugin ID
    }) |data| {
        try fixture.writeRaw(data);
        try testing.expectError(error.InvalidStateFile, fixture.loadState());
    }

    try fixture.writeRaw("PLUV\x02" ++ test_header[5..]);
    try testing.expectError(error.UnsupportedStateVersion, fixture.loadState());
}

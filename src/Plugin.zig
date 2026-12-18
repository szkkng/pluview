const std = @import("std");
const clap = @import("clap");
const gui = clap.ext.gui;
const Plugin = @This();
const Descriptor = clap.Plugin.Descriptor;

descriptor: *const Descriptor,
instance: *const clap.Plugin,

pub const Factory = struct {
    entry: *const clap.PluginEntry,
    api: *const clap.factory.plugin.Factory,
    count: u32,

    /// For bundles, pass the bundle directory as `path` and its binary as `executable`.
    pub fn open(path: [*:0]const u8, executable: [*:0]const u8) !Factory {
        // Keep the library loaded until process exit. AppKit may still reference
        // the plugin's classes after `close` or a failed `open`.
        var lib = std.DynLib.openZ(executable) catch return error.LibraryLoadFailed;

        const entry = lib.lookup(*const clap.PluginEntry, "clap_entry") orelse return error.NoClapEntry;
        if (!entry.clap_version.isCompatible()) return error.IncompatibleClap;
        if (!entry.init(path)) return error.EntryInitFailed;
        errdefer entry.deinit();

        const raw = entry.getFactory(clap.factory.plugin.id) orelse return error.NoPluginFactory;
        const api: *const clap.factory.plugin.Factory = @ptrCast(@alignCast(raw));
        const count = api.getPluginCount(api);
        if (count == 0) return error.NoPlugins;

        return .{
            .entry = entry,
            .api = api,
            .count = count,
        };
    }

    /// Call after destroying all instances. Descriptors remain valid until this call.
    pub fn close(self: Factory) void {
        self.entry.deinit();
    }

    pub fn descriptor(self: Factory, index: usize) ?*const Descriptor {
        if (index >= self.count) return null;
        return self.api.getPluginDescriptor(self.api, @intCast(index));
    }

    pub fn find(self: Factory, id: []const u8) ?*const Descriptor {
        for (0..self.count) |i| {
            const desc = self.descriptor(i) orelse continue;
            if (std.mem.eql(u8, std.mem.span(desc.id), id)) return desc;
        }
        return null;
    }

    /// `host` must remain valid until `destroy` returns.
    pub fn create(self: Factory, host: *const clap.Host, desc: *const Descriptor) !Plugin {
        if (!desc.clap_version.isCompatible()) return error.IncompatibleClap;
        if (desc.id[0] == 0 or desc.name[0] == 0) return error.InvalidDescriptor;

        const instance = self.api.createPlugin(self.api, host, desc.id) orelse return error.PluginCreateFailed;
        errdefer instance.destroy(instance);
        if (!instance.init(instance)) return error.PluginInitFailed;
        return .{ .descriptor = desc, .instance = instance };
    }
};

pub fn destroy(self: *const Plugin) void {
    self.instance.destroy(self.instance);
}

fn stateExtension(self: *const Plugin) ?*const clap.ext.state.Plugin {
    const raw = self.instance.getExtension(self.instance, clap.ext.state.id) orelse return null;
    return @ptrCast(@alignCast(raw));
}

const StateInput = struct {
    remaining: []const u8,

    fn read(stream: *const clap.IStream, buffer: *anyopaque, size: u64) callconv(.c) i64 {
        const self: *@This() = @ptrCast(@alignCast(stream.ctx.?));
        const count = @min(size, self.remaining.len);
        const out: [*]u8 = @ptrCast(buffer);
        @memcpy(out[0..count], self.remaining[0..count]);
        self.remaining = self.remaining[count..];
        return @intCast(count);
    }
};

/// Call on the main thread before creating the editor. A failed load may
/// have partially modified the instance.
pub fn loadState(self: *const Plugin, bytes: []const u8) !void {
    const api = self.stateExtension() orelse return error.NoStateExtension;
    var input: StateInput = .{ .remaining = bytes };
    if (!api.load(self.instance, &.{ .ctx = &input, .read = StateInput.read })) return error.StateLoadFailed;
}

const StateOutput = struct {
    writer: *std.Io.Writer,
    remaining: usize,
    failed: bool = false,

    fn write(stream: *const clap.OStream, buffer: *const anyopaque, size: u64) callconv(.c) i64 {
        const self: *@This() = @ptrCast(@alignCast(stream.ctx.?));
        if (self.failed) return -1;
        if (size > self.remaining) {
            self.failed = true;
            return -1;
        }
        const bytes: [*]const u8 = @ptrCast(buffer);
        self.writer.writeAll(bytes[0..@intCast(size)]) catch {
            self.failed = true;
            return -1;
        };
        self.remaining -= @intCast(size);
        return @intCast(size);
    }
};

/// Call on the main thread. Plugins without clap.state save only the window position.
pub fn saveState(self: *const Plugin, writer: *std.Io.Writer, limit: usize) !void {
    const api = self.stateExtension() orelse return;
    var output: StateOutput = .{ .writer = writer, .remaining = limit };
    const saved = api.save(self.instance, &.{ .ctx = &output, .write = StateOutput.write });
    if (!saved or output.failed) return error.StateSaveFailed;
}

pub const Editor = struct {
    plugin: *const clap.Plugin,
    api: *const gui.Plugin,
    width: u32,
    height: u32,

    const max_dimension = 8192;

    pub fn isValidSize(width: u32, height: u32) bool {
        return width > 0 and height > 0 and
            width <= max_dimension and height <= max_dimension;
    }

    pub fn setParent(self: Editor, parent: *const gui.Window) !void {
        if (!self.api.setParent(self.plugin, parent)) return error.EditorSetParentFailed;
    }

    pub fn show(self: Editor) !void {
        if (!self.api.show(self.plugin)) return error.EditorShowFailed;
    }

    pub fn hide(self: Editor) void {
        _ = self.api.hide(self.plugin);
    }

    pub fn destroy(self: Editor) void {
        self.api.destroy(self.plugin);
    }
};

pub fn createEditor(self: *const Plugin, window_api: [*:0]const u8) !Editor {
    const plugin = self.instance;
    const raw = plugin.getExtension(plugin, gui.id) orelse return error.NoEmbeddedEditor;
    const api: *const gui.Plugin = @ptrCast(@alignCast(raw));
    if (!api.isApiSupported(plugin, window_api, false)) return error.NoEmbeddedEditor;
    if (!api.create(plugin, window_api, false)) return error.EditorCreateFailed;
    errdefer api.destroy(plugin);

    var width: u32 = 0;
    var height: u32 = 0;
    if (!api.getSize(plugin, &width, &height)) return error.EditorGetSizeFailed;
    if (!Editor.isValidSize(width, height)) return error.InvalidEditorSize;
    return .{ .plugin = plugin, .api = api, .width = width, .height = height };
}

test "reject a loadable library without clap_entry" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const path = "/usr/lib/libSystem.B.dylib";
    try std.testing.expectError(error.NoClapEntry, Factory.open(path, path));
}

test "find a plugin by its exact ID" {
    const Bundle = struct {
        const plugins = [_]Descriptor{
            std.mem.zeroInit(Descriptor, .{ .id = "com.example.gain", .name = "Gain" }),
            std.mem.zeroInit(Descriptor, .{ .id = "com.example.reverb", .name = "Reverb" }),
        };

        fn get(_: *const clap.factory.plugin.Factory, index: u32) callconv(.c) ?*const Descriptor {
            return &plugins[index];
        }
    };
    var api: clap.factory.plugin.Factory = undefined;
    api.getPluginDescriptor = Bundle.get;
    const factory = Factory{ .entry = undefined, .api = &api, .count = Bundle.plugins.len };
    try std.testing.expectEqual(&Bundle.plugins[0], factory.descriptor(0).?);
    try std.testing.expect(factory.descriptor(factory.count) == null);
    try std.testing.expectEqual(&Bundle.plugins[1], factory.find("com.example.reverb").?);
    try std.testing.expect(factory.find("Reverb") == null);
    try std.testing.expect(factory.find("com.example.Reverb") == null);
}

test "reject a plugin without a GUI" {
    var instance: clap.Plugin = undefined;
    instance.getExtension = struct {
        fn f(_: *const clap.Plugin, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
            return null;
        }
    }.f;
    var plugin: Plugin = undefined;
    plugin.instance = &instance;
    try std.testing.expectError(error.NoEmbeddedEditor, plugin.createEditor(gui.window_api.cocoa));
}

test "check both editor dimensions at the size limits" {
    try std.testing.expect(Editor.isValidSize(1, Editor.max_dimension));
    try std.testing.expect(Editor.isValidSize(Editor.max_dimension, 1));
    try std.testing.expect(!Editor.isValidSize(0, 300));
    try std.testing.expect(!Editor.isValidSize(480, 0));
    try std.testing.expect(!Editor.isValidSize(Editor.max_dimension + 1, 300));
    try std.testing.expect(!Editor.isValidSize(480, Editor.max_dimension + 1));
}

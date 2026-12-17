const std = @import("std");
const clap = @import("clap");
const gui = clap.ext.gui;

lib: std.DynLib,
entry: *const clap.PluginEntry,
/// Owned by the plugin and valid until `close` is called.
descriptor: *const clap.Plugin.Descriptor,
instance: *const clap.Plugin,

/// For bundles, pass the bundle directory as `path` and its binary as `executable`.
/// `host` must remain valid until `close` returns.
pub fn open(
    path: [*:0]const u8,
    executable: [*:0]const u8,
    host: *const clap.Host,
) !@This() {
    var lib = std.DynLib.openZ(executable) catch return error.LibraryLoadFailed;
    errdefer lib.close();

    const entry = lib.lookup(*const clap.PluginEntry, "clap_entry") orelse return error.NoClapEntry;
    if (!entry.clap_version.isCompatible()) return error.IncompatibleClap;
    if (!entry.init(path)) return error.EntryInitFailed;
    errdefer entry.deinit();

    const raw = entry.getFactory(clap.factory.plugin.id) orelse return error.NoPluginFactory;
    const factory: *const clap.factory.plugin.Factory = @ptrCast(@alignCast(raw));
    if (factory.getPluginCount(factory) == 0) return error.NoPlugins;

    const descriptor = factory.getPluginDescriptor(factory, 0) orelse return error.InvalidDescriptor;
    if (!descriptor.clap_version.isCompatible()) return error.IncompatibleClap;
    if (descriptor.id[0] == 0 or descriptor.name[0] == 0) return error.InvalidDescriptor;

    const instance = factory.createPlugin(factory, host, descriptor.id) orelse return error.PluginCreateFailed;
    errdefer instance.destroy(instance);
    if (!instance.init(instance)) return error.PluginInitFailed;

    return .{ .lib = lib, .entry = entry, .descriptor = descriptor, .instance = instance };
}

pub fn close(self: *@This()) void {
    self.instance.destroy(self.instance);
    self.entry.deinit();
    self.lib.close();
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

pub fn createEditor(self: *const @This(), window_api: [*:0]const u8) !Editor {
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
    var host = try @import("Host.zig").init();
    defer host.deinit();
    try std.testing.expectError(error.NoClapEntry, open(path, path, &host.interface()));
}

test "reject a plugin without a GUI" {
    var instance: clap.Plugin = undefined;
    instance.getExtension = struct {
        fn f(_: *const clap.Plugin, _: [*:0]const u8) callconv(.c) ?*const anyopaque {
            return null;
        }
    }.f;
    var plugin: @This() = undefined;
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

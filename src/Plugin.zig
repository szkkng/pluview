const std = @import("std");
const clap = @import("clap");

lib: std.DynLib,
entry: *const clap.PluginEntry,
/// Owned by the plugin and valid until `close` is called.
descriptor: *const clap.Plugin.Descriptor,

pub fn open(path: [*:0]const u8, executable: [*:0]const u8) !@This() {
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

    return .{ .lib = lib, .entry = entry, .descriptor = descriptor };
}

pub fn close(self: *@This()) void {
    self.entry.deinit();
    self.lib.close();
}

test "reject a loadable library without clap_entry" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const path = "/usr/lib/libSystem.B.dylib";
    try std.testing.expectError(error.NoClapEntry, open(path, path));
}

const std = @import("std");
const Host = @import("Host.zig");
const Plugin = @import("Plugin.zig");
const geometry = @import("geometry.zig");
const Position = geometry.Position;
const Size = geometry.Size;
const platform = @import("platform.zig");
const Session = @This();

host: *Host,
editor: Plugin.Editor,
window: *const platform.Window,
size: Size,

/// Returns null if the editor closes during startup.
pub fn run(plugin: *const Plugin, host: *Host, previous: ?Position) !?Position {
    const loop = try platform.EventLoop.init();
    defer loop.deinit();

    const window = try platform.Window.init(plugin.descriptor.name, previous);
    defer window.deinit();
    const editor = try plugin.createEditor(platform.Window.api);
    defer editor.destroy();
    const size = try editorSize(host, editor, window.scale(), null) orelse return null;
    try window.setContentSize(size);

    var session: Session = .{
        .host = host,
        .editor = editor,
        .window = &window,
        .size = size,
    };
    host.resize_handler = .{ .context = &session, .apply = resize };
    defer host.resize_handler = null;

    window.place();
    const parent = try window.parent();
    try editor.setParent(&parent);
    if (host.isEditorClosed()) return null;

    try editor.show();
    if (host.isEditorClosed()) return null;
    defer if (!host.isEditorClosed()) editor.hide();

    try loop.run(&window, host.waker, &session, onWake, onScale);
    return window.position();
}

fn onWake(self: *Session) void {
    self.host.update(self.editor.plugin);
    if (self.host.isEditorClosed()) return platform.EventLoop.stop();

    const size = self.host.takePendingSize() orelse return;
    resize(self, size.width, size.height);
}

fn resize(context: *anyopaque, width: u32, height: u32) void {
    const self: *Session = @ptrCast(@alignCast(context));
    if (width == self.size.width and height == self.size.height) return;

    const previous = self.size;
    self.size = .{ .width = width, .height = height };
    self.window.setContentSize(self.size) catch |err| {
        self.size = previous;
        std.log.err("Cannot resize editor: {s}", .{@errorName(err)});
    };
}

fn onScale(self: *Session, scale: f64) Size {
    const size = editorSize(self.host, self.editor, scale, self.size) catch |err| {
        std.log.err("Cannot query scaled editor size: {s}", .{@errorName(err)});
        return self.size;
    };
    self.size = size orelse self.size;
    return self.size;
}

fn editorSize(
    host: *Host,
    editor: Plugin.Editor,
    scale: ?f64,
    current: ?Size,
) !?Size {
    if (host.isEditorClosed()) return null;

    if (scale) |factor| {
        // Without a handler, even main-thread resize requests are queued.
        // This lets us apply the new position and size together after set_scale.
        const handler = host.resize_handler;
        host.resize_handler = null;
        defer host.resize_handler = handler;

        const previous = host.takePendingSize() orelse current;
        const applied = editor.setScale(factor);
        if (host.isEditorClosed()) return null;
        if (host.takePendingSize()) |size| return size;
        if (!applied and previous != null) return previous;
    }

    const size = try editor.getSize();
    return if (host.isEditorClosed()) null else size;
}

test "prefer a resize requested during set_scale over a stale get_size" {
    const clap = @import("clap");
    const Gui = struct {
        fn request(api: *const clap.Host) bool {
            const raw = api.getExtension(api, clap.ext.gui.id).?;
            const gui: *const clap.ext.gui.Host = @ptrCast(@alignCast(raw));
            return gui.requestResize(api, 640, 400);
        }

        fn setScale(plugin: *const clap.Plugin, scale: f64) callconv(.c) bool {
            if (scale == 2) return request(@ptrCast(@alignCast(plugin.plugin_data.?)));
            return scale != 1;
        }

        fn getSize(_: *const clap.Plugin, width: *u32, height: *u32) callconv(.c) bool {
            width.* = 480;
            height.* = 300;
            return true;
        }
    };

    var host = try Host.init();
    defer host.deinit();
    var api = host.interface();
    var plugin: clap.Plugin = undefined;
    plugin.plugin_data = &api;
    var gui: clap.ext.gui.Plugin = undefined;
    gui.setScale = Gui.setScale;
    gui.getSize = Gui.getSize;

    const editor: Plugin.Editor = .{ .plugin = &plugin, .api = &gui };
    try std.testing.expect(Gui.request(&api));

    const initial = try editorSize(&host, editor, 1.5, null);
    try std.testing.expectEqual(Size{ .width = 480, .height = 300 }, initial.?);

    const resized = try editorSize(&host, editor, 2, initial);
    try std.testing.expectEqual(Size{ .width = 640, .height = 400 }, resized.?);
    try std.testing.expectEqual(resized, try editorSize(&host, editor, 1, resized));
    try std.testing.expect(host.takePendingSize() == null);
}

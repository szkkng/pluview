const Host = @import("Host.zig");
const Plugin = @import("Plugin.zig");
const Position = @import("Position.zig");
const platform = @import("platform.zig");
const Session = @This();

host: *Host,
editor: *Plugin.Editor,
window: *const platform.Window,

/// Returns null if the editor closes during startup.
pub fn run(plugin: *const Plugin, host: *Host, previous: ?Position) !?Position {
    const loop = try platform.EventLoop.init();
    defer loop.deinit();

    var editor = try plugin.createEditor(platform.Window.api);
    const window = platform.Window.init(
        plugin.descriptor.name,
        editor.width,
        editor.height,
    ) catch |err| {
        editor.destroy();
        return err;
    };
    // The parent window must outlive the editor.
    defer window.deinit();
    defer editor.destroy();
    if (host.isEditorClosed()) return null;

    var session: Session = .{
        .host = host,
        .editor = &editor,
        .window = &window,
    };
    host.resize_handler = .{ .context = &session, .apply = resize };
    defer host.resize_handler = null;

    window.place(previous);
    const parent = try window.parent();
    try editor.setParent(&parent);
    if (host.isEditorClosed()) return null;

    try editor.show();
    if (host.isEditorClosed()) return null;
    defer if (!host.isEditorClosed()) editor.hide();

    try loop.run(&window, host.waker, &session, onWake);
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
    if (width == self.editor.width and height == self.editor.height) return;

    self.editor.width = width;
    self.editor.height = height;
    self.window.setContentSize(width, height);
}

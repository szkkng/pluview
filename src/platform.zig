//! Main thread only, except for `MainThreadWaker.wake`.

const std = @import("std");
const testing = std.testing;

const impl = switch (@import("builtin").target.os.tag) {
    .macos => @import("platform/macos.zig"),
    .windows => @import("platform/windows.zig"),
    else => @compileError("unsupported platform"),
};

/// Keep the app alive from plugin loading through `Factory.deinit`.
pub const App = impl.App;

/// Wake requests may be coalesced. Requests made before the event loop
/// starts remain pending until it runs.
pub const MainThreadWaker = impl.MainThreadWaker;

/// Keep this scope alive from state restoration through the final parameter
/// flush and state save. End it before destroying the plugin.
pub const PluginScope = impl.PluginScope;

/// `init` selects the initial screen. Call `place` once the editor size is known.
/// The parent returned by `Window.parent` stays valid until `Window.deinit`.
/// `scale` returns null for window APIs that use logical coordinates.
pub const Window = impl.Window;

/// Initialize before creating the editor. `run` calls `onWake` on the
/// main thread until the window closes or `EventLoop.stop` is called.
/// On a DPI change, `onScale` returns the new client size in pixels.
pub const EventLoop = impl.EventLoop;

/// Pass the absolute plugin path. Loader failures write details to
/// `diagnostic`. The library stays loaded until process exit.
pub const loadEntry = impl.loadEntry;

test "report the loader error for an invalid CLAP binary" {
    const app = App.init();
    defer app.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const name = "Invalid.clap";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "invalid" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, name, testing.allocator);
    defer testing.allocator.free(path);

    var diagnostic: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostic.deinit();
    try testing.expectError(error.LibraryLoadFailed, loadEntry(testing.io, path, &diagnostic.writer));
    try testing.expect(diagnostic.written().len != 0);
}

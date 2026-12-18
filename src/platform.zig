//! Main thread only, except for `MainThreadWaker.wake`.

const impl = switch (@import("builtin").os.tag) {
    .macos => @import("platform/macos.zig"),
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

/// The parent returned by `Window.parent` stays valid until `Window.deinit`.
pub const Window = impl.Window;

/// Initialize before creating the editor. `run` calls `onWake` on the
/// main thread until the window closes or `EventLoop.stop` is called.
pub const EventLoop = impl.EventLoop;

/// The library stays loaded until process exit.
pub const loadEntry = impl.loadEntry;

/// Call immediately after `loadEntry` returns `error.LibraryLoadFailed`.
pub const libraryLoadError = impl.libraryLoadError;

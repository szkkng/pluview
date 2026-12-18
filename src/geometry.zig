/// Top-left corner of the window frame in platform-specific screen coordinates.
pub const Position = struct {
    x: i32,
    y: i32,
};

/// Editor dimensions in the window API's units (Win32 pixels or Cocoa points).
pub const Size = struct {
    width: u32,
    height: u32,
};

const std = @import("std");

pub const Id = *anyopaque;
const Sel = *opaque {};

extern fn objc_getClass(name: [*:0]const u8) ?Id;
extern fn sel_registerName(name: [*:0]const u8) Sel;
extern fn objc_msgSend() void;
extern fn objc_autoreleasePoolPush() Id;
extern fn objc_autoreleasePoolPop(pool: Id) void;

pub const pushPool = objc_autoreleasePoolPush;
pub const popPool = objc_autoreleasePoolPop;

pub fn class(comptime name: [:0]const u8) Id {
    return objc_getClass(name) orelse @panic("Missing class: " ++ name);
}

pub fn msg(comptime Result: type, receiver: Id, comptime name: [:0]const u8, args: anytype) Result {
    comptime std.debug.assert(std.mem.countScalar(u8, name, ':') == args.len);

    const values = .{ receiver, sel_registerName(name) } ++ args;
    const types = @typeInfo(@TypeOf(values)).@"struct".field_types;
    const Method = @Fn(types, &@splat(.{}), Result, .{ .@"callconv" = .c });
    const send: *const Method = @ptrCast(&objc_msgSend);
    return @call(.auto, send, values);
}

pub fn fromUtf8(bytes: [*:0]const u8) ?Id {
    return msg(?Id, class("NSString"), "stringWithUTF8String:", .{bytes});
}

test "ask NSString for its length" {
    const pool = pushPool();
    defer popPool(pool);

    const text = fromUtf8("pluview") orelse return error.InvalidString;
    try std.testing.expectEqual(@as(usize, 7), msg(usize, text, "length", .{}));
}

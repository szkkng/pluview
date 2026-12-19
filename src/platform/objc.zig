const std = @import("std");
const is_x86_64 = @import("builtin").target.cpu.arch == .x86_64;

pub const Id = *anyopaque;
pub const Sel = *opaque {};
pub const Bool = if (is_x86_64) i8 else bool;
pub const no: Bool = if (Bool == bool) false else 0;
pub const yes: Bool = if (Bool == bool) true else 1;

extern fn objc_getClass(name: [*:0]const u8) ?Id;
extern fn objc_allocateClassPair(base: Id, name: [*:0]const u8, extra_bytes: usize) ?Id;
extern fn objc_registerClassPair(cls: Id) void;
extern fn objc_disposeClassPair(cls: Id) void;
extern fn class_addMethod(cls: Id, selector: Sel, implementation: *const anyopaque, types: [*:0]const u8) Bool;
extern fn sel_registerName(name: [*:0]const u8) Sel;
extern fn objc_msgSend() void;
extern fn objc_msgSend_stret() void;
extern fn objc_autoreleasePoolPush() Id;
extern fn objc_autoreleasePoolPop(pool: Id) void;

pub const sel = sel_registerName;
pub const pushPool = objc_autoreleasePoolPush;
pub const popPool = objc_autoreleasePoolPop;

pub fn class(comptime name: [:0]const u8) Id {
    return objc_getClass(name) orelse @panic("Missing class: " ++ name);
}

pub const Method = struct {
    selector: [*:0]const u8,
    implementation: *const anyopaque,
    types: [*:0]const u8,
};

/// The class remains registered until process exit, so `name` cannot be reused.
pub fn subclass(
    comptime base: [:0]const u8,
    name: [*:0]const u8,
    methods: []const Method,
) !Id {
    const cls = objc_allocateClassPair(class(base), name, 0) orelse return error.ClassAllocationFailed;
    errdefer objc_disposeClassPair(cls);
    for (methods) |method| {
        const selector = sel_registerName(method.selector);
        if (class_addMethod(cls, selector, method.implementation, method.types) == no) return error.MethodRegistrationFailed;
    }
    objc_registerClassPair(cls);
    return cls;
}

/// Asserts at comptime that `name` contains one colon per argument in `args`.
/// Assumes `Result` and the argument types match the method's ABI.
pub fn msg(
    comptime Result: type,
    receiver: Id,
    comptime name: [:0]const u8,
    args: anytype,
) Result {
    comptime std.lang.assert(std.mem.countScalar(u8, name, ':') == args.len);

    const values = .{ receiver, sel_registerName(name) } ++ args;
    const types = @typeInfo(@TypeOf(values)).@"struct".field_types;
    const Signature = @Fn(types, &@splat(.{}), Result, .{ .@"callconv" = .c });
    // On Intel Macs, large structs such as NSRect use a hidden return pointer.
    const send: *const Signature = if (comptime is_x86_64 and @sizeOf(Result) > 16)
        @ptrCast(&objc_msgSend_stret)
    else
        @ptrCast(&objc_msgSend);
    return @call(.auto, send, values);
}

pub fn release(object: Id) void {
    msg(void, object, "release", .{});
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

test "send an Objective-C message to a Zig method" {
    const pool = pushPool();
    defer popPool(pool);

    const Handler = struct {
        fn echo(_: Id, _: Sel, value: Id) callconv(.c) Id {
            return value;
        }
    };
    const cls = try subclass(
        "NSObject",
        "PluviewTestObject",
        &.{.{ .selector = "echo:", .implementation = &Handler.echo, .types = "@@:@" }},
    );
    const object = msg(Id, cls, "new", .{});
    defer release(object);
    const value = fromUtf8("pluview") orelse return error.InvalidString;
    try std.testing.expectEqual(value, msg(Id, object, "echo:", .{value}));
}

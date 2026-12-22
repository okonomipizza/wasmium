//! By convention, root.zig is the root source file when making a package.
const std = @import("std");
const Io = std.Io;

pub const value = @import("value.zig");
pub const reader = @import("reader.zig");
pub const module = @import("module.zig");
pub const decoder = @import("decoder.zig");
pub const store = @import("store.zig");
pub const instr = @import("instr.zig");
pub const interp = @import("interp.zig");
pub const instance = @import("instance.zig");
pub const wasi = @import("wasi.zig");
pub const engine = @import("engine.zig");
pub const snapshot = @import("snapshot.zig");
pub const validator = @import("validator.zig");

/// This is a documentation comment to explain the `printAnotherMessage` function below.
///
/// Accepting an `Io.Writer` instance is a handy way to write reusable code.
pub fn printAnotherMessage(writer: *Io.Writer) Io.Writer.Error!void {
    try writer.print("Run `zig build test` to run the tests.\n", .{});
}

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}

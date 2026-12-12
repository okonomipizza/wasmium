const std = @import("std");

/// WebAssembly の値型（core spec）。
///
/// まずは MVP の 4 型のみ。後で以下を追加予定:
///   - v128（SIMD）
///   - funcref / externref（reference types）
pub const ValType = enum(u8) {
    i32,
    i64,
    f32,
    f64,

    /// バイナリ形式の 1 バイトからデコードする。
    /// 0x7F=i32, 0x7E=i64, 0x7D=f32, 0x7C=f64。
    pub fn fromByte(byte: u8) error{InvalidValueType}!ValType {
        return switch (byte) {
            0x7F => .i32,
            0x7E => .i64,
            0x7D => .f32,
            0x7C => .f64,
            else => error.InvalidValueType,
        };
    }

    /// バイナリ形式の 1 バイトにエンコードする。
    pub fn toByte(self: ValType) u8 {
        return switch (self) {
            .i32 => 0x7F,
            .i64 => 0x7E,
            .f32 => 0x7D,
            .f64 => 0x7C,
        };
    }
};

/// 実行時の値。タグが `ValType` と一致する tagged union。
///
/// パフォーマンス最適化（タグ無し union + 命令ごとに型既知）は
/// core が動いてから検討する。
pub const Value = union(ValType) {
    i32: i32,
    i64: i64,
    f32: f32,
    f64: f64,

    /// この値の型タグを返す。
    pub fn valType(self: Value) ValType {
        return std.meta.activeTag(self);
    }

    /// WebAssembly spec に基づく等値比較。
    ///
    /// - 整数はビット等値（2 の補数表現なので数値等値と一致）。
    /// - 浮動小数点数は IEEE 754 の等値（NaN != NaN、+0 == -0）。
    /// - 型が異なる値は等値にならない。
    pub fn eql(self: Value, other: Value) bool {
        if (self.valType() != other.valType()) return false;
        return switch (self) {
            .i32 => |v| v == other.i32,
            .i64 => |v| v == other.i64,
            .f32 => |v| v == other.f32,
            .f64 => |v| v == other.f64,
        };
    }

    /// デバッグ・テスト向けの表示。
    pub fn format(
        self: Value,
        comptime _: []const u8,
        _: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        switch (self) {
            .i32 => |v| try writer.print("i32({d})", .{v}),
            .i64 => |v| try writer.print("i64({d})", .{v}),
            .f32 => |v| try writer.print("f32({d})", .{v}),
            .f64 => |v| try writer.print("f64({d})", .{v}),
        }
    }
};

const testing = std.testing;

test "valType returns the correct tag" {
    try testing.expectEqual(ValType.i32, (Value{ .i32 = 1 }).valType());
    try testing.expectEqual(ValType.i64, (Value{ .i64 = 1 }).valType());
    try testing.expectEqual(ValType.f32, (Value{ .f32 = 1.0 }).valType());
    try testing.expectEqual(ValType.f64, (Value{ .f64 = 1.0 }).valType());
}

test "integer equality" {
    const a = Value{ .i32 = 42 };
    const b = Value{ .i32 = 42 };
    const c = Value{ .i32 = -1 };
    try testing.expect(a.eql(b));
    try testing.expect(!a.eql(c));
}

test "values of different types are not equal" {
    try testing.expect(!(Value{ .i32 = 42 }).eql(Value{ .i64 = 42 }));
}

test "f64 NaN is not equal to itself" {
    const nan = Value{ .f64 = std.math.nan(f64) };
    try testing.expect(!nan.eql(nan));
}

test "f32 +0 and -0 are equal" {
    const p0 = Value{ .f32 = 0.0 };
    const n0 = Value{ .f32 = -0.0 };
    try testing.expect(p0.eql(n0));
}

test "ValType byte roundtrip" {
    const cases = [_]u8{ 0x7F, 0x7E, 0x7D, 0x7C };
    for (cases) |b| {
        const t = try ValType.fromByte(b);
        try testing.expectEqual(b, t.toByte());
    }
}

test "ValType fromByte rejects invalid byte" {
    try testing.expectError(error.InvalidValueType, ValType.fromByte(0x7B));
    try testing.expectError(error.InvalidValueType, ValType.fromByte(0x00));
}

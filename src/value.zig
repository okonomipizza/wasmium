const std = @import("std");
const store = @import("store.zig");

/// WebAssembly の値型（core spec）。
///
/// MVP の 4 型に加え、参照型（reference types）の funcref / externref を持つ。
/// 後で v128（SIMD）を追加予定。
pub const ValType = enum(u8) {
    i32,
    i64,
    f32,
    f64,
    funcref,
    externref,
    v128,

    /// バイナリ形式の 1 バイトからデコードする。
    /// 0x7F=i32, 0x7E=i64, 0x7D=f32, 0x7C=f64, 0x70=funcref, 0x6F=externref, 0x7B=v128。
    pub fn fromByte(byte: u8) error{InvalidValueType}!ValType {
        return switch (byte) {
            0x7F => .i32,
            0x7E => .i64,
            0x7D => .f32,
            0x7C => .f64,
            0x70 => .funcref,
            0x6F => .externref,
            0x7B => .v128,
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
            .funcref => 0x70,
            .externref => 0x6F,
            .v128 => 0x7B,
        };
    }

    /// 参照型（funcref / externref）かどうか。
    pub fn isRef(self: ValType) bool {
        return self == .funcref or self == .externref;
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
    /// 関数参照。null は ref.null。`store.FuncAddr` は u32。
    funcref: ?store.FuncAddr,
    /// 外部参照（ホスト不透明参照）。null は ref.null。
    externref: ?*anyopaque,
    /// 128 ビットベクトル。16 バイトの生ビット列（レーン解釈前の即値そのまま）。
    v128: [16]u8,

    /// この値の型タグを返す。
    pub fn valType(self: Value) ValType {
        return std.meta.activeTag(self);
    }

    /// WebAssembly spec に基づく等値比較。
    ///
    /// - 整数はビット等値（2 の補数表現なので数値等値と一致）。
    /// - 浮動小数点数は IEEE 754 の等値（NaN != NaN、+0 == -0）。
    /// - 参照はポインタ等値（externref の等値はホスト定義だが、ここでは同一ポインタ）。
    /// - 型が異なる値は等値にならない。
    pub fn eql(self: Value, other: Value) bool {
        if (self.valType() != other.valType()) return false;
        return switch (self) {
            .i32 => |v| v == other.i32,
            .i64 => |v| v == other.i64,
            .f32 => |v| v == other.f32,
            .f64 => |v| v == other.f64,
            .funcref => |v| v == other.funcref,
            .externref => |v| v == other.externref,
            .v128 => |v| std.mem.eql(u8, &v, &other.v128),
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
            .funcref => |v| {
                if (v) |a| try writer.print("funcref({d})", .{a}) else try writer.writeAll("funcref(null)");
            },
            .externref => |v| {
                if (v) |p| try writer.print("externref({x})", .{@intFromPtr(p)}) else try writer.writeAll("externref(null)");
            },
            .v128 => |v| try writer.print("v128({s})", .{std.fmt.fmtSliceHexLower(&v)}),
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
    const cases = [_]u8{ 0x7F, 0x7E, 0x7D, 0x7C, 0x70, 0x6F, 0x7B };
    for (cases) |b| {
        const t = try ValType.fromByte(b);
        try testing.expectEqual(b, t.toByte());
    }
}

test "ValType funcref and externref decode" {
    try testing.expectEqual(ValType.funcref, try ValType.fromByte(0x70));
    try testing.expectEqual(ValType.externref, try ValType.fromByte(0x6F));
    try testing.expectEqual(ValType.v128, try ValType.fromByte(0x7B));
    try testing.expectEqual(@as(u8, 0x70), ValType.funcref.toByte());
    try testing.expectEqual(@as(u8, 0x6F), ValType.externref.toByte());
    try testing.expectEqual(@as(u8, 0x7B), ValType.v128.toByte());
}

test "ValType isRef" {
    try testing.expect(ValType.funcref.isRef());
    try testing.expect(ValType.externref.isRef());
    try testing.expect(!ValType.i32.isRef());
}

test "ValType fromByte rejects invalid byte" {
    try testing.expectError(error.InvalidValueType, ValType.fromByte(0x00));
    try testing.expectError(error.InvalidValueType, ValType.fromByte(0x6E));
}

test "reference values are equal by identity" {
    try testing.expect((Value{ .funcref = null }).eql(Value{ .funcref = null }));
    try testing.expect((Value{ .funcref = 7 }).eql(Value{ .funcref = 7 }));
    try testing.expect(!(Value{ .funcref = 7 }).eql(Value{ .funcref = 8 }));
    try testing.expect((Value{ .externref = null }).eql(Value{ .externref = null }));
}

test "v128 values are equal by bit pattern" {
    const a = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const b = [16]u8{ 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1 };
    try testing.expect((Value{ .v128 = a }).eql(Value{ .v128 = a }));
    try testing.expect(!(Value{ .v128 = a }).eql(Value{ .v128 = b }));
}

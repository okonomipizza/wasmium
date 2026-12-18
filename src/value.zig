const std = @import("std");
const store = @import("store.zig");
const reader = @import("reader.zig");

const Reader = reader.Reader;

/// ヒープ型（Wasm 3.0 の GC / 型付き参照）。
///
/// 抽象ヒープ型（func/extern/any/eq/i31/struct/array/exn とそれらの
/// bottom 型）または型インデックス（再帰グループ内の型定義を指す）を表す。
pub const HeapType = union(enum) {
    exn,
    array,
    struct_,
    i31,
    eq,
    any,
    extern_,
    func,
    none,
    noextern,
    nofunc,
    noexn,
    /// 型インデックス（モジュールの型空間を指す）。
    type_idx: u32,
};

/// 参照型: null 許容フラグ + ヒープ型。
pub const RefType = struct {
    nullable: bool,
    heap_type: HeapType,
};

/// WebAssembly の値型（core spec + Wasm 3.0 typed references）。
///
/// 数値型・v128 に加え、参照型は「null 許容フラグ + ヒープ型」を持つ。
/// 従来の funcref / externref は `(ref null func)` / `(ref null extern)` の
/// 短縮形（`ValType.funcref` / `ValType.externref` 定数）。
pub const ValType = union(enum) {
    i32,
    i64,
    f32,
    f64,
    v128,
    ref: RefType,

    /// `funcref` = `(ref null func)`。
    pub const funcref: ValType = .{ .ref = .{ .nullable = true, .heap_type = .func } };
    /// `externref` = `(ref null extern)`。
    pub const externref: ValType = .{ .ref = .{ .nullable = true, .heap_type = .extern_ } };

    /// 参照型かどうか。
    pub fn isRef(self: ValType) bool {
        return self == .ref;
    }

    /// 2 つの値型が等しいか（null 許容フラグとヒープ型の両方を比較）。
    pub fn eql(a: ValType, b: ValType) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .i32, .i64, .f32, .f64, .v128 => true,
            .ref => |ra| ra.nullable == b.ref.nullable and heapTypeEql(ra.heap_type, b.ref.heap_type),
        };
    }
};

/// 2 つのヒープ型が等しいか。
pub fn heapTypeEql(a: HeapType, b: HeapType) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .type_idx => |x| x == b.type_idx,
        else => true,
    };
}

/// ヒープ型・値型のバイナリデコードエラー。
pub const DecodeError = error{InvalidValueType} || reader.Error;

/// バイナリ形式の抽象ヒープ型バイト（0x69..=0x74）をデコードする。
/// 範囲外は null。
fn abstractHeapType(byte: u8) ?HeapType {
    return switch (byte) {
        0x69 => .exn,
        0x6A => .array,
        0x6B => .struct_,
        0x6C => .i31,
        0x6D => .eq,
        0x6E => .any,
        0x6F => .extern_,
        0x70 => .func,
        0x71 => .none,
        0x72 => .noextern,
        0x73 => .nofunc,
        0x74 => .noexn,
        else => null,
    };
}

/// ヒープ型を読む。抽象ヒープ型は 1 バイト（0x69..=0x74）、それ以外は
/// 非負の s33 型インデックス。
pub fn readHeapType(r: *Reader) DecodeError!HeapType {
    const b = try r.peekByte();
    if (abstractHeapType(b)) |ht| {
        _ = try r.readByte();
        return ht;
    }
    // 抽象ヒープ型の 1 バイト値は s33 では負値になるため、ここに来るのは
    // 型インデックス（非負 s33）または不正な先頭バイト。
    const x = try r.readSleb33();
    if (x < 0 or x > std.math.maxInt(u32)) return error.InvalidValueType;
    return .{ .type_idx = @intCast(x) };
}

/// 値型を読む（Wasm 3.0 の valtype 符号化）。
///
/// - 0x7F/0x7E/0x7D/0x7C: i32/i64/f32/f64
/// - 0x7B: v128
/// - 0x63 ht: `(ref null ht)`
/// - 0x64 ht: `(ref ht)`
/// - 0x69..=0x74 (抽象ヒープ型): `(ref null ht)` の短縮形
///   （0x70 = funcref, 0x6F = externref など）
pub fn readValType(r: *Reader) DecodeError!ValType {
    const b = try r.peekByte();
    switch (b) {
        0x7F => {
            _ = try r.readByte();
            return .i32;
        },
        0x7E => {
            _ = try r.readByte();
            return .i64;
        },
        0x7D => {
            _ = try r.readByte();
            return .f32;
        },
        0x7C => {
            _ = try r.readByte();
            return .f64;
        },
        0x7B => {
            _ = try r.readByte();
            return .v128;
        },
        0x63 => {
            _ = try r.readByte();
            return .{ .ref = .{ .nullable = true, .heap_type = try readHeapType(r) } };
        },
        0x64 => {
            _ = try r.readByte();
            return .{ .ref = .{ .nullable = false, .heap_type = try readHeapType(r) } };
        },
        else => {
            if (abstractHeapType(b) != null) {
                return .{ .ref = .{ .nullable = true, .heap_type = try readHeapType(r) } };
            }
            return error.InvalidValueType;
        },
    }
}

/// 参照型（reftype）を読み、参照型でなければエラーにする。
pub fn readRefType(r: *Reader) DecodeError!ValType {
    const t = try readValType(r);
    if (!t.isRef()) return error.InvalidValueType;
    return t;
}

/// 実行時の値のタグ。`ValType` から分離したコンパクトな列挙型。
/// 順序は snapshot のタグ値と一致させる（既存タグ 0..6 は変更しない）。
pub const ValueTag = enum(u8) {
    i32,
    i64,
    f32,
    f64,
    funcref,
    externref,
    v128,
    /// GC struct インスタンス参照（`store.StructAddr`）。
    struct_ref,
    /// GC array インスタンス参照（`store.ArrayAddr`）。
    array_ref,
    /// 31 ビット整数参照（下位 31 ビットのみ使用）。
    i31,
    /// 例外（exn）インスタンス参照（`store.ExnAddr`）。
    exnref,
};

/// 実行時の値。タグが `ValueTag` の tagged union。
///
/// パフォーマンス最適化（タグ無し union + 命令ごとに型既知）は
/// core が動いてから検討する。
pub const Value = union(ValueTag) {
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
    /// struct インスタンス参照。null は ref.null（funcref null）で表す。
    struct_ref: ?store.StructAddr,
    /// array インスタンス参照。null は ref.null（funcref null）で表す。
    array_ref: ?store.ArrayAddr,
    /// 31 ビット整数参照。下位 31 ビットを符号なしで保持する。
    i31: u31,
    /// 例外（exn）インスタンス参照。null は ref.null（funcref null）で表す。
    exnref: ?store.ExnAddr,

    /// この値の型を返す（参照型は null 許容の funcref / externref として扱う）。
    pub fn valType(self: Value) ValType {
        return switch (self) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .funcref => ValType.funcref,
            .externref => ValType.externref,
            .v128 => .v128,
            .struct_ref => ValType{ .ref = .{ .nullable = true, .heap_type = .struct_ } },
            .array_ref => ValType{ .ref = .{ .nullable = true, .heap_type = .array } },
            .i31 => ValType{ .ref = .{ .nullable = true, .heap_type = .i31 } },
            .exnref => ValType{ .ref = .{ .nullable = true, .heap_type = .exn } },
        };
    }

    /// WebAssembly spec に基づく等値比較。
    ///
    /// - 整数はビット等値（2 の補数表現なので数値等値と一致）。
    /// - 浮動小数点数は IEEE 754 の等値（NaN != NaN、+0 == -0）。
    /// - 参照はポインタ等値（externref の等値はホスト定義だが、ここでは同一ポインタ）。
    /// - 型が異なる値は等値にならない。
    pub fn eql(self: Value, other: Value) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .i32 => |v| v == other.i32,
            .i64 => |v| v == other.i64,
            .f32 => |v| v == other.f32,
            .f64 => |v| v == other.f64,
            .funcref => |v| v == other.funcref,
            .externref => |v| v == other.externref,
            .v128 => |v| std.mem.eql(u8, &v, &other.v128),
            .struct_ref => |v| v == other.struct_ref,
            .array_ref => |v| v == other.array_ref,
            .i31 => |v| v == other.i31,
            .exnref => |v| v == other.exnref,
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
            .struct_ref => |v| {
                if (v) |a| try writer.print("struct_ref({d})", .{a}) else try writer.writeAll("struct_ref(null)");
            },
            .array_ref => |v| {
                if (v) |a| try writer.print("array_ref({d})", .{a}) else try writer.writeAll("array_ref(null)");
            },
            .i31 => |v| try writer.print("i31({d})", .{v}),
            .exnref => |v| {
                if (v) |a| try writer.print("exnref({d})", .{a}) else try writer.writeAll("exnref(null)");
            },
        }
    }
};

/// ヒープ型 `ht` に対する参照 null の実行時表現を返す。
///
/// validator 不在のため、extern 系以外のヒープ型（func / 型インデックス /
/// GC・exn 型）の null は現時点では一律 funcref null で表す。
/// instantiation の const 式・`ref.null` 実行・型付き参照ローカルの
/// ゼロ値で同じ規則を共有するためにここに集約する。
pub fn nullValueForHeapType(ht: HeapType) Value {
    return switch (ht) {
        .extern_, .noextern => .{ .externref = null },
        else => .{ .funcref = null },
    };
}

const testing = std.testing;

test "valType returns the correct tag" {
    try testing.expect((@as(ValType, .i32)).eql((Value{ .i32 = 1 }).valType()));
    try testing.expect((@as(ValType, .i64)).eql((Value{ .i64 = 1 }).valType()));
    try testing.expect((@as(ValType, .f32)).eql((Value{ .f32 = 1.0 }).valType()));
    try testing.expect((@as(ValType, .f64)).eql((Value{ .f64 = 1.0 }).valType()));
    try testing.expectEqual(ValType.funcref, (Value{ .funcref = null }).valType());
    try testing.expectEqual(ValType.externref, (Value{ .externref = null }).valType());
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

fn decodeVal(bytes: []const u8) !ValType {
    var r = Reader.init(bytes);
    const t = try readValType(&r);
    try testing.expect(r.eof());
    return t;
}

test "ValType decodes numeric and v128 types" {
    try testing.expect((@as(ValType, .i32)).eql(try decodeVal(&.{0x7F})));
    try testing.expect((@as(ValType, .i64)).eql(try decodeVal(&.{0x7E})));
    try testing.expect((@as(ValType, .f32)).eql(try decodeVal(&.{0x7D})));
    try testing.expect((@as(ValType, .f64)).eql(try decodeVal(&.{0x7C})));
    try testing.expect((@as(ValType, .v128)).eql(try decodeVal(&.{0x7B})));
}

test "ValType decodes abstract heap type shorthands" {
    try testing.expect(ValType.funcref.eql(try decodeVal(&.{0x70})));
    try testing.expect(ValType.externref.eql(try decodeVal(&.{0x6F})));
    const anyref = ValType{ .ref = .{ .nullable = true, .heap_type = .any } };
    try testing.expect(anyref.eql(try decodeVal(&.{0x6E})));
    const nofunc_ref = ValType{ .ref = .{ .nullable = true, .heap_type = .nofunc } };
    try testing.expect(nofunc_ref.eql(try decodeVal(&.{0x73})));
}

test "ValType decodes ref and ref null with heap types" {
    // 0x63 ht = (ref null ht)
    const null_any = ValType{ .ref = .{ .nullable = true, .heap_type = .any } };
    try testing.expect(null_any.eql(try decodeVal(&.{ 0x63, 0x6E })));
    const null_exn = ValType{ .ref = .{ .nullable = true, .heap_type = .exn } };
    try testing.expect(null_exn.eql(try decodeVal(&.{ 0x63, 0x69 })));
    // 0x64 ht = (ref ht)
    const non_null_struct = ValType{ .ref = .{ .nullable = false, .heap_type = .struct_ } };
    try testing.expect(non_null_struct.eql(try decodeVal(&.{ 0x64, 0x6B })));
    // 型インデックス（s33）: 5 = 0x05、300 = 0xAC 0x02。
    const null_idx5 = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 5 } } };
    try testing.expect(null_idx5.eql(try decodeVal(&.{ 0x63, 0x05 })));
    const non_null_idx300 = ValType{ .ref = .{ .nullable = false, .heap_type = .{ .type_idx = 300 } } };
    try testing.expect(non_null_idx300.eql(try decodeVal(&.{ 0x64, 0xAC, 0x02 })));
}

test "ValType decode rejects invalid bytes" {
    try testing.expectError(error.InvalidValueType, decodeVal(&.{0x00}));
    try testing.expectError(error.InvalidValueType, decodeVal(&.{0x7A}));
    // 0x63 に続くヒープ型が不正（0x00 は s33 の 0 で有効な typeidx なので、
    // 負になる 0x7F を不正なヒープ型として使う）。
    try testing.expectError(error.InvalidValueType, decodeVal(&.{ 0x63, 0x7F }));
}

test "readRefType rejects non-reference types" {
    var r = Reader.init(&.{0x7F});
    try testing.expectError(error.InvalidValueType, readRefType(&r));
    var buf = [_]u8{ 0x64, 0x6B };
    var r2 = Reader.init(&buf);
    const t = try readRefType(&r2);
    try testing.expect(t.isRef());
}

test "ValType isRef" {
    try testing.expect(ValType.funcref.isRef());
    try testing.expect(ValType.externref.isRef());
    const non_null_func = ValType{ .ref = .{ .nullable = false, .heap_type = .func } };
    try testing.expect(non_null_func.isRef());
    try testing.expect(!(@as(ValType, .i32)).isRef());
    try testing.expect(!(@as(ValType, .v128)).isRef());
}

test "all abstract heap type bytes decode" {
    const cases = [_]struct { byte: u8, expected: HeapType }{
        .{ .byte = 0x69, .expected = .exn },
        .{ .byte = 0x6A, .expected = .array },
        .{ .byte = 0x6B, .expected = .struct_ },
        .{ .byte = 0x6C, .expected = .i31 },
        .{ .byte = 0x6D, .expected = .eq },
        .{ .byte = 0x6E, .expected = .any },
        .{ .byte = 0x6F, .expected = .extern_ },
        .{ .byte = 0x70, .expected = .func },
        .{ .byte = 0x71, .expected = .none },
        .{ .byte = 0x72, .expected = .noextern },
        .{ .byte = 0x73, .expected = .nofunc },
        .{ .byte = 0x74, .expected = .noexn },
    };
    for (cases) |c| {
        var r1 = Reader.init(&.{c.byte});
        const ht = try readHeapType(&r1);
        try testing.expect(heapTypeEql(ht, c.expected));
        const expected_vt = ValType{ .ref = .{ .nullable = true, .heap_type = c.expected } };
        var r2 = Reader.init(&.{c.byte});
        try testing.expect(expected_vt.eql(try readValType(&r2)));
    }
}

test "nullValueForHeapType maps extern heap types to externref" {
    const extern_null = Value{ .externref = null };
    const func_null = Value{ .funcref = null };
    try testing.expect(nullValueForHeapType(.extern_).eql(extern_null));
    try testing.expect(nullValueForHeapType(.noextern).eql(extern_null));
    try testing.expect(nullValueForHeapType(.func).eql(func_null));
    try testing.expect(nullValueForHeapType(.nofunc).eql(func_null));
    try testing.expect(nullValueForHeapType(.any).eql(func_null));
    try testing.expect(nullValueForHeapType(.{ .type_idx = 3 }).eql(func_null));
}

test "ValType eql compares nullable flag and heap type" {
    const null_func = ValType{ .ref = .{ .nullable = true, .heap_type = .func } };
    const non_null_func = ValType{ .ref = .{ .nullable = false, .heap_type = .func } };
    try testing.expect(ValType.funcref.eql(null_func));
    try testing.expect(!ValType.funcref.eql(non_null_func));
    try testing.expect(!ValType.funcref.eql(ValType.externref));
    const idx0 = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 0 } } };
    const idx1 = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    try testing.expect(!idx0.eql(idx1));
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

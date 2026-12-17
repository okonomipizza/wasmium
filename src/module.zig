const std = @import("std");
const value = @import("value.zig");

pub const ValType = value.ValType;

/// メモリ・テーブルのアドレス（インデックス）型。
/// memory32/table32 は `.i32`、memory64/table64 は `.i64`。
pub const AddrType = enum { i32, i64 };

/// テーブル・メモリのサイズ制限。
/// `max` が null の場合は上限なし。
/// `addr_type` はアドレス空間のビット幅（既定は 32 ビット）。
pub const Limits = struct {
    min: u64,
    max: ?u64,
    addr_type: AddrType = .i32,
};

/// 関数型（引数と戻り値の値型の列）。
pub const FuncType = struct {
    params: []const ValType,
    results: []const ValType,

    /// 型の等価性（引数・戻り値の列が一致するか）。
    pub fn eql(self: FuncType, other: FuncType) bool {
        return valTypeSliceEql(self.params, other.params) and
            valTypeSliceEql(self.results, other.results);
    }
};

fn valTypeSliceEql(a: []const ValType, b: []const ValType) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!x.eql(y)) return false;
    }
    return true;
}

/// ストレージ型（struct / array のフィールド型）。
/// 値型に加え、パックされた i8 / i16 を持つ。
pub const StorageType = union(enum) {
    i8,
    i16,
    val: ValType,

    pub fn eql(a: StorageType, b: StorageType) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .i8, .i16 => true,
            .val => |v| v.eql(b.val),
        };
    }
};

/// フィールド型（ストレージ型 + 可変性）。
pub const FieldType = struct {
    storage: StorageType,
    mutable: bool,

    pub fn eql(a: FieldType, b: FieldType) bool {
        return a.mutable == b.mutable and a.storage.eql(b.storage);
    }
};

/// struct 複合型。
pub const StructType = struct {
    fields: []const FieldType,
};

/// array 複合型。
pub const ArrayType = struct {
    field: FieldType,
};

/// 複合型（型セクションの 1 エントリが持つ型本体）。
pub const CompositeType = union(enum) {
    func: FuncType,
    struct_: StructType,
    array: ArrayType,

    pub fn eql(a: CompositeType, b: CompositeType) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .func => |f| f.eql(b.func),
            .struct_ => |s| blk: {
                if (s.fields.len != b.struct_.fields.len) break :blk false;
                for (s.fields, b.struct_.fields) |x, y| {
                    if (!x.eql(y)) break :blk false;
                }
                break :blk true;
            },
            .array => |arr| arr.field.eql(b.array.field),
        };
    }
};

/// サブタイプ定義（final フラグ + スーパータイプ列 + 複合型）。
/// 型セクションの型インデックス空間はこの列の添字で表される。
pub const SubType = struct {
    final: bool = true,
    /// 直接のスーパータイプの型インデックス列（型空間内）。
    supertypes: []const u32 = &.{},
    composite: CompositeType,

    pub fn isFunc(self: SubType) bool {
        return std.meta.activeTag(self.composite) == .func;
    }

    /// 複合型（実体）が等しいか。final / supertypes も含めて比較する。
    pub fn eql(a: SubType, b: SubType) bool {
        if (a.final != b.final) return false;
        if (!std.mem.eql(u32, a.supertypes, b.supertypes)) return false;
        return a.composite.eql(b.composite);
    }
};

/// 再帰型グループの境界（型インデックス空間上の範囲）。
pub const RecGroup = struct {
    /// グループ先頭の型インデックス。
    start: u32,
    /// グループに含まれる型の数。
    count: u32,
};

/// テーブル型。要素型（funcref/externref）とサイズ制限。
pub const TableType = struct {
    elem_type: ValType,
    limits: Limits,
};

/// メモリ型。MVP では 32 ビットアドレス（memory32）のみ。
pub const MemType = struct {
    limits: Limits,
};

/// グローバル変数の型（値型 + 可変性）。
pub const GlobalType = struct {
    val_type: ValType,
    mutable: bool,
};

/// インポートの種類。
pub const ImportDesc = union(enum) {
    func: u32, // 型インデックス
    table: TableType,
    mem: MemType,
    global: GlobalType,
};

pub const Import = struct {
    module: []const u8,
    name: []const u8,
    desc: ImportDesc,
};

/// エクスポートの種類（対象インデックス）。
pub const ExportDesc = union(enum) {
    func: u32,
    table: u32,
    mem: u32,
    global: u32,
};

pub const Export = struct {
    name: []const u8,
    desc: ExportDesc,
};

/// グローバル変数（型 + 初期化式）。
/// `init` は初期化式の生バイト列（命令デコードは後回し）。
pub const Global = struct {
    type: GlobalType,
    init: []const u8,
};

/// code セクションのローカル変数宣言（count 個の val_type の圧縮表現）。
pub const LocalDecl = struct {
    count: u32,
    val_type: ValType,
};

/// 関数ボディ。`code` は命令の生バイト列（末尾の 0x0B を含む）。
pub const FunctionBody = struct {
    locals: []const LocalDecl,
    code: []const u8,
};

/// データ/要素セグメントの適用モード。
pub const SegMode = enum {
    /// インスタンス化時に即時適用され、適用後は dropped になる。
    active,
    /// 実行時に memory.init / table.init から参照できる。
    passive,
    /// elem 専用。elem.drop のみ参照でき、table.init からは参照できない。
    declarative,
};

/// 要素セグメントの初期化表現。
pub const Elem = struct {
    /// 適用モード。passive / declarative では table_idx / offset は使わない。
    mode: SegMode,
    /// 適用先テーブルインデックス（active のみ。flag 0/4 は 0、flag 6 は明示）。
    table_idx: u32,
    /// オフセット（const 式、active のみ）。
    offset: []const u8,
    /// 要素の表現: funcidx ベクタ（flag 0/1/2/3）or 式ベクタ（flag 4/6）。
    init: Init,

    pub const Init = union(enum) {
        /// 関数インデックスの列。
        funcs: []const u32,
        /// 各要素は const 式の生バイト列（末尾 0x0B を含む）。
        exprs: []const []const u8,
    };
};

/// データセグメント。
pub const Data = struct {
    /// 適用モード。passive では mem_idx / offset は使わない。
    mode: SegMode,
    /// 適用先メモリインデックス（active のみ。flag 0 は 0、flag 2 は明示）。
    mem_idx: u32,
    /// オフセット（const 式、active のみ）。
    offset: []const u8,
    /// データ本体。
    bytes: []const u8,
};

/// デコード済みモジュールの静的表現。
///
/// 各スライスはデコーダに渡したアロケータが所有する。
/// data count / tag セクションは後で追加する。
pub const Module = struct {
    /// 型セクションの型定義（インデックス空間はこの列の添字）。
    types: []const SubType,
    /// 再帰型グループの境界（型セクション順）。
    rec_groups: []const RecGroup = &.{},
    imports: []const Import,
    /// 定義された各関数の型インデックス（function セクション）。
    funcs: []const u32,
    tables: []const TableType,
    mems: []const MemType,
    globals: []const Global,
    exports: []const Export,
    start: ?u32,
    /// 各関数のボディ（code セクション）。`funcs` と同数・同順。
    bodies: []const FunctionBody,
    /// 要素セグメント（elem セクション）。
    elems: []const Elem,
    /// データセグメント（data セクション）。
    data: []const Data,
    /// data count セクションの値（セクション無しは null）。
    data_count: ?u32,

    /// 型インデックスから関数型を引く。範囲外・関数型以外は null。
    pub fn funcType(self: Module, idx: u32) ?FuncType {
        if (idx >= self.types.len) return null;
        return switch (self.types[idx].composite) {
            .func => |ft| ft,
            else => null,
        };
    }
};

const testing = std.testing;

test "FuncType eql" {
    const t1 = FuncType{ .params = &.{ .i32, .i64 }, .results = &.{.i32} };
    const t2 = FuncType{ .params = &.{ .i32, .i64 }, .results = &.{.i32} };
    const t3 = FuncType{ .params = &.{ .i32, .i64 }, .results = &.{} };
    try testing.expect(t1.eql(t2));
    try testing.expect(!t1.eql(t3));
}

test "FuncType eql compares reference types structurally" {
    const non_null_func = ValType{ .ref = .{ .nullable = false, .heap_type = .func } };
    const t1 = FuncType{ .params = &.{non_null_func}, .results = &.{ValType.funcref} };
    const t2 = FuncType{ .params = &.{non_null_func}, .results = &.{ValType.funcref} };
    const t3 = FuncType{ .params = &.{ValType.funcref}, .results = &.{ValType.funcref} };
    try testing.expect(t1.eql(t2));
    try testing.expect(!t1.eql(t3));
}

test "CompositeType and SubType eql" {
    const arr1 = CompositeType{ .array = .{ .field = .{ .storage = .i8, .mutable = true } } };
    const arr2 = CompositeType{ .array = .{ .field = .{ .storage = .i8, .mutable = true } } };
    const arr3 = CompositeType{ .array = .{ .field = .{ .storage = .i16, .mutable = true } } };
    try testing.expect(arr1.eql(arr2));
    try testing.expect(!arr1.eql(arr3));

    const st1 = CompositeType{ .struct_ = .{ .fields = &.{
        .{ .storage = .{ .val = .i32 }, .mutable = false },
        .{ .storage = .i8, .mutable = true },
    } } };
    const st2 = CompositeType{ .struct_ = .{ .fields = &.{
        .{ .storage = .{ .val = .i32 }, .mutable = false },
        .{ .storage = .i8, .mutable = true },
    } } };
    try testing.expect(st1.eql(st2));

    const sub_final = SubType{ .composite = arr1 };
    const sub_open = SubType{ .final = false, .composite = arr1 };
    try testing.expect(!sub_final.eql(sub_open));
    try testing.expect(sub_final.isFunc() == false);
}

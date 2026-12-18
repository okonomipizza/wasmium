const std = @import("std");
const value = @import("value.zig");

pub const ValType = value.ValType;
const HeapType = value.HeapType;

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

/// タグ型（throw のペイロード型）。params のみで results は常に空。
pub const TagType = struct {
    params: []const ValType,

    pub fn eql(self: TagType, other: TagType) bool {
        return valTypeSliceEql(self.params, other.params);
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
    tag: u32, // 型インデックス（tag 型）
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
    tag: u32,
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
    /// tag セクションのタグ型（インデックス空間はこの列の添字）。
    tags: []const TagType = &.{},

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

// ---- 構造的サブタイピング ----

/// 訪問済みペア。`rev` は比較の向きが `a_types`/`b_types` と
/// 逆（引数の反変比較など）であることを表す。
const SubtypePair = struct { a: u32, b: u32, rev: bool = false };

/// 型空間 `a_types` の型が `b_types` の型のサブタイプか判定する。
/// 再帰型のため訪問済みの (型インデックスペア) を記録し、再訪時は
/// 余帰納的に真とする。
///
/// 関数型の引数は反変なので、比較の途中で 2 つの型空間の役割が
/// 入れ替わる。内部ヘルパは `a_types`/`b_types` と向き `rev` を
/// 明示的に受け取り、型インデックスを常に正しい空間で解釈する。
pub const SubtypeChecker = struct {
    alloc: std.mem.Allocator,
    a_types: []const SubType,
    b_types: []const SubType,
    visited: std.ArrayList(SubtypePair) = .empty,
    eq_visited: std.ArrayList(SubtypePair) = .empty,

    pub fn init(alloc: std.mem.Allocator, a_types: []const SubType, b_types: []const SubType) SubtypeChecker {
        return .{ .alloc = alloc, .a_types = a_types, .b_types = b_types };
    }

    pub fn deinit(self: *SubtypeChecker) void {
        self.visited.deinit(self.alloc);
        self.eq_visited.deinit(self.alloc);
    }

    /// 関数型のサブタイピング: 引数は反変、結果は共変。
    pub fn funcTypeSubtype(self: *SubtypeChecker, a: FuncType, b: FuncType) std.mem.Allocator.Error!bool {
        return self.funcTypeSubtypeIn(a, self.a_types, b, self.b_types, false);
    }

    fn funcTypeSubtypeIn(
        self: *SubtypeChecker,
        a: FuncType,
        a_types: []const SubType,
        b: FuncType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (a.params.len != b.params.len or a.results.len != b.results.len) return false;
        const mark = self.visited.items.len;
        for (a.params, b.params) |ap, bp| {
            if (!try self.valTypeSubtypeIn(bp, b_types, ap, a_types, !rev)) {
                self.visited.shrinkRetainingCapacity(mark);
                return false;
            }
        }
        for (a.results, b.results) |ar, br| {
            if (!try self.valTypeSubtypeIn(ar, a_types, br, b_types, rev)) {
                self.visited.shrinkRetainingCapacity(mark);
                return false;
            }
        }
        return true;
    }

    /// 値型のサブタイピング: 同一の数値型、または参照型の
    /// nullability（非 null <: null 許容）とヒープ型のサブタイピング。
    pub fn valTypeSubtype(self: *SubtypeChecker, a: ValType, b: ValType) std.mem.Allocator.Error!bool {
        const mark = self.visited.items.len;
        const result = try self.valTypeSubtypeIn(a, self.a_types, b, self.b_types, false);
        if (!result) self.visited.shrinkRetainingCapacity(mark);
        return result;
    }

    fn valTypeSubtypeIn(
        self: *SubtypeChecker,
        a: ValType,
        a_types: []const SubType,
        b: ValType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .i32, .i64, .f32, .f64, .v128 => true,
            .ref => |ra| blk: {
                const rb = b.ref;
                if (ra.nullable and !rb.nullable) break :blk false;
                break :blk try self.heapTypeSubtypeIn(ra.heap_type, a_types, rb.heap_type, b_types, rev);
            },
        };
    }

    pub fn heapTypeSubtype(self: *SubtypeChecker, a: HeapType, b: HeapType) std.mem.Allocator.Error!bool {
        const mark = self.visited.items.len;
        const result = try self.heapTypeSubtypeIn(a, self.a_types, b, self.b_types, false);
        if (!result) self.visited.shrinkRetainingCapacity(mark);
        return result;
    }

    fn heapTypeSubtypeIn(
        self: *SubtypeChecker,
        a: HeapType,
        a_types: []const SubType,
        b: HeapType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        const at = std.meta.activeTag(a);
        const bt = std.meta.activeTag(b);
        if (at == .type_idx and bt == .type_idx) {
            return self.concreteSubtypeIn(a.type_idx, a_types, b.type_idx, b_types, rev);
        }
        if (at == .type_idx) {
            if (a.type_idx >= a_types.len) return false;
            const top = abstractTop(a_types[a.type_idx]);
            return abstractSubtype(top, b);
        }
        if (bt == .type_idx) {
            if (b.type_idx >= b_types.len) return false;
            const sub = b_types[b.type_idx];
            return switch (std.meta.activeTag(a)) {
                // none は内部ヒープ型の bottom、nofunc は func 階層の bottom。
                .none => switch (std.meta.activeTag(sub.composite)) {
                    .struct_, .array => true,
                    else => false,
                },
                .nofunc => std.meta.activeTag(sub.composite) == .func,
                else => false,
            };
        }
        return abstractSubtype(a, b);
    }

    fn sameSpace(a_types: []const SubType, b_types: []const SubType) bool {
        return a_types.ptr == b_types.ptr and a_types.len == b_types.len;
    }

    fn concreteSubtypeIn(
        self: *SubtypeChecker,
        ai: u32,
        a_types: []const SubType,
        bi: u32,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (ai >= a_types.len or bi >= b_types.len) return false;
        if (sameSpace(a_types, b_types) and ai == bi) return true;
        // visited のキーは常に (a_types 側, b_types 側, 向き) に正規化する。
        const key = if (rev) SubtypePair{ .a = bi, .b = ai, .rev = true } else SubtypePair{ .a = ai, .b = bi, .rev = false };
        for (self.visited.items) |p| {
            if (p.a == key.a and p.b == key.b and p.rev == key.rev) return true;
        }
        // 失敗時はこの呼び出しで追加された仮定をすべて巻き戻す。
        const mark = self.visited.items.len;
        try self.visited.append(self.alloc, key);

        const a = a_types[ai];
        const result = blk: {
            // 閉じた定義型の統語的等価性（final / supertypes / 複合型を含む）。
            if (try self.definedTypeEqualsIn(ai, a_types, bi, b_types, rev)) break :blk true;
            // 宣言された supertype を辿る。別型空間でも同じ再帰で判定できる。
            for (a.supertypes) |s| {
                if (try self.concreteSubtypeIn(s, a_types, bi, b_types, rev)) break :blk true;
            }
            break :blk false;
        };
        if (!result) self.visited.shrinkRetainingCapacity(mark);
        return result;
    }

    /// 2 つの定義型が閉じた形で統語的に等しいか。
    /// 再帰型の比較のため (`eq_visited`) で循環を打ち切る。
    fn definedTypeEqualsIn(
        self: *SubtypeChecker,
        ai: u32,
        a_types: []const SubType,
        bi: u32,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (ai >= a_types.len or bi >= b_types.len) return false;
        const key = if (rev) SubtypePair{ .a = bi, .b = ai, .rev = true } else SubtypePair{ .a = ai, .b = bi, .rev = false };
        for (self.eq_visited.items) |p| {
            if (p.a == key.a and p.b == key.b and p.rev == key.rev) return true;
        }
        const mark = self.eq_visited.items.len;
        try self.eq_visited.append(self.alloc, key);

        const a = a_types[ai];
        const b = b_types[bi];
        const result = blk: {
            if (a.final != b.final) break :blk false;
            if (a.supertypes.len != b.supertypes.len) break :blk false;
            for (a.supertypes, b.supertypes) |sa, sb| {
                if (!try self.definedTypeEqualsIn(sa, a_types, sb, b_types, rev)) break :blk false;
            }
            break :blk try self.compositeEqualsIn(a.composite, a_types, b.composite, b_types, rev);
        };
        if (!result) self.eq_visited.shrinkRetainingCapacity(mark);
        return result;
    }

    fn compositeEqualsIn(
        self: *SubtypeChecker,
        a: CompositeType,
        a_types: []const SubType,
        b: CompositeType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .func => |af| blk: {
                const bf = b.func;
                if (af.params.len != bf.params.len or af.results.len != bf.results.len) break :blk false;
                for (af.params, bf.params) |x, y| {
                    if (!try self.valTypeEqualsIn(x, a_types, y, b_types, rev)) break :blk false;
                }
                for (af.results, bf.results) |x, y| {
                    if (!try self.valTypeEqualsIn(x, a_types, y, b_types, rev)) break :blk false;
                }
                break :blk true;
            },
            .struct_ => |as| blk: {
                const bs = b.struct_;
                if (as.fields.len != bs.fields.len) break :blk false;
                for (as.fields, bs.fields) |x, y| {
                    if (!try self.fieldEqualsIn(x, a_types, y, b_types, rev)) break :blk false;
                }
                break :blk true;
            },
            .array => |aa| self.fieldEqualsIn(aa.field, a_types, b.array.field, b_types, rev),
        };
    }

    fn fieldEqualsIn(
        self: *SubtypeChecker,
        a: FieldType,
        a_types: []const SubType,
        b: FieldType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (a.mutable != b.mutable) return false;
        return self.storageEqualsIn(a.storage, a_types, b.storage, b_types, rev);
    }

    fn storageEqualsIn(
        self: *SubtypeChecker,
        a: StorageType,
        a_types: []const SubType,
        b: StorageType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .i8, .i16 => true,
            .val => |v| self.valTypeEqualsIn(v, a_types, b.val, b_types, rev),
        };
    }

    fn valTypeEqualsIn(
        self: *SubtypeChecker,
        a: ValType,
        a_types: []const SubType,
        b: ValType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .i32, .i64, .f32, .f64, .v128 => true,
            .ref => |ra| blk: {
                const rb = b.ref;
                if (ra.nullable != rb.nullable) break :blk false;
                break :blk try self.heapTypeEqualsIn(ra.heap_type, a_types, rb.heap_type, b_types, rev);
            },
        };
    }

    fn heapTypeEqualsIn(
        self: *SubtypeChecker,
        a: HeapType,
        a_types: []const SubType,
        b: HeapType,
        b_types: []const SubType,
        rev: bool,
    ) std.mem.Allocator.Error!bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .type_idx => |ai| self.definedTypeEqualsIn(ai, a_types, b.type_idx, b_types, rev),
            else => true,
        };
    }
};

fn abstractTop(sub: SubType) HeapType {
    return switch (std.meta.activeTag(sub.composite)) {
        .func => .func,
        .struct_ => .struct_,
        .array => .array,
    };
}

/// 抽象ヒープ型同士のサブタイピング（Wasm 3.0 の階層）。
fn abstractSubtype(a: HeapType, b: HeapType) bool {
    if (value.heapTypeEql(a, b)) return true;
    const at = std.meta.activeTag(a);
    return switch (std.meta.activeTag(b)) {
        // any > eq > i31/struct/array > none
        .any => at == .eq or at == .i31 or at == .struct_ or at == .array or at == .none,
        .eq => at == .i31 or at == .struct_ or at == .array or at == .none,
        .i31, .struct_, .array => at == .none,
        // func/extern/exn はそれぞれの bottom のみを部分型に持つ。
        .func => at == .nofunc,
        .extern_ => at == .noextern,
        .exn => at == .noexn,
        else => false,
    };
}

pub fn valTypeSubtype(alloc: std.mem.Allocator, types: []const SubType, a: ValType, b: ValType) std.mem.Allocator.Error!bool {
    var chk = SubtypeChecker.init(alloc, types, types);
    defer chk.deinit();
    return chk.valTypeSubtype(a, b);
}

pub fn heapTypeSubtype(alloc: std.mem.Allocator, types: []const SubType, a: HeapType, b: HeapType) std.mem.Allocator.Error!bool {
    var chk = SubtypeChecker.init(alloc, types, types);
    defer chk.deinit();
    return chk.heapTypeSubtype(a, b);
}

pub fn funcTypeSubtype(alloc: std.mem.Allocator, types: []const SubType, a: FuncType, b: FuncType) std.mem.Allocator.Error!bool {
    var chk = SubtypeChecker.init(alloc, types, types);
    defer chk.deinit();
    return chk.funcTypeSubtype(a, b);
}

pub fn funcTypeSubtypeAcross(alloc: std.mem.Allocator, a_types: []const SubType, a: FuncType, b_types: []const SubType, b: FuncType) std.mem.Allocator.Error!bool {
    var chk = SubtypeChecker.init(alloc, a_types, b_types);
    defer chk.deinit();
    return chk.funcTypeSubtype(a, b);
}

/// 異なるモジュールの型空間に属するヒープ型同士のサブタイプ判定。
pub fn heapTypeSubtypeAcross(alloc: std.mem.Allocator, a_types: []const SubType, a: HeapType, b_types: []const SubType, b: HeapType) std.mem.Allocator.Error!bool {
    var chk = SubtypeChecker.init(alloc, a_types, b_types);
    defer chk.deinit();
    return chk.heapTypeSubtype(a, b);
}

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

test "abstract heap type subtyping" {
    const t: []const SubType = &.{};
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .struct_, .eq));
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .eq, .any));
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .i31, .eq));
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .none, .struct_));
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .none, .any));
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .nofunc, .func));
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .noextern, .extern_));
    try testing.expect(try heapTypeSubtype(testing.allocator, t, .noexn, .exn));
    try testing.expect(!try heapTypeSubtype(testing.allocator, t, .any, .eq));
    try testing.expect(!try heapTypeSubtype(testing.allocator, t, .eq, .struct_));
    try testing.expect(!try heapTypeSubtype(testing.allocator, t, .none, .func));
    try testing.expect(!try heapTypeSubtype(testing.allocator, t, .func, .any));
    try testing.expect(!try heapTypeSubtype(testing.allocator, t, .extern_, .any));
}

test "concrete struct subtyping uses declared supertypes and abstract top" {
    const fields0 = [_]FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = false },
    };
    const fields1 = [_]FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = false },
        .{ .storage = .{ .val = .i64 }, .mutable = false },
    };
    const types = [_]SubType{
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &fields0 } } },
        .{ .final = true, .supertypes = &.{0}, .composite = .{ .struct_ = .{ .fields = &fields1 } } },
    };
    try testing.expect(try heapTypeSubtype(testing.allocator, &types, .{ .type_idx = 1 }, .{ .type_idx = 0 }));
    try testing.expect(!try heapTypeSubtype(testing.allocator, &types, .{ .type_idx = 0 }, .{ .type_idx = 1 }));
    try testing.expect(try heapTypeSubtype(testing.allocator, &types, .{ .type_idx = 1 }, .any));
    try testing.expect(try heapTypeSubtype(testing.allocator, &types, .{ .type_idx = 1 }, .struct_));
    try testing.expect(!try heapTypeSubtype(testing.allocator, &types, .{ .type_idx = 1 }, .func));
    try testing.expect(try heapTypeSubtype(testing.allocator, &types, .none, .{ .type_idx = 1 }));
}

test "function type subtyping is contravariant in params and covariant in results" {
    const types: []const SubType = &.{};
    const non_null_func: ValType = .{ .ref = .{ .nullable = false, .heap_type = .func } };
    const a = FuncType{ .params = &.{.funcref}, .results = &.{non_null_func} };
    const b = FuncType{ .params = &.{non_null_func}, .results = &.{.funcref} };
    try testing.expect(try funcTypeSubtype(testing.allocator, types, a, b));
    try testing.expect(!try funcTypeSubtype(testing.allocator, types, b, a));
    // 非 null 参照は null 許容参照のサブタイプ。
    try testing.expect(try valTypeSubtype(testing.allocator, types, non_null_func, ValType.funcref));
    try testing.expect(!try valTypeSubtype(testing.allocator, types, ValType.funcref, non_null_func));
}

test "subtyping recursive types terminates via visited pairs" {
    const params_a = [_]ValType{.{ .ref = .{ .nullable = false, .heap_type = .{ .type_idx = 0 } } }};
    const a = [_]SubType{.{ .composite = .{ .func = .{ .params = &params_a, .results = &.{} } } }};
    const params_b = [_]ValType{.{ .ref = .{ .nullable = false, .heap_type = .{ .type_idx = 0 } } }};
    const b = [_]SubType{.{ .composite = .{ .func = .{ .params = &params_b, .results = &.{} } } }};
    var chk = SubtypeChecker.init(testing.allocator, &a, &b);
    defer chk.deinit();
    try testing.expect(try chk.heapTypeSubtype(.{ .type_idx = 0 }, .{ .type_idx = 0 }));
}

test "cross-space type indices are not identical by number alone" {
    const fields_i32 = [_]FieldType{.{ .storage = .{ .val = .i32 }, .mutable = false }};
    const fields_f64 = [_]FieldType{.{ .storage = .{ .val = .f64 }, .mutable = false }};
    const fields_i32_other = [_]FieldType{.{ .storage = .{ .val = .i32 }, .mutable = false }};
    const a_types = [_]SubType{.{ .composite = .{ .struct_ = .{ .fields = &fields_i32 } } }};
    const b_types = [_]SubType{.{ .composite = .{ .struct_ = .{ .fields = &fields_f64 } } }};
    const c_types = [_]SubType{.{ .composite = .{ .struct_ = .{ .fields = &fields_i32_other } } }};

    var differing = SubtypeChecker.init(testing.allocator, &a_types, &b_types);
    defer differing.deinit();
    try testing.expect(!try differing.heapTypeSubtype(.{ .type_idx = 0 }, .{ .type_idx = 0 }));

    var equivalent = SubtypeChecker.init(testing.allocator, &a_types, &c_types);
    defer equivalent.deinit();
    try testing.expect(try equivalent.heapTypeSubtype(.{ .type_idx = 0 }, .{ .type_idx = 0 }));
}

test "cross-space function subtyping interprets parameter type indices in the swapped space" {
    const fields_base = [_]FieldType{.{ .storage = .{ .val = .i32 }, .mutable = false }};
    const fields_sub = [_]FieldType{
        .{ .storage = .{ .val = .i32 }, .mutable = false },
        .{ .storage = .{ .val = .i64 }, .mutable = false },
    };
    const a_types = [_]SubType{
        .{ .composite = .{ .struct_ = .{ .fields = &fields_base } } },
    };
    const b_types = [_]SubType{
        .{ .composite = .{ .struct_ = .{ .fields = &fields_base } } },
        .{ .supertypes = &.{0}, .composite = .{ .struct_ = .{ .fields = &fields_sub } } },
    };
    const a_params = [_]ValType{.{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 0 } } }};
    const b_params = [_]ValType{.{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } }};
    const a_func = FuncType{ .params = &a_params, .results = &.{} };
    const b_func = FuncType{ .params = &b_params, .results = &.{} };

    // 引数は反変: b_func の引数 b[1] (b[0] の部分型) <= a_func の引数 a[0]。
    try testing.expect(try funcTypeSubtypeAcross(testing.allocator, &a_types, a_func, &b_types, b_func));
    // 逆向きは不成立。
    try testing.expect(!try funcTypeSubtypeAcross(testing.allocator, &b_types, b_func, &a_types, a_func));
}

test "declared supertype and final distinguish defined type equivalence" {
    const fields = [_]FieldType{.{ .storage = .{ .val = .i32 }, .mutable = false }};
    const same_types = [_]SubType{
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &fields } } },
        .{ .final = true, .supertypes = &.{0}, .composite = .{ .struct_ = .{ .fields = &fields } } },
    };
    try testing.expect(try heapTypeSubtype(testing.allocator, &same_types, .{ .type_idx = 1 }, .{ .type_idx = 0 }));
    try testing.expect(!try heapTypeSubtype(testing.allocator, &same_types, .{ .type_idx = 0 }, .{ .type_idx = 1 }));

    const final_types = [_]SubType{
        .{ .final = true, .composite = .{ .struct_ = .{ .fields = &fields } } },
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &fields } } },
    };
    try testing.expect(!try heapTypeSubtype(testing.allocator, &final_types, .{ .type_idx = 0 }, .{ .type_idx = 1 }));
    try testing.expect(!try heapTypeSubtype(testing.allocator, &final_types, .{ .type_idx = 1 }, .{ .type_idx = 0 }));

    const a_types = [_]SubType{
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &fields } } },
    };
    const b_types = [_]SubType{
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &fields } } },
        .{ .final = true, .supertypes = &.{0}, .composite = .{ .struct_ = .{ .fields = &fields } } },
    };
    var sub = SubtypeChecker.init(testing.allocator, &b_types, &a_types);
    defer sub.deinit();
    try testing.expect(try sub.heapTypeSubtype(.{ .type_idx = 1 }, .{ .type_idx = 0 }));
    try testing.expect(try sub.heapTypeSubtype(.{ .type_idx = 0 }, .{ .type_idx = 0 }));
    var sup = SubtypeChecker.init(testing.allocator, &a_types, &b_types);
    defer sup.deinit();
    try testing.expect(!try sup.heapTypeSubtype(.{ .type_idx = 0 }, .{ .type_idx = 1 }));
    try testing.expect(try sup.heapTypeSubtype(.{ .type_idx = 0 }, .{ .type_idx = 0 }));
}

test "failed subtype queries roll back visited entries" {
    const fields = [_]FieldType{.{ .storage = .{ .val = .i32 }, .mutable = false }};
    const types = [_]SubType{
        .{ .final = false, .composite = .{ .struct_ = .{ .fields = &fields } } },
        .{ .final = true, .supertypes = &.{0}, .composite = .{ .struct_ = .{ .fields = &fields } } },
    };
    const p_a = [_]ValType{.{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 0 } } }};
    const p_b = [_]ValType{.{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } }};
    const a_func = FuncType{ .params = &p_a, .results = &.{.i32} };
    const b_func = FuncType{ .params = &p_b, .results = &.{.i64} };

    var chk = SubtypeChecker.init(testing.allocator, &types, &types);
    defer chk.deinit();
    try testing.expect(!try chk.funcTypeSubtype(a_func, b_func));
    try testing.expectEqual(@as(usize, 0), chk.visited.items.len);
    // 失敗後もチェッカーを再利用できる。
    try testing.expect(try chk.heapTypeSubtype(.{ .type_idx = 1 }, .{ .type_idx = 0 }));
    try testing.expect(!try chk.heapTypeSubtype(.{ .type_idx = 0 }, .{ .type_idx = 1 }));
}

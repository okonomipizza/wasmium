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
        return std.mem.eql(ValType, self.params, other.params) and
            std.mem.eql(ValType, self.results, other.results);
    }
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
    types: []const FuncType,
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
};

const testing = std.testing;

test "FuncType eql" {
    const t1 = FuncType{ .params = &.{ .i32, .i64 }, .results = &.{.i32} };
    const t2 = FuncType{ .params = &.{ .i32, .i64 }, .results = &.{.i32} };
    const t3 = FuncType{ .params = &.{ .i32, .i64 }, .results = &.{} };
    try testing.expect(t1.eql(t2));
    try testing.expect(!t1.eql(t3));
}

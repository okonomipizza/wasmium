const std = @import("std");
const module = @import("module.zig");
const value = @import("value.zig");

const FuncType = module.FuncType;
const MemType = module.MemType;
const TableType = module.TableType;
const Value = value.Value;
const ValType = value.ValType;

/// Store 内の各インスタンスを指すアドレス。
///
/// 生ポインタではなく整数インデックスにすることで、Store を
/// 直列化可能（snapshot / 分散移送）かつコンパイラ非依存に保つ。
/// 将来 JIT に差し替えてもこのアドレス体系は変わらない。
pub const FuncAddr = u32;
pub const MemAddr = u32;
pub const GlobalAddr = u32;
pub const TableAddr = u32;
pub const DataAddr = u32;
pub const ElemAddr = u32;

/// wasm のメモリページサイズ（64 KiB）。
pub const PAGE_SIZE: u64 = 65536;

/// 関数インスタンス。
///
/// `code` は「どこにコードがあるか」だけを保持し、命令列そのものは
/// 持たない（命令デコードは Interpreter に委譲）。コード参照も
/// インデックスなので直列化可能。
pub const FuncInst = struct {
    type: FuncType,
    code: Code,
};

/// 関数コードの所在。
pub const Code = union(enum) {
    /// wasm 関数: `module` は Engine が保持するモジュールリストの
    /// インデックス、`func` はそのモジュール内の関数インデックス。
    wasm: struct { module: u32, func: u32 },
    /// ホスト関数: Engine が保持するホスト関数レジストリのインデックス。
    host: u32,
};

/// メモリインスタンス。`data` は Store が所有する生バイト列。
pub const MemInst = struct {
    type: MemType,
    data: []u8,
};

/// グローバルインスタンス（現在値 + 可変性）。
pub const GlobalInst = struct {
    value: Value,
    mutable: bool,
};

/// データセグメントインスタンス。`bytes` は Store が所有する複製。
pub const DataInst = struct {
    bytes: []u8,
    /// data.drop 済み、またはアクティブ適用済み（即時適用後に dropped になる）。
    dropped: bool,
};

/// 要素セグメントインスタンス（funcidx 形式）。`funcs` はモジュール関数
/// インデックスの列で、table.init 実行時に FuncAddr へ解決する。
pub const ElemInst = struct {
    funcs: []u32,
    /// elem.drop 済み、またはアクティブ適用済み。
    dropped: bool,
};

/// テーブルインスタンス。`type.elem_type` に応じて funcref / externref の
/// どちらかの要素列を保持する（テーブルは単一の要素型に固定される）。
pub const TableInst = struct {
    type: TableType,
    elements: Elements,

    pub const Elements = union(enum) {
        /// funcref テーブル: 関数アドレス（null は未初期化 = ref.null）。
        funcs: []?FuncAddr,
        /// externref テーブル: ホスト不透明参照（null は ref.null）。
        externs: []?*anyopaque,
    };

    pub fn len(self: *const TableInst) usize {
        return switch (self.elements) {
            .funcs => |e| e.len,
            .externs => |e| e.len,
        };
    }
};

fn freeTableElements(alloc: std.mem.Allocator, e: TableInst.Elements) void {
    switch (e) {
        .funcs => |f| alloc.free(f),
        .externs => |x| alloc.free(x),
    }
}

/// 実行時の状態をまとめた直列化可能なデータ構造。
///
/// すべての相互参照はインデックス（アドレス）で行い、生ポインタを
/// 保持しない。これが snapshot / 分散の土台になる。
///
/// elem / data セグメントの適用は instantiate で行う。
///
/// 注意: `type_arena` を持つため、`Store` を値コピーすると二重解放になる。
/// 常にポインタで保持し、複製が必要なら snapshot の serialize/deserialize を使うこと。
pub const Store = struct {
    alloc: std.mem.Allocator,
    funcs: std.ArrayList(FuncInst),
    mems: std.ArrayList(MemInst),
    globals: std.ArrayList(GlobalInst),
    tables: std.ArrayList(TableInst),
    datas: std.ArrayList(DataInst),
    elems: std.ArrayList(ElemInst),

    /// デシリアライズ（snapshot 復元）で生成した `FuncInst.type` の
    /// params/results を所有するための arena。通常運用では未使用
    /// （type は Module アリーナ所有の借用スライスを指す）。
    /// `deinit` で解放する。
    type_arena: std.heap.ArenaAllocator,

    pub fn init(alloc: std.mem.Allocator) Store {
        return .{
            .alloc = alloc,
            .funcs = .empty,
            .mems = .empty,
            .globals = .empty,
            .tables = .empty,
            .datas = .empty,
            .elems = .empty,
            .type_arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    /// 所有する全メモリ（メモリデータ・テーブル要素・各リスト・type_arena）を解放する。
    pub fn deinit(self: *Store) void {
        for (self.mems.items) |m| {
            self.alloc.free(m.data);
        }
        for (self.tables.items) |t| {
            freeTableElements(self.alloc, t.elements);
        }
        for (self.datas.items) |d| {
            self.alloc.free(d.bytes);
        }
        for (self.elems.items) |e| {
            self.alloc.free(e.funcs);
        }
        self.mems.deinit(self.alloc);
        self.funcs.deinit(self.alloc);
        self.globals.deinit(self.alloc);
        self.tables.deinit(self.alloc);
        self.datas.deinit(self.alloc);
        self.elems.deinit(self.alloc);
        self.type_arena.deinit();
    }

    /// 関数型を `type_arena` から確保した所有スライスに複製する。
    /// snapshot 復元時に、入力バッファを借用した `FuncType` を
    /// Store 所有へ移すために使う。
    pub fn dupeFuncType(self: *Store, ft: FuncType) std.mem.Allocator.Error!FuncType {
        const a = self.type_arena.allocator();
        return .{
            .params = try a.dupe(ValType, ft.params),
            .results = try a.dupe(ValType, ft.results),
        };
    }

    /// 関数インスタンスを追加し、そのアドレスを返す。
    pub fn allocateFunc(self: *Store, inst: FuncInst) std.mem.Allocator.Error!FuncAddr {
        try self.funcs.append(self.alloc, inst);
        return @intCast(self.funcs.items.len - 1);
    }

    /// メモリインスタンスを追加する。最小ページ数ぶんの
    /// ゼロ初期化されたデータを確保する。
    pub fn allocateMem(self: *Store, mem_type: MemType) std.mem.Allocator.Error!MemAddr {
        const min_bytes_u64 = std.math.mul(u64, mem_type.limits.min, PAGE_SIZE) catch return error.OutOfMemory;
        const min_bytes: usize = @intCast(min_bytes_u64);
        const mem_data = try self.alloc.alloc(u8, min_bytes);
        @memset(mem_data, 0);
        try self.mems.append(self.alloc, .{ .type = mem_type, .data = mem_data });
        return @intCast(self.mems.items.len - 1);
    }

    /// グローバルインスタンスを追加し、そのアドレスを返す。
    pub fn allocateGlobal(self: *Store, inst: GlobalInst) std.mem.Allocator.Error!GlobalAddr {
        try self.globals.append(self.alloc, inst);
        return @intCast(self.globals.items.len - 1);
    }

    /// テーブルインスタンスを追加し、そのアドレスを返す。
    /// 最小サイズぶんの null 要素を確保する。
    pub fn allocateTable(self: *Store, table_type: TableType) std.mem.Allocator.Error!TableAddr {
        const min: usize = @intCast(table_type.limits.min);
        const elements = switch (table_type.elem_type) {
            .funcref => blk: {
                const e = try self.alloc.alloc(?FuncAddr, min);
                @memset(e, null);
                break :blk TableInst.Elements{ .funcs = e };
            },
            .externref => blk: {
                const e = try self.alloc.alloc(?*anyopaque, min);
                @memset(e, null);
                break :blk TableInst.Elements{ .externs = e };
            },
            else => unreachable, // テーブル要素型は funcref / externref のみ
        };
        errdefer freeTableElements(self.alloc, elements);
        try self.tables.append(self.alloc, .{ .type = table_type, .elements = elements });
        return @intCast(self.tables.items.len - 1);
    }

    /// データセグメントインスタンスを追加し、そのアドレスを返す。
    /// `bytes` は Store 所有の複製として確保する（Module アリーナとは独立）。
    pub fn allocateData(self: *Store, bytes: []const u8, dropped: bool) std.mem.Allocator.Error!DataAddr {
        const owned = try self.alloc.dupe(u8, bytes);
        errdefer self.alloc.free(owned);
        try self.datas.append(self.alloc, .{ .bytes = owned, .dropped = dropped });
        return @intCast(self.datas.items.len - 1);
    }

    /// 要素セグメントインスタンス（funcidx 列）を追加し、そのアドレスを返す。
    /// `funcs` は Store 所有の複製として確保する。
    pub fn allocateElem(self: *Store, funcs: []const u32, dropped: bool) std.mem.Allocator.Error!ElemAddr {
        const owned = try self.alloc.dupe(u32, funcs);
        errdefer self.alloc.free(owned);
        try self.elems.append(self.alloc, .{ .funcs = owned, .dropped = dropped });
        return @intCast(self.elems.items.len - 1);
    }

    /// インスタンス化が途中で失敗した際に、追加した関数/メモリ/グローバル/テーブル/
    /// データ/要素セグメントを指定の長さまで巻き戻す。余分な所有バッファも解放する。
    pub fn rollbackTo(
        self: *Store,
        funcs_len: usize,
        mems_len: usize,
        globals_len: usize,
        tables_len: usize,
        datas_len: usize,
        elems_len: usize,
    ) void {
        for (self.mems.items[mems_len..]) |m| self.alloc.free(m.data);
        for (self.tables.items[tables_len..]) |t| freeTableElements(self.alloc, t.elements);
        for (self.datas.items[datas_len..]) |d| self.alloc.free(d.bytes);
        for (self.elems.items[elems_len..]) |e| self.alloc.free(e.funcs);
        self.funcs.shrinkRetainingCapacity(funcs_len);
        self.mems.shrinkRetainingCapacity(mems_len);
        self.globals.shrinkRetainingCapacity(globals_len);
        self.tables.shrinkRetainingCapacity(tables_len);
        self.datas.shrinkRetainingCapacity(datas_len);
        self.elems.shrinkRetainingCapacity(elems_len);
    }

    pub fn func(self: *Store, addr: FuncAddr) *FuncInst {
        return &self.funcs.items[addr];
    }

    pub fn mem(self: *Store, addr: MemAddr) *MemInst {
        return &self.mems.items[addr];
    }

    pub fn global(self: *Store, addr: GlobalAddr) *GlobalInst {
        return &self.globals.items[addr];
    }

    pub fn table(self: *Store, addr: TableAddr) *TableInst {
        return &self.tables.items[addr];
    }

    pub fn data(self: *Store, addr: DataAddr) *DataInst {
        return &self.datas.items[addr];
    }

    pub fn elem(self: *Store, addr: ElemAddr) *ElemInst {
        return &self.elems.items[addr];
    }

    /// メモリを delta ページ分拡張し、成功すれば旧サイズ（ページ数）を返す。
    /// 上限（max）超過時は null（memory.grow は -1 を返す）。拡張部分はゼロ初期化。
    pub fn growMem(self: *Store, addr: MemAddr, delta_pages: u64) std.mem.Allocator.Error!?u64 {
        const mi = &self.mems.items[addr];
        const old_pages: u64 = mi.data.len / PAGE_SIZE;
        const new_pages = std.math.add(u64, old_pages, delta_pages) catch return null;
        if (mi.type.limits.max) |max| {
            if (new_pages > max) return null;
        }
        const new_byte_len = std.math.mul(u64, new_pages, PAGE_SIZE) catch return null;
        const new_data = try self.alloc.realloc(mi.data, new_byte_len);
        @memset(new_data[old_pages * PAGE_SIZE ..], 0);
        mi.data = new_data;
        return old_pages;
    }

    /// テーブルを delta 要素分拡張し、成功すれば旧サイズ（要素数）を返す。
    /// 上限（max）超過時は null（table.grow は -1 を返す）。追加分は `init` で初期化。
    /// `init` の型はテーブル要素型と一致していることを前提とする（validator 不在の制約）。
    pub fn growTable(self: *Store, addr: TableAddr, delta: usize, init_val: Value) std.mem.Allocator.Error!?usize {
        const ti = &self.tables.items[addr];
        const old_len = ti.len();
        const new_len = std.math.add(usize, old_len, delta) catch return null;
        if (ti.type.limits.max) |max| {
            if (new_len > max) return null;
        }
        switch (ti.elements) {
            .funcs => |*f| {
                const init_addr: ?FuncAddr = if (init_val == .funcref) init_val.funcref else null;
                const new = try self.alloc.realloc(f.*, new_len);
                @memset(new[old_len..], init_addr);
                f.* = new;
            },
            .externs => |*x| {
                const init_ptr: ?*anyopaque = if (init_val == .externref) init_val.externref else null;
                const new = try self.alloc.realloc(x.*, new_len);
                @memset(new[old_len..], init_ptr);
                x.* = new;
            },
        }
        return old_len;
    }
};

const testing = std.testing;

test "allocate returns sequential addresses and access works" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const ft = FuncType{ .params = &.{}, .results = &.{.i32} };
    const f0 = try s.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const f1 = try s.allocateFunc(.{ .type = ft, .code = .{ .host = 7 } });
    try testing.expectEqual(@as(FuncAddr, 0), f0);
    try testing.expectEqual(@as(FuncAddr, 1), f1);

    try testing.expectEqual(@as(u32, 0), s.func(f0).code.wasm.func);
    try testing.expectEqual(@as(u32, 7), s.func(f1).code.host);

    const g0 = try s.allocateGlobal(.{ .value = .{ .i32 = 42 }, .mutable = true });
    try testing.expectEqual(@as(GlobalAddr, 0), g0);
    try testing.expectEqual(Value{ .i32 = 42 }, s.global(g0).value);
    try testing.expect(s.global(g0).mutable);
}

test "global value can be mutated through the store" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const g = try s.allocateGlobal(.{ .value = .{ .i64 = 1 }, .mutable = true });
    s.global(g).value = .{ .i64 = 99 };
    try testing.expectEqual(Value{ .i64 = 99 }, s.global(g).value);
}

test "allocateMem creates zeroed data of min pages" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const mem_type = MemType{ .limits = .{ .min = 2, .max = null } };
    const m = try s.allocateMem(mem_type);
    const mem = s.mem(m);
    try testing.expectEqual(@as(usize, 2 * 65536), mem.data.len);
    // すべてゼロで初期化されている。
    for (mem.data) |b| {
        try testing.expectEqual(@as(u8, 0), b);
    }
}

test "allocateTable creates null elements of min size" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const t = try s.allocateTable(.{ .elem_type = .funcref, .limits = .{ .min = 3, .max = null } });
    try testing.expectEqual(@as(TableAddr, 0), t);
    const table = s.table(t);
    try testing.expectEqual(@as(usize, 3), table.len());
    for (table.elements.funcs) |e| {
        try testing.expect(e == null);
    }
}

test "allocateTable creates externref table of null elements" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const t = try s.allocateTable(.{ .elem_type = .externref, .limits = .{ .min = 2, .max = null } });
    const table = s.table(t);
    try testing.expectEqual(@as(usize, 2), table.len());
    try testing.expect(table.elements == .externs);
    for (table.elements.externs) |e| {
        try testing.expect(e == null);
    }
}

test "rollbackTo removes added entries" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    _ = try s.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    _ = try s.allocateMem(.{ .limits = .{ .min = 1, .max = null } });
    _ = try s.allocateGlobal(.{ .value = .{ .i32 = 0 }, .mutable = false });
    _ = try s.allocateTable(.{ .elem_type = .funcref, .limits = .{ .min = 2, .max = null } });

    try testing.expectEqual(@as(usize, 1), s.funcs.items.len);
    try testing.expectEqual(@as(usize, 1), s.mems.items.len);
    try testing.expectEqual(@as(usize, 1), s.globals.items.len);
    try testing.expectEqual(@as(usize, 1), s.tables.items.len);

    s.rollbackTo(0, 0, 0, 0, 0, 0);

    try testing.expectEqual(@as(usize, 0), s.funcs.items.len);
    try testing.expectEqual(@as(usize, 0), s.mems.items.len);
    try testing.expectEqual(@as(usize, 0), s.globals.items.len);
    try testing.expectEqual(@as(usize, 0), s.tables.items.len);
}

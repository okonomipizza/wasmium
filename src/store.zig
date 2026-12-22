const std = @import("std");
const module = @import("module.zig");
const value = @import("value.zig");

const FuncType = module.FuncType;
const MemType = module.MemType;
const TableType = module.TableType;
const TagType = module.TagType;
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
pub const StructAddr = u32;
pub const ArrayAddr = u32;
pub const TagAddr = u32;
pub const ExnAddr = u32;

const TableElementsKind = enum { funcs, externs, values };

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

/// GC struct インスタンス。型は `module_idx` の型空間の `type_idx` で表す。
pub const StructInst = struct {
    module_idx: u32,
    type_idx: u32,
    fields: []Value,
};

/// GC array インスタンス。
pub const ArrayInst = struct {
    module_idx: u32,
    type_idx: u32,
    elements: []Value,
};

/// タグインスタンス。型（params のみ）を保持する。
pub const TagInst = struct {
    type: TagType,
};

/// 例外（exn）オブジェクト。投げられた例外は tag アドレス＋payload を持つ。
/// GC 導入までの暫定表現として Store 管理のアドレス空間に置く。
pub const ExnInst = struct {
    tag: TagAddr,
    payload: []Value,
};

/// テーブルインスタンス。`type.elem_type` に応じて funcref / externref /
/// GC 参照の要素列を保持する（テーブルは単一の要素型に固定される）。
pub const TableInst = struct {
    type: TableType,
    elements: Elements,

    pub const Elements = union(enum) {
        /// funcref テーブル: 関数アドレス（null は未初期化 = ref.null）。
        funcs: []?FuncAddr,
        /// externref テーブル: ホスト不透明参照（null は ref.null）。
        externs: []?*anyopaque,
        /// GC 参照テーブル: 任意の GC 値を保持する（null は funcref=null 表現）。
        values: []Value,
    };

    pub fn len(self: *const TableInst) usize {
        return switch (self.elements) {
            .funcs => |e| e.len,
            .externs => |e| e.len,
            .values => |e| e.len,
        };
    }
};

fn freeTableElements(alloc: std.mem.Allocator, e: TableInst.Elements) void {
    switch (e) {
        .funcs => |f| alloc.free(f),
        .externs => |x| alloc.free(x),
        .values => |v| alloc.free(v),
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
    structs: std.ArrayList(StructInst),
    arrays: std.ArrayList(ArrayInst),
    tags: std.ArrayList(TagInst),
    exns: std.ArrayList(ExnInst),
    /// `extern.convert_any` で作った externref から元の anyref を復元するための
    /// ボックス列。ホストの externref と区別するため、ポインタはこの列の
    /// 要素アドレスを使う。
    extern_boxes: std.ArrayList(*Value),

    /// デシリアライズ（snapshot 復元）で生成した `FuncInst.type` の
    /// params/results を所有するための arena。通常運用では未使用
    /// （type は Module アリーナ所有の借用スライスを指す）。
    /// `deinit` で解放する。
    type_arena: std.heap.ArenaAllocator,

    /// ホスト側の総メモリ上限（全メモリのバイト数合計）。null なら無制限
    /// （wasm モジュール自身の `limits.max` のみ）。`allocateMem` と
    /// `growMem` がこれを超える場合は失敗する（memory.grow は -1）。
    memory_cap: ?u64 = null,

    pub const MemoryLimitError = std.mem.Allocator.Error || error{MemoryLimitExceeded};

    pub fn init(alloc: std.mem.Allocator) Store {
        return .{
            .alloc = alloc,
            .funcs = .empty,
            .mems = .empty,
            .globals = .empty,
            .tables = .empty,
            .datas = .empty,
            .elems = .empty,
            .structs = .empty,
            .arrays = .empty,
            .tags = .empty,
            .exns = .empty,
            .extern_boxes = .empty,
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
        for (self.structs.items) |s| {
            self.alloc.free(s.fields);
        }
        for (self.arrays.items) |a| {
            self.alloc.free(a.elements);
        }
        for (self.exns.items) |e| {
            self.alloc.free(e.payload);
        }
        for (self.extern_boxes.items) |b| {
            self.alloc.destroy(b);
        }
        self.mems.deinit(self.alloc);
        self.funcs.deinit(self.alloc);
        self.globals.deinit(self.alloc);
        self.tables.deinit(self.alloc);
        self.datas.deinit(self.alloc);
        self.elems.deinit(self.alloc);
        self.structs.deinit(self.alloc);
        self.arrays.deinit(self.alloc);
        self.tags.deinit(self.alloc);
        self.exns.deinit(self.alloc);
        self.extern_boxes.deinit(self.alloc);
        self.type_arena.deinit();
    }

    /// 関数インスタンスを追加し、そのアドレスを返す。
    pub fn allocateFunc(self: *Store, inst: FuncInst) std.mem.Allocator.Error!FuncAddr {
        try self.funcs.append(self.alloc, inst);
        return @intCast(self.funcs.items.len - 1);
    }

    /// 全メモリの現在の合計バイト数。
    pub fn totalMemoryBytes(self: *const Store) u64 {
        var total: u64 = 0;
        for (self.mems.items) |m| total += m.data.len;
        return total;
    }

    /// メモリインスタンスを追加する。最小ページ数ぶんの
    /// ゼロ初期化されたデータを確保する。ホスト上限（`memory_cap`）を
    /// 超える場合は `error.MemoryLimitExceeded`。
    pub fn allocateMem(self: *Store, mem_type: MemType) MemoryLimitError!MemAddr {
        const min_bytes_u64 = std.math.mul(u64, mem_type.limits.min, PAGE_SIZE) catch return error.OutOfMemory;
        if (self.memory_cap) |cap| {
            const total = self.totalMemoryBytes();
            if (total >= cap or min_bytes_u64 > cap - total) {
                return error.MemoryLimitExceeded;
            }
        }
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
    /// テーブル要素列の表現種別を要素型から決める。
    /// 具象型インデックスが func か GC 型かはモジュールの型空間を渡されたときだけ判定できる。
    fn tableElementsKind(elem_type: module.ValType, types: ?[]const module.SubType) TableElementsKind {
        return switch (elem_type) {
            .ref => |rt| switch (rt.heap_type) {
                .extern_, .noextern => .externs,
                .func, .nofunc => .funcs,
                .type_idx => |ti| blk: {
                    if (types) |ts| {
                        if (ti < ts.len and std.meta.activeTag(ts[ti].composite) != .func) break :blk .values;
                    }
                    break :blk .funcs;
                },
                else => .values,
            },
            else => .funcs,
        };
    }

    /// テーブルインスタンスを追加し、そのアドレスを返す。
    /// 具象型インデックスを含む要素型ではモジュールの型空間を渡すこと。
    pub fn allocateTableInModule(self: *Store, table_type: TableType, types: []const module.SubType) std.mem.Allocator.Error!TableAddr {
        return self.allocateTableImpl(table_type, types);
    }

    /// テーブルインスタンスを追加し、そのアドレスを返す。
    /// 最小サイズぶんの null 要素を確保する。
    pub fn allocateTable(self: *Store, table_type: TableType) std.mem.Allocator.Error!TableAddr {
        return self.allocateTableImpl(table_type, null);
    }

    fn allocateTableImpl(self: *Store, table_type: TableType, types: ?[]const module.SubType) std.mem.Allocator.Error!TableAddr {
        const min: usize = @intCast(table_type.limits.min);
        const elements = switch (tableElementsKind(table_type.elem_type, types)) {
            .externs => blk: {
                const e = try self.alloc.alloc(?*anyopaque, min);
                @memset(e, null);
                break :blk TableInst.Elements{ .externs = e };
            },
            .funcs => blk: {
                const e = try self.alloc.alloc(?FuncAddr, min);
                @memset(e, null);
                break :blk TableInst.Elements{ .funcs = e };
            },
            .values => blk: {
                const e = try self.alloc.alloc(Value, min);
                const null_val = switch (table_type.elem_type) {
                    .ref => |rt| value.nullValueForHeapType(rt.heap_type),
                    else => unreachable,
                };
                @memset(e, null_val);
                break :blk TableInst.Elements{ .values = e };
            },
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

    /// GC struct インスタンスを追加し、そのアドレスを返す。
    pub fn allocateStruct(
        self: *Store,
        module_idx: u32,
        type_idx: u32,
        fields: []const Value,
    ) std.mem.Allocator.Error!StructAddr {
        const owned = try self.alloc.dupe(Value, fields);
        errdefer self.alloc.free(owned);
        try self.structs.append(self.alloc, .{
            .module_idx = module_idx,
            .type_idx = type_idx,
            .fields = owned,
        });
        return @intCast(self.structs.items.len - 1);
    }

    /// GC array インスタンスを追加し、そのアドレスを返す。
    pub fn allocateArray(
        self: *Store,
        module_idx: u32,
        type_idx: u32,
        elements: []const Value,
    ) std.mem.Allocator.Error!ArrayAddr {
        const owned = try self.alloc.dupe(Value, elements);
        errdefer self.alloc.free(owned);
        try self.arrays.append(self.alloc, .{
            .module_idx = module_idx,
            .type_idx = type_idx,
            .elements = owned,
        });
        return @intCast(self.arrays.items.len - 1);
    }

    /// タグインスタンスを追加し、そのアドレスを返す。
    pub fn allocateTag(self: *Store, inst: TagInst) std.mem.Allocator.Error!TagAddr {
        try self.tags.append(self.alloc, inst);
        return @intCast(self.tags.items.len - 1);
    }

    /// 例外（exn）オブジェクトを追加し、そのアドレスを返す。
    /// payload は Store 所有の複製として確保する。
    pub fn allocateExn(self: *Store, tag_addr: TagAddr, payload: []const Value) std.mem.Allocator.Error!ExnAddr {
        const owned = try self.alloc.dupe(Value, payload);
        errdefer self.alloc.free(owned);
        try self.exns.append(self.alloc, .{ .tag = tag_addr, .payload = owned });
        return @intCast(self.exns.items.len - 1);
    }

    /// anyref を externref としてラップする。返すポインタは Store が所有する。
    pub fn wrapExtern(self: *Store, v: Value) std.mem.Allocator.Error!*anyopaque {
        const box = try self.alloc.create(Value);
        errdefer self.alloc.destroy(box);
        box.* = v;
        try self.extern_boxes.append(self.alloc, box);
        return @ptrCast(box);
    }

    /// `wrapExtern` で作られた externref なら元の Value を返す。
    pub fn unwrapExtern(self: *Store, p: *anyopaque) ?Value {
        for (self.extern_boxes.items) |box| {
            if (@as(*anyopaque, @ptrCast(box)) == p) return box.*;
        }
        return null;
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
        structs_len: usize,
        arrays_len: usize,
        tags_len: usize,
        exns_len: usize,
        extern_boxes_len: usize,
    ) void {
        for (self.mems.items[mems_len..]) |m| self.alloc.free(m.data);
        for (self.tables.items[tables_len..]) |t| freeTableElements(self.alloc, t.elements);
        for (self.datas.items[datas_len..]) |d| self.alloc.free(d.bytes);
        for (self.elems.items[elems_len..]) |e| self.alloc.free(e.funcs);
        for (self.structs.items[structs_len..]) |s| self.alloc.free(s.fields);
        for (self.arrays.items[arrays_len..]) |a| self.alloc.free(a.elements);
        for (self.exns.items[exns_len..]) |e| self.alloc.free(e.payload);
        for (self.extern_boxes.items[extern_boxes_len..]) |b| self.alloc.destroy(b);
        self.funcs.shrinkRetainingCapacity(funcs_len);
        self.mems.shrinkRetainingCapacity(mems_len);
        self.globals.shrinkRetainingCapacity(globals_len);
        self.tables.shrinkRetainingCapacity(tables_len);
        self.datas.shrinkRetainingCapacity(datas_len);
        self.elems.shrinkRetainingCapacity(elems_len);
        self.structs.shrinkRetainingCapacity(structs_len);
        self.arrays.shrinkRetainingCapacity(arrays_len);
        self.tags.shrinkRetainingCapacity(tags_len);
        self.exns.shrinkRetainingCapacity(exns_len);
        self.extern_boxes.shrinkRetainingCapacity(extern_boxes_len);
    }

    pub fn struct_(self: *Store, addr: StructAddr) *StructInst {
        return &self.structs.items[addr];
    }

    pub fn array(self: *Store, addr: ArrayAddr) *ArrayInst {
        return &self.arrays.items[addr];
    }

    pub fn tag(self: *Store, addr: TagAddr) *TagInst {
        return &self.tags.items[addr];
    }

    pub fn exn(self: *Store, addr: ExnAddr) *ExnInst {
        return &self.exns.items[addr];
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
    /// 上限（max）またはホスト側の総量上限（`memory_cap`）超過時は null
    /// （memory.grow は -1 を返す）。拡張部分はゼロ初期化。
    pub fn growMem(self: *Store, addr: MemAddr, delta_pages: u64) std.mem.Allocator.Error!?u64 {
        const mi = &self.mems.items[addr];
        const old_pages: u64 = mi.data.len / PAGE_SIZE;
        const new_pages = std.math.add(u64, old_pages, delta_pages) catch return null;
        if (mi.type.limits.max) |max| {
            if (new_pages > max) return null;
        }
        const new_byte_len = std.math.mul(u64, new_pages, PAGE_SIZE) catch return null;
        if (self.memory_cap) |cap| {
            if (new_byte_len > cap) return null;
            const others = self.totalMemoryBytes() - mi.data.len;
            if (new_byte_len > cap - others) return null;
        }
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
            .values => |*vs| {
                const new = try self.alloc.realloc(vs.*, new_len);
                @memset(new[old_len..], init_val);
                vs.* = new;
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

test "allocateTableInModule creates GC reference table with module types" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const types = [_]module.SubType{.{ .composite = .{ .struct_ = .{ .fields = &.{} } } }};
    const table_type = module.TableType{
        .elem_type = .{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 0 } } },
        .limits = .{ .min = 1, .max = null },
    };
    const t = try s.allocateTableInModule(table_type, &types);
    const table = s.table(t);
    try testing.expect(table.elements == .values);
    try testing.expect(table.elements.values[0].funcref == null);

    const old = try s.growTable(t, 1, .{ .struct_ref = 7 });
    try testing.expectEqual(@as(?usize, 1), old);
    try testing.expectEqual(@as(usize, 2), s.table(t).len());
    try testing.expectEqual(@as(?StructAddr, 7), s.table(t).elements.values[1].struct_ref);
}

test "rollbackTo removes added entries" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    _ = try s.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    _ = try s.allocateMem(.{ .limits = .{ .min = 1, .max = null } });
    _ = try s.allocateGlobal(.{ .value = .{ .i32 = 0 }, .mutable = false });
    _ = try s.allocateTable(.{ .elem_type = .funcref, .limits = .{ .min = 2, .max = null } });
    const values = [_]Value{.{ .i32 = 1 }};
    _ = try s.allocateStruct(0, 1, &values);
    _ = try s.allocateArray(0, 2, &values);
    _ = try s.wrapExtern(.{ .i32 = 3 });

    try testing.expectEqual(@as(usize, 1), s.funcs.items.len);
    try testing.expectEqual(@as(usize, 1), s.mems.items.len);
    try testing.expectEqual(@as(usize, 1), s.globals.items.len);
    try testing.expectEqual(@as(usize, 1), s.tables.items.len);
    try testing.expectEqual(@as(usize, 1), s.structs.items.len);
    try testing.expectEqual(@as(usize, 1), s.arrays.items.len);
    try testing.expectEqual(@as(usize, 1), s.extern_boxes.items.len);

    s.rollbackTo(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);

    try testing.expectEqual(@as(usize, 0), s.funcs.items.len);
    try testing.expectEqual(@as(usize, 0), s.mems.items.len);
    try testing.expectEqual(@as(usize, 0), s.globals.items.len);
    try testing.expectEqual(@as(usize, 0), s.tables.items.len);
    try testing.expectEqual(@as(usize, 0), s.structs.items.len);
    try testing.expectEqual(@as(usize, 0), s.arrays.items.len);
    try testing.expectEqual(@as(usize, 0), s.extern_boxes.items.len);
}

test "Store.deinit frees heap objects" {
    var s = Store.init(testing.allocator);
    const values = [_]Value{ .{ .i32 = 1 }, .{ .i31 = 2 } };
    _ = try s.allocateStruct(0, 1, &values);
    _ = try s.allocateArray(0, 2, &values);
    _ = try s.wrapExtern(.{ .i31 = 3 });
    s.deinit();
}

test "Store.memory_cap applies to allocateMem and growMem" {
    const st_test = testing.allocator;
    var s = Store.init(st_test);
    defer s.deinit();
    s.memory_cap = 2 * PAGE_SIZE;
    const mt = MemType{ .limits = .{ .min = 1, .max = null } };
    const m0 = try s.allocateMem(mt);
    try testing.expectEqual(@as(u64, PAGE_SIZE), s.totalMemoryBytes());
    // 1 ページ grow は上限ちょうどに収まる。
    try testing.expectEqual(@as(?u64, 1), try s.growMem(m0, 1));
    try testing.expectEqual(@as(u64, 2 * PAGE_SIZE), s.totalMemoryBytes());
    // もう 1 ページの grow は上限超過で null（memory.grow は -1）。
    try testing.expectEqual(@as(?u64, null), try s.growMem(m0, 1));
    // 新しい 1 ページメモリの割当ても上限超過。
    try testing.expectError(error.MemoryLimitExceeded, s.allocateMem(mt));
}

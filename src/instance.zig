const std = @import("std");
const store = @import("store.zig");
const module = @import("module.zig");
const value = @import("value.zig");
const reader = @import("reader.zig");

const Store = store.Store;
const Module = module.Module;
const Value = value.Value;
const FuncAddr = store.FuncAddr;
const MemAddr = store.MemAddr;
const GlobalAddr = store.GlobalAddr;
const TableAddr = store.TableAddr;
const DataAddr = store.DataAddr;
const ElemAddr = store.ElemAddr;
const TagAddr = store.TagAddr;

pub const Error = error{
    /// 解決済みインポートの個数が module.imports と一致しない。
    ImportCountMismatch,
    /// 解決済みインポートの種類が ImportDesc の種類と一致しない。
    ImportKindMismatch,
    /// リミット不正（min > max）。
    InvalidLimits,
    InvalidTypeIndex,
    InvalidFuncIndex,
    InvalidGlobalIndex,
    InvalidTableIndex,
    InvalidTagIndex,
    /// グローバル初期化式が不正（const 式以外の命令）。
    InvalidConstExpr,
    /// 初期化式のヒープ型・値型が不正。
    InvalidValueType,
    /// 要素セグメントの適用先テーブルが存在しない。
    NoTable,
    /// 要素セグメントがテーブルの範囲を超える。
    ElemOutOfBounds,
    /// 要素セグメントのオフセット式が適用先テーブルのアドレス型と一致しない。
    ElemOffsetTypeMismatch,
    /// 要素セグメントの要素型が適用先テーブルの要素型と一致しない。
    ElemTypeMismatch,
    /// データセグメントの適用先となるメモリ 0 が存在しない。
    NoMemory,
    /// データセグメントがメモリの範囲を超える。
    DataOutOfBounds,
    /// データセグメントのオフセット式が適用先メモリのアドレス型と一致しない。
    DataOffsetTypeMismatch,
    /// ホスト側のメモリ総量上限（Store.memory_cap）を超えた。
    MemoryLimitExceeded,
} || std.mem.Allocator.Error || reader.Error;

/// 解決済みの外部値（インポート解決結果・エクスポートの指し先）。
pub const Extern = union(enum) {
    func: FuncAddr,
    mem: MemAddr,
    global: GlobalAddr,
    table: TableAddr,
    tag: TagAddr,
};

/// 解決済みエクスポート（名前 → 外部値）。
pub const ExportInst = struct {
    name: []const u8,
    value: Extern,
};

/// モジュールのインスタンス化結果。
///
/// wasm の index 空間（インポートが先、定義が後）から Store 内の
/// アドレスへのマッピングと、解決済みエクスポートを保持する。
/// 実際の関数・メモリ・グローバルの本体は Store が所有する。
pub const Instance = struct {
    funcs: []const FuncAddr,
    mems: []const MemAddr,
    globals: []const GlobalAddr,
    tables: []const TableAddr,
    tags: []const TagAddr = &.{},
    data: []const DataAddr,
    elems: []const ElemAddr,
    exports: []const ExportInst,
    /// start セクションの関数（存在すれば解決済みアドレス）。
    start: ?FuncAddr,

    /// Instance 自身が `alloc` から確保したマッピング配列を解放する。
    /// Store 内の本体は解放しない（Store の責務）。
    pub fn deinit(self: *Instance, alloc: std.mem.Allocator) void {
        alloc.free(self.funcs);
        alloc.free(self.mems);
        alloc.free(self.globals);
        alloc.free(self.tables);
        alloc.free(self.tags);
        alloc.free(self.data);
        alloc.free(self.elems);
        alloc.free(self.exports);
    }
};

/// モジュールをインスタンス化する。
///
/// `imports` は `module.imports` と同数・同順の「解決済み」外部値。
/// 名前照合・権限ラップは呼び出し側（Engine / permission 層）の責務とし、
/// ここでは機械的な割当と index→address マッピングだけを行う。
///
/// `module_idx` は Engine が保持するモジュールリスト上のインデックス。
/// `FuncInst.code.wasm.module` に記録され、Interpreter が対応する
/// Module を引くために使う。
pub fn instantiate(
    alloc: std.mem.Allocator,
    st: *Store,
    module_idx: u32,
    m: *const Module,
    imports: []const Extern,
) Error!Instance {
    if (imports.len != m.imports.len) return error.ImportCountMismatch;

    // 種類ごとにインポート数を数える。
    var imported_funcs: usize = 0;
    var imported_mems: usize = 0;
    var imported_globals: usize = 0;
    var imported_tables: usize = 0;
    var imported_tags: usize = 0;
    for (m.imports) |imp| {
        switch (imp.desc) {
            .func => imported_funcs += 1,
            .mem => imported_mems += 1,
            .global => imported_globals += 1,
            .table => imported_tables += 1,
            .tag => imported_tags += 1,
        }
    }

    // 定義メモリ/テーブルの min <= max を確認（確保の妥当性のため）。
    for (m.mems) |mt| {
        if (mt.limits.max) |max| {
            if (max < mt.limits.min) return error.InvalidLimits;
        }
    }
    for (m.tables) |tt| {
        if (tt.limits.max) |max| {
            if (max < tt.limits.min) return error.InvalidLimits;
        }
    }

    // index→address のマッピング配列（フル index 空間）。
    const funcs = try alloc.alloc(FuncAddr, imported_funcs + m.funcs.len);
    errdefer alloc.free(funcs);
    const mems = try alloc.alloc(MemAddr, imported_mems + m.mems.len);
    errdefer alloc.free(mems);
    const globals = try alloc.alloc(GlobalAddr, imported_globals + m.globals.len);
    errdefer alloc.free(globals);
    const tables = try alloc.alloc(TableAddr, imported_tables + m.tables.len);
    errdefer alloc.free(tables);
    const tags = try alloc.alloc(TagAddr, imported_tags + m.tags.len);
    errdefer alloc.free(tags);
    const data = try alloc.alloc(DataAddr, m.data.len);
    errdefer alloc.free(data);
    const elems = try alloc.alloc(ElemAddr, m.elems.len);
    errdefer alloc.free(elems);

    // インポートを順に解決（種類の整合を確認しつつマッピングへ書き込む）。
    var fi: usize = 0;
    var mi: usize = 0;
    var gi: usize = 0;
    var ti: usize = 0;
    var tai: usize = 0;
    for (m.imports, imports) |imp, ext| {
        switch (imp.desc) {
            .func => {
                if (std.meta.activeTag(ext) != .func) return error.ImportKindMismatch;
                funcs[fi] = ext.func;
                fi += 1;
            },
            .mem => {
                if (std.meta.activeTag(ext) != .mem) return error.ImportKindMismatch;
                mems[mi] = ext.mem;
                mi += 1;
            },
            .global => {
                if (std.meta.activeTag(ext) != .global) return error.ImportKindMismatch;
                globals[gi] = ext.global;
                gi += 1;
            },
            .table => {
                if (std.meta.activeTag(ext) != .table) return error.ImportKindMismatch;
                tables[ti] = ext.table;
                ti += 1;
            },
            .tag => {
                if (std.meta.activeTag(ext) != .tag) return error.ImportKindMismatch;
                tags[tai] = ext.tag;
                tai += 1;
            },
        }
    }

    // 定義関数を割り当てる。`func` は bodies への添字（定義関数のみ）。
    for (m.funcs, 0..) |type_idx, i| {
        const func_type = m.funcType(type_idx) orelse return error.InvalidTypeIndex;
        const addr = try st.allocateFunc(.{
            .type = func_type,
            .code = .{ .wasm = .{ .module = module_idx, .func = @intCast(i) } },
        });
        funcs[imported_funcs + i] = addr;
    }

    // 定義メモリを割り当てる。
    for (m.mems, 0..) |mt, i| {
        mems[imported_mems + i] = try st.allocateMem(mt);
    }

    // 定義グローバルを割り当てる（初期化式を評価）。
    for (m.globals, 0..) |g, i| {
        const count = imported_globals + i; // 既に初期化済みのグローバル数
        const v = try evalConstExpr(st, module_idx, funcs, globals, count, m.types, g.init);
        globals[count] = try st.allocateGlobal(.{ .value = v, .mutable = g.type.mutable });
    }

    // 定義テーブルを割り当てる（初期要素は null）。
    for (m.tables, 0..) |tt, i| {
        tables[imported_tables + i] = try st.allocateTableInModule(tt, m.types);
    }

    // 定義タグを割り当てる。
    for (m.tags, 0..) |tt, i| {
        tags[imported_tags + i] = try st.allocateTag(.{ .type = tt });
    }

    // 要素セグメントを実体化する（index 空間を確立）。
    // アクティブ・declarative は即時適用後に dropped になり内容は不要なので空列を保持する。
    // passive の funcidx 列は table.init 実行時の解決用に保持する。
    for (m.elems, 0..) |elem, i| {
        // declarative セグメントは関数参照の宣言が目的なので、funcidx をここで検証する。
        if (elem.mode == .declarative) {
            switch (elem.init) {
                .funcs => |f| for (f) |fidx| {
                    if (fidx >= funcs.len) return error.InvalidFuncIndex;
                },
                .exprs => {},
            }
        }
        const seg_funcs: []const u32 = switch (elem.init) {
            .funcs => |f| if (elem.mode == .passive) f else &.{},
            .exprs => &.{},
        };
        elems[i] = try st.allocateElem(seg_funcs, elem.mode != .passive);
    }

    // アクティブ要素セグメントを即時適用する。
    // この時点で全グローバルが初期化済みなので、オフセット式は任意のグローバルを参照できる。
    for (m.elems) |elem| {
        if (elem.mode != .active) continue;
        if (tables.len == 0) return error.NoTable;
        if (elem.table_idx >= tables.len) return error.InvalidTableIndex;
        const offset_val = try evalConstExpr(st, module_idx, funcs, globals, globals.len, m.types, elem.offset);
        const table = st.table(tables[elem.table_idx]);
        const offset: u64 = switch (table.type.limits.addr_type) {
            .i32 => switch (offset_val) {
                .i32 => |x| if (x < 0) return error.ElemOutOfBounds else @as(u64, @as(u32, @bitCast(x))),
                else => return error.ElemOffsetTypeMismatch,
            },
            .i64 => switch (offset_val) {
                .i64 => |x| if (x < 0) return error.ElemOutOfBounds else @bitCast(x),
                else => return error.ElemOffsetTypeMismatch,
            },
        };
        const base: usize = @intCast(offset);
        switch (elem.init) {
            .funcs => |fidxs| {
                if (base + fidxs.len > table.len()) return error.ElemOutOfBounds;
                switch (table.elements) {
                    .funcs => |es| {
                        for (fidxs, 0..) |fidx, k| {
                            if (fidx >= funcs.len) return error.InvalidFuncIndex;
                            es[base + k] = funcs[fidx];
                        }
                    },
                    .externs, .values => return error.ElemTypeMismatch,
                }
            },
            .exprs => |exprs| {
                if (base + exprs.len > table.len()) return error.ElemOutOfBounds;
                switch (table.elements) {
                    .funcs => |es| {
                        for (exprs, 0..) |expr, k| {
                            const v = try evalConstExpr(st, module_idx, funcs, globals, globals.len, m.types, expr);
                            es[base + k] = switch (v) {
                                .funcref => |a| a,
                                else => return error.ElemTypeMismatch,
                            };
                        }
                    },
                    .externs => |es| {
                        for (exprs, 0..) |expr, k| {
                            const v = try evalConstExpr(st, module_idx, funcs, globals, globals.len, m.types, expr);
                            es[base + k] = switch (v) {
                                .externref => |p| p,
                                else => return error.ElemTypeMismatch,
                            };
                        }
                    },
                    .values => |es| {
                        for (exprs, 0..) |expr, k| {
                            const v = try evalConstExpr(st, module_idx, funcs, globals, globals.len, m.types, expr);
                            es[base + k] = v;
                        }
                    },
                }
            },
        }
    }

    // データセグメントを実体化する。アクティブは適用後に dropped になり内容は不要なので空列を保持。
    for (m.data, 0..) |seg, i| {
        const bytes: []const u8 = if (seg.mode == .active) &.{} else seg.bytes;
        data[i] = try st.allocateData(bytes, seg.mode == .active);
    }

    // アクティブデータセグメントを即時適用する。
    for (m.data) |seg| {
        if (seg.mode != .active) continue;
        if (seg.mem_idx >= mems.len) return error.NoMemory;
        const offset_val = try evalConstExpr(st, module_idx, funcs, globals, globals.len, m.types, seg.offset);
        const mem = st.mem(mems[seg.mem_idx]);
        const offset: u64 = switch (mem.type.limits.addr_type) {
            .i32 => switch (offset_val) {
                .i32 => |x| if (x < 0) return error.DataOutOfBounds else @as(u64, @as(u32, @bitCast(x))),
                else => return error.DataOffsetTypeMismatch,
            },
            .i64 => switch (offset_val) {
                .i64 => |x| if (x < 0) return error.DataOutOfBounds else @bitCast(x),
                else => return error.DataOffsetTypeMismatch,
            },
        };
        const base: usize = @intCast(offset);
        if (base + seg.bytes.len > mem.data.len) return error.DataOutOfBounds;
        @memcpy(mem.data[base .. base + seg.bytes.len], seg.bytes);
    }

    // エクスポートを解決する。
    const exports = try alloc.alloc(ExportInst, m.exports.len);
    errdefer alloc.free(exports);
    for (m.exports, 0..) |e, i| {
        exports[i] = .{ .name = e.name, .value = try resolveExport(funcs, mems, globals, tables, tags, e) };
    }

    // start 関数を解決する。
    const start_addr: ?FuncAddr = if (m.start) |s| blk: {
        if (s >= funcs.len) return error.InvalidFuncIndex;
        break :blk funcs[s];
    } else null;

    return .{
        .funcs = funcs,
        .mems = mems,
        .globals = globals,
        .tables = tables,
        .tags = tags,
        .data = data,
        .elems = elems,
        .exports = exports,
        .start = start_addr,
    };
}

fn resolveExport(
    funcs: []const FuncAddr,
    mems: []const MemAddr,
    globals: []const GlobalAddr,
    tables: []const TableAddr,
    tags: []const TagAddr,
    e: module.Export,
) Error!Extern {
    return switch (e.desc) {
        .func => |idx| blk: {
            if (idx >= funcs.len) return error.InvalidFuncIndex;
            break :blk .{ .func = funcs[idx] };
        },
        .mem => |idx| blk: {
            if (idx >= mems.len) return error.InvalidFuncIndex;
            break :blk .{ .mem = mems[idx] };
        },
        .global => |idx| blk: {
            if (idx >= globals.len) return error.InvalidGlobalIndex;
            break :blk .{ .global = globals[idx] };
        },
        .table => |idx| blk: {
            if (idx >= tables.len) return error.InvalidTableIndex;
            break :blk .{ .table = tables[idx] };
        },
        .tag => |idx| blk: {
            if (idx >= tags.len) return error.InvalidTagIndex;
            break :blk .{ .tag = tags[idx] };
        },
    };
}

/// グローバル初期化式（const 式）を評価する。
///
/// `funcs` はフル index 空間の関数マッピング（`ref.func` の解決用）。
/// `globals` はフル index 空間のマッピング。`count` は「既に初期化済みの
/// グローバル数」で、`global.get` が参照できるのはこれより小さい index のみ
/// （後のグローバルはまだ値が確定していない）。
/// `types` はモジュールの型空間（`ref.null` の型インデックス解決用）。
fn evalConstExpr(
    st: *Store,
    module_idx: u32,
    funcs: []const FuncAddr,
    globals: []const GlobalAddr,
    count: usize,
    types: []const module.SubType,
    bytes: []const u8,
) Error!Value {
    var r = reader.Reader.init(bytes);
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(st.alloc);
    while (true) {
        const op = try r.readByte();
        switch (op) {
            0x0B => return if (stack.pop()) |v| v else .{ .i32 = 0 }, // end
            0x41 => try stack.append(st.alloc, .{ .i32 = try r.readSleb32() }),
            0x42 => try stack.append(st.alloc, .{ .i64 = try r.readSleb64() }),
            0x43 => try stack.append(st.alloc, .{ .f32 = try readF32(&r) }),
            0x44 => try stack.append(st.alloc, .{ .f64 = try readF64(&r) }),
            0x23 => {
                const idx = try r.readUleb32();
                if (idx >= count) return error.InvalidGlobalIndex;
                try stack.append(st.alloc, st.global(globals[idx]).value);
            },
            0x6A, 0x6B, 0x6C => { // i32.add/sub/mul（extended const）
                const b = try popConst(st, &stack);
                const av = try popConst(st, &stack);
                if (std.meta.activeTag(av) != .i32 or std.meta.activeTag(b) != .i32) return error.InvalidConstExpr;
                const res: i32 = switch (op) {
                    0x6A => av.i32 +% b.i32,
                    0x6B => av.i32 -% b.i32,
                    0x6C => av.i32 *% b.i32,
                    else => unreachable,
                };
                try stack.append(st.alloc, .{ .i32 = res });
            },
            0x7C, 0x7D, 0x7E => { // i64.add/sub/mul（extended const）
                const b = try popConst(st, &stack);
                const av = try popConst(st, &stack);
                if (std.meta.activeTag(av) != .i64 or std.meta.activeTag(b) != .i64) return error.InvalidConstExpr;
                const res: i64 = switch (op) {
                    0x7C => av.i64 +% b.i64,
                    0x7D => av.i64 -% b.i64,
                    0x7E => av.i64 *% b.i64,
                    else => unreachable,
                };
                try stack.append(st.alloc, .{ .i64 = res });
            },
            0xD0 => { // ref.null (heaptype)
                const ht = try value.readHeapType(&r);
                switch (ht) {
                    .type_idx => |ti| if (ti >= types.len) return error.InvalidTypeIndex,
                    else => {},
                }
                try stack.append(st.alloc, value.nullValueForHeapType(ht));
            },
            0xD2 => { // ref.func (funcidx)
                const idx = try r.readUleb32();
                if (idx >= funcs.len) return error.InvalidFuncIndex;
                try stack.append(st.alloc, .{ .funcref = funcs[idx] });
            },
            0xFD => { // v128.const（サブオペコード 0x0C + 16 バイト）
                const sub = try r.readUleb32();
                if (sub != 0x0C) return error.InvalidConstExpr;
                const b = try r.readBytes(16);
                var v: [16]u8 = undefined;
                @memcpy(&v, b);
                try stack.append(st.alloc, .{ .v128 = v });
            },
            0xFB => { // GC const 演算
                const sub = try r.readUleb32();
                switch (sub) {
                    0x00, 0x01 => { // struct.new / struct.new_default
                        const ti = try r.readUleb32();
                        if (ti >= types.len) return error.InvalidTypeIndex;
                        const fields = switch (types[ti].composite) {
                            .struct_ => |s| s.fields,
                            else => return error.InvalidConstExpr,
                        };
                        if (sub == 0x00) {
                            if (stack.items.len < fields.len) return error.InvalidConstExpr;
                            const start = stack.items.len - fields.len;
                            for (fields, 0..) |f, i| {
                                stack.items[start + i] = try packConstStorage(f.storage, stack.items[start + i]);
                            }
                            const addr = try st.allocateStruct(module_idx, ti, stack.items[start..]);
                            stack.items.len = start;
                            try stack.append(st.alloc, .{ .struct_ref = addr });
                        } else {
                            const vals = try st.alloc.alloc(Value, fields.len);
                            defer st.alloc.free(vals);
                            for (fields, 0..) |f, i| vals[i] = constDefaultStorage(f.storage);
                            const addr = try st.allocateStruct(module_idx, ti, vals);
                            try stack.append(st.alloc, .{ .struct_ref = addr });
                        }
                    },
                    0x06, 0x07 => { // array.new / array.new_default
                        const ti = try r.readUleb32();
                        if (ti >= types.len) return error.InvalidTypeIndex;
                        const field = switch (types[ti].composite) {
                            .array => |a| a.field,
                            else => return error.InvalidConstExpr,
                        };
                        const len_v = try popConst(st, &stack);
                        const len_i: i32 = switch (len_v) {
                            .i32 => |x| x,
                            else => return error.InvalidConstExpr,
                        };
                        if (len_i < 0) return error.InvalidConstExpr;
                        const len: usize = @intCast(len_i);
                        const elem_val: Value = if (sub == 0x06) blk: {
                            const init = try popConst(st, &stack);
                            break :blk try packConstStorage(field.storage, init);
                        } else constDefaultStorage(field.storage);
                        const elems = try st.alloc.alloc(Value, len);
                        defer st.alloc.free(elems);
                        @memset(elems, elem_val);
                        const addr = try st.allocateArray(module_idx, ti, elems);
                        try stack.append(st.alloc, .{ .array_ref = addr });
                    },
                    0x08 => { // array.new_fixed
                        const ti = try r.readUleb32();
                        const n = try r.readUleb32();
                        if (ti >= types.len) return error.InvalidTypeIndex;
                        const field = switch (types[ti].composite) {
                            .array => |a| a.field,
                            else => return error.InvalidConstExpr,
                        };
                        const count_n: usize = @intCast(n);
                        if (stack.items.len < count_n) return error.InvalidConstExpr;
                        const start = stack.items.len - count_n;
                        for (stack.items[start..]) |*slot| {
                            slot.* = try packConstStorage(field.storage, slot.*);
                        }
                        const addr = try st.allocateArray(module_idx, ti, stack.items[start..]);
                        stack.items.len = start;
                        try stack.append(st.alloc, .{ .array_ref = addr });
                    },
                    0x1A => { // any.convert_extern
                        const v = try popConst(st, &stack);
                        const out: Value = switch (v) {
                            .externref => |p| if (p) |ptr|
                                st.unwrapExtern(ptr) orelse .{ .externref = ptr }
                            else
                                value.nullValueForHeapType(.any),
                            else => return error.InvalidConstExpr,
                        };
                        try stack.append(st.alloc, out);
                    },
                    0x1B => { // extern.convert_any
                        const v = try popConst(st, &stack);
                        const out: Value = blk: {
                            if (constIsNull(v)) break :blk .{ .externref = null };
                            break :blk switch (v) {
                                .externref => v,
                                .i31, .struct_ref, .array_ref => .{ .externref = try st.wrapExtern(v) },
                                else => return error.InvalidConstExpr,
                            };
                        };
                        try stack.append(st.alloc, out);
                    },
                    0x1C => { // ref.i31
                        const v = try popConst(st, &stack);
                        const x: i32 = switch (v) {
                            .i32 => |xv| xv,
                            else => return error.InvalidConstExpr,
                        };
                        const bits: u32 = @bitCast(x);
                        try stack.append(st.alloc, .{ .i31 = @intCast(bits & 0x7FFFFFFF) });
                    },
                    else => return error.InvalidConstExpr,
                }
            },
            else => return error.InvalidConstExpr,
        }
    }
}

fn popConst(st: *Store, stack: *std.ArrayList(Value)) Error!Value {
    _ = st;
    return stack.pop() orelse error.InvalidConstExpr;
}

fn packConstStorage(storage: module.StorageType, v: Value) Error!Value {
    return switch (storage) {
        .i8 => switch (v) {
            .i32 => |x| .{ .i32 = @intCast(@as(u8, @truncate(@as(u32, @bitCast(x))))) },
            else => error.InvalidConstExpr,
        },
        .i16 => switch (v) {
            .i32 => |x| .{ .i32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(x))))) },
            else => error.InvalidConstExpr,
        },
        .val => v,
    };
}

fn constDefaultStorage(storage: module.StorageType) Value {
    return switch (storage) {
        .i8, .i16 => .{ .i32 = 0 },
        .val => |vt| switch (vt) {
            .i32 => .{ .i32 = 0 },
            .i64 => .{ .i64 = 0 },
            .f32 => .{ .f32 = 0 },
            .f64 => .{ .f64 = 0 },
            .v128 => .{ .v128 = @as([16]u8, @splat(0)) },
            .ref => |rt| value.nullValueForHeapType(rt.heap_type),
        },
    };
}

fn constIsNull(v: Value) bool {
    return switch (v) {
        .funcref => |a| a == null,
        .externref => |p| p == null,
        .struct_ref => |a| a == null,
        .array_ref => |a| a == null,
        else => false,
    };
}

fn readF32(r: *reader.Reader) !f32 {
    const b = try r.readBytes(4);
    return @bitCast(std.mem.readInt(u32, b[0..4], .little));
}

fn readF64(r: *reader.Reader) !f64 {
    const b = try r.readBytes(8);
    return @bitCast(std.mem.readInt(u64, b[0..8], .little));
}

// ---- テスト ----

const testing = std.testing;

const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    module: Module,

    fn deinit(self: *Decoded) void {
        self.arena.deinit();
    }
};

fn decodeBytes(bytes: []const u8) !Decoded {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const dec = @import("decoder.zig").Decoder;
    var d = dec.init(arena.allocator(), bytes);
    const m = try d.decode();
    return .{ .arena = arena, .module = m };
}

test "instantiate defined function maps to wasm code address" {
    // (module (func (result i32) i32.const 42))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type: () -> i32
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x0A, 0x06, 0x01, 0x04, 0x00, 0x41, 0x2A, 0x0B, // code
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.funcs.len);
    const fa = inst.funcs[0];
    try testing.expectEqual(store.Code{ .wasm = .{ .module = 0, .func = 0 } }, st.func(fa).code);
}

test "instantiate memory is allocated and zeroed" {
    // (module (memory 1))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.mems.len);
    try testing.expectEqual(@as(usize, store.PAGE_SIZE), st.mem(inst.mems[0]).data.len);
}

test "instantiate global evaluates const initializer" {
    // (module (global (mut i32) (i32.const 42)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x2A, 0x0B, // global: mut i32, i32.const 42
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.globals.len);
    try testing.expectEqual(Value{ .i32 = 42 }, st.global(inst.globals[0]).value);
    try testing.expect(st.global(inst.globals[0]).mutable);
}

test "instantiate v128 global evaluates v128.const" {
    // (module (global v128 (v128.const i8x16 0..15)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x16, 0x01, 0x7B, 0x00, // global: count=1, v128, immutable
        0xFD, 0x0C, // v128.const
        0x00, 0x01,
        0x02, 0x03,
        0x04, 0x05,
        0x06, 0x07,
        0x08, 0x09,
        0x0A, 0x0B,
        0x0C, 0x0D,
        0x0E, 0x0F,
        0x0B, // end
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.globals.len);
    const expected = [16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    try testing.expectEqualSlices(u8, &expected, &st.global(inst.globals[0]).value.v128);
}

test "instantiate global.get references earlier global" {
    // (module (global i32 (i32.const 7)) (global i32 (global.get 0)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x0B, 0x02,
        0x7F, 0x00, 0x41, 0x07, 0x0B, // global 0: i32.const 7
        0x7F, 0x00, 0x23, 0x00, 0x0B, // global 1: global.get 0
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), inst.globals.len);
    try testing.expectEqual(Value{ .i32 = 7 }, st.global(inst.globals[1]).value);
}

test "instantiate globals with extended const arithmetic" {
    // (module
    //   (global i32 (i32.add (i32.const 20) (i32.const 22)))
    //   (global i64 (i64.mul (i64.const 6) (i64.const 7))))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x11, 0x02, 0x7F, 0x00, 0x41, 0x14, 0x41,
        0x16, 0x6A, 0x0B, 0x7E, 0x00, 0x42, 0x06, 0x42,
        0x07, 0x7E, 0x0B,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();
    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(Value{ .i32 = 42 }, st.global(inst.globals[0]).value);
    try testing.expectEqual(Value{ .i64 = 42 }, st.global(inst.globals[1]).value);
}

test "extended const arithmetic wraps and supports subtraction" {
    // (module
    //   (global i32 (i32.sub (i32.const 5) (i32.const 12)))
    //   (global i64 (i64.sub (i64.const 5) (i64.const 12)))
    //   (global i32 (i32.add (i32.const 2147483647) (i32.const 1)))
    //   (global i64 (i64.mul (i64.const 4294967296) (i64.const 4294967296))))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x2D, 0x04, 0x7F, 0x00, 0x41, 0x05, 0x41,
        0x0C, 0x6B, 0x0B, 0x7E, 0x00, 0x42, 0x05, 0x42,
        0x0C, 0x7D, 0x0B, 0x7F, 0x00, 0x41, 0xFF, 0xFF,
        0xFF, 0xFF, 0x07, 0x41, 0x01, 0x6A, 0x0B, 0x7E,
        0x00, 0x42, 0x80, 0x80, 0x80, 0x80, 0x10, 0x42,
        0x80, 0x80, 0x80, 0x80, 0x10, 0x7E, 0x0B,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();
    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(Value{ .i32 = -7 }, st.global(inst.globals[0]).value);
    try testing.expectEqual(Value{ .i64 = -7 }, st.global(inst.globals[1]).value);
    try testing.expectEqual(Value{ .i32 = std.math.minInt(i32) }, st.global(inst.globals[2]).value);
    try testing.expectEqual(Value{ .i64 = 0 }, st.global(inst.globals[3]).value);
}

test "instantiate global with typed reference ref.null" {
    // (module (type (func)) (type (struct))
    //   (global (ref null 1) (ref.null 1)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x02, 0x60, 0x00, 0x00, 0x5F, 0x00, // types: func, empty struct
        0x06, 0x07, 0x01, 0x63, 0x01, 0x00, 0xD0, 0x01, 0x0B, // global: (ref null type 1) = ref.null 1
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();
    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.globals.len);
    try testing.expect(st.global(inst.globals[0]).value.eql(.{ .funcref = null }));
}

test "instantiate global with abstract GC reference ref.null" {
    // (module (global (ref null any) (ref.null any)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x07, 0x01, 0x63, 0x6E, 0x00, 0xD0, 0x6E, 0x0B, // global: (ref null any) = ref.null any
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();
    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expect(st.global(inst.globals[0]).value.eql(.{ .funcref = null }));
}

test "instantiate global with out-of-range ref.null type index fails" {
    // (module (type (func)) (global (ref null 5) (ref.null 5)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x06, 0x07,
        0x01, 0x63, 0x05, 0x00, 0xD0, 0x05, 0x0B,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();
    try testing.expectError(error.InvalidTypeIndex, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate global ref.null funcref" {
    // (module (global funcref (ref.null funcref)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x06, 0x01, 0x70, 0x00, 0xD0, 0x70, 0x0B, // global: const funcref (ref.null funcref)
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.globals.len);
    try testing.expect(st.global(inst.globals[0]).value.eql(.{ .funcref = null }));
}

test "instantiate global ref.func" {
    // (module (func) (global funcref (ref.func 0)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // func: 1 (type 0)
        0x06, 0x06, 0x01, 0x70, 0x00, 0xD2, 0x00, 0x0B, // global: const funcref (ref.func 0)
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.globals.len);
    try testing.expect(st.global(inst.globals[0]).value.eql(.{ .funcref = inst.funcs[0] }));
}

test "instantiate global ref.func out of range" {
    // (module (func) (global funcref (ref.func 5)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // func: 1 (type 0)
        0x06, 0x06, 0x01, 0x70, 0x00, 0xD2, 0x05, 0x0B, // global: const funcref (ref.func 5)
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.InvalidFuncIndex, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate elem expr form applies ref.func and ref.null" {
    // (module (type (func)) (func) (table 2 funcref)
    //   (elem (i32.const 0) funcref (ref.func 0) (ref.null funcref)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // func: 1 (type 0)
        0x04, 0x04, 0x01, 0x70, 0x00, 0x02, // table: 1, funcref, min 2
        0x09, 0x0C, 0x01, 0x04, 0x41, 0x00, 0x0B, 0x02, 0xD2, 0x00, 0x0B, 0xD0, 0x70, 0x0B, // elem: flag 4, ref.func 0 + ref.null
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    const es = st.table(inst.tables[0]).elements.funcs;
    try testing.expectEqual(inst.funcs[0], es[0].?);
    try testing.expect(es[1] == null);
}

test "instantiate table is allocated and mapped" {
    // (module (table 1 funcref))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1, funcref, min 1
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.tables.len);
    try testing.expectEqual(@as(usize, 1), st.table(inst.tables[0]).elements.funcs.len);
    try testing.expect(st.table(inst.tables[0]).elements.funcs[0] == null);
}

test "instantiate applies elem segment to table" {
    // (module (type (func)) (func) (table 1 funcref) (elem (i32.const 0) 0))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1 (type 0)
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1, funcref, min 1
        0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01, 0x00, // elem: [0] at offset 0
        0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B, // code
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.tables.len);
    try testing.expectEqual(inst.funcs[0], st.table(inst.tables[0]).elements.funcs[0].?);
}

test "instantiate elem segment out of bounds" {
    // table min 1 に対して offset 1 の要素セグメントは範囲外
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00,
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table min 1
        0x09, 0x07, 0x01, 0x00, 0x41, 0x01, 0x0B, 0x01, 0x00, // elem: offset 1, [0]
        0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.ElemOutOfBounds, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate elem without table traps" {
    // (module (elem (i32.const 0) 0)) — テーブルなし
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01,
        0x00,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.NoTable, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate elem non-i32 offset traps" {
    // (module (table 1 funcref) (elem (i64.const 0) 0)) — オフセットが i64
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1, funcref, min 1
        0x09, 0x07, 0x01, 0x00, 0x42, 0x00, 0x0B, 0x01, 0x00, // elem: offset i64.const 0
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.ElemOffsetTypeMismatch, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate elem invalid func index traps" {
    // (module (table 1 funcref) (elem (i32.const 0) 5)) — 関数なしで funcidx 5
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x09, 0x07,
        0x01, 0x00, 0x41, 0x00, 0x0B, 0x01, 0x05,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.InvalidFuncIndex, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate applies data segment to memory" {
    // (module (memory 1) (data (i32.const 0) "hi"))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x08, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x02, 0x68, 0x69, // data: offset 0, "hi"
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.mems.len);
    const mem = st.mem(inst.mems[0]);
    try testing.expectEqualSlices(u8, "hi", mem.data[0..2]);
    try testing.expectEqual(@as(u8, 0), mem.data[2]);
}

test "instantiate data segment out of bounds" {
    // (module (memory 1) (data (i32.const -1) "x"))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x07, 0x01, 0x00, 0x41, 0x7F, 0x0B, 0x01, 0x78, // data: offset -1, "x"
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.DataOutOfBounds, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate data segment exact fit at memory end" {
    // (module (memory 1) (data (i32.const 65535) "A")) — 末尾 1 バイトにちょうど収まる
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x09, 0x01, 0x00, 0x41, 0xFF, 0xFF, 0x03, 0x0B, 0x01, 0x41, // data: offset 65535, "A"
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    const mem = st.mem(inst.mems[0]);
    try testing.expectEqual(@as(u8, 0x41), mem.data[65535]);
}

test "instantiate data segment positive out of bounds" {
    // (module (memory 1) (data (i32.const 65536) "A")) — メモリ末尾を超える
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01,
        0x0B, 0x09, 0x01, 0x00, 0x41, 0x80, 0x80, 0x04, 0x0B, 0x01, 0x41, // data: offset 65536
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.DataOutOfBounds, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate data segment without memory traps" {
    // (module (data (i32.const 0) "x")) — メモリなし
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x0B, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01,
        0x78,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.NoMemory, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate data non-i32 offset traps" {
    // (module (memory 1) (data (i64.const 0) "x")) — オフセットが i64
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1, min 1
        0x0B, 0x07, 0x01, 0x00, 0x42, 0x00, 0x0B, 0x01, 0x78, // data: offset i64.const 0
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    try testing.expectError(error.DataOffsetTypeMismatch, instantiate(testing.allocator, &st, 0, &d.module, &.{}));
}

test "instantiate import is resolved in order" {
    // (module (import "m" "f" (func)) (func))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x02, 0x07, 0x01, 0x01, 0x6D, 0x01, 0x66, 0x00, 0x00, // import "m" "f" func type 0
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B, // code
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    // インポート解決済み値を 1 つ渡す（ホスト関数アドレス 7 を想定）。
    const imports = [_]Extern{.{ .func = 7 }};
    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &imports);
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 2), inst.funcs.len);
    try testing.expectEqual(@as(FuncAddr, 7), inst.funcs[0]); // インポート
    // 定義関数は 2 番目の index で、wasm コードを指す。
    try testing.expectEqual(store.Code{ .wasm = .{ .module = 0, .func = 0 } }, st.func(inst.funcs[1]).code);
}

test "instantiate export resolves to address" {
    // (module (func) (export "f" (func 0)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00,
        0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00, // export "f" func 0
        0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), inst.exports.len);
    try testing.expectEqualStrings("f", inst.exports[0].name);
    try testing.expectEqual(inst.funcs[0], inst.exports[0].value.func);
}

test "instantiate rejects import count mismatch" {
    // (module (func))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    // インポートが無いモジュールに余分なインポート値を渡す。
    const imports = [_]Extern{.{ .func = 0 }};
    try testing.expectError(error.ImportCountMismatch, instantiate(testing.allocator, &st, 0, &d.module, &imports));
}

test "instantiate rejects import kind mismatch" {
    // (module (import "m" "g" (global i32)))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x02, 0x08, 0x01, 0x01, 0x6D, 0x01, 0x67, 0x03, 0x7F, 0x00, // import global i32 immutable
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    // global を要求しているのに func を渡す。
    const imports = [_]Extern{.{ .func = 0 }};
    try testing.expectError(error.ImportKindMismatch, instantiate(testing.allocator, &st, 0, &d.module, &imports));
}

test "instantiate GC constant expressions in globals" {
    // type 0: (struct (field (mut i32)))
    // type 1: (array (mut i32))
    // global 0: (ref null type 0) (struct.new 0 (i32.const 42))
    // global 1: (ref null type 1) (array.new 1 (i32.const 7) (i32.const 3))
    // global 2: (ref null i31) (ref.i31 (i32.const -1))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x08, 0x02, 0x5F, 0x01, 0x7F, 0x01, 0x5E,
        0x7F, 0x01, 0x06, 0x1C, 0x03, 0x63, 0x00, 0x00,
        0x41, 0x2A, 0xFB, 0x00, 0x00, 0x0B, 0x63, 0x01,
        0x00, 0x41, 0x07, 0x41, 0x03, 0xFB, 0x06, 0x01,
        0x0B, 0x6C, 0x00, 0x41, 0x7F, 0xFB, 0x1C, 0x0B,
    };
    var d = try decodeBytes(&bytes);
    defer d.deinit();

    var st = Store.init(testing.allocator);
    defer st.deinit();

    var inst = try instantiate(testing.allocator, &st, 0, &d.module, &.{});
    defer inst.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), st.structs.items.len);
    try testing.expectEqual(@as(usize, 1), st.arrays.items.len);
    try testing.expectEqual(Value{ .struct_ref = 0 }, st.global(inst.globals[0]).value);
    try testing.expectEqual(Value{ .array_ref = 0 }, st.global(inst.globals[1]).value);
    try testing.expectEqual(Value{ .i31 = 0x7FFFFFFF }, st.global(inst.globals[2]).value);
    try testing.expectEqual(Value{ .i32 = 42 }, st.structs.items[0].fields[0]);
    try testing.expectEqual(@as(usize, 3), st.arrays.items[0].elements.len);
    for (st.arrays.items[0].elements) |elem| {
        try testing.expectEqual(Value{ .i32 = 7 }, elem);
    }
}

const std = @import("std");
const reader = @import("reader.zig");
const module = @import("module.zig");
const value = @import("value.zig");

const Reader = reader.Reader;
const ValType = value.ValType;
const readValType = value.readValType;
const Module = module.Module;
const SubType = module.SubType;
const CompositeType = module.CompositeType;
const FuncType = module.FuncType;
const Limits = module.Limits;
const AddrType = module.AddrType;
const TableType = module.TableType;
const MemType = module.MemType;
const GlobalType = module.GlobalType;
const TagType = module.TagType;
const ImportDesc = module.ImportDesc;
const Import = module.Import;
const ExportDesc = module.ExportDesc;
const Export = module.Export;
const Global = module.Global;
const LocalDecl = module.LocalDecl;
const FunctionBody = module.FunctionBody;
const Elem = module.Elem;
const Data = module.Data;

pub const Error = error{
    InvalidMagic,
    UnsupportedVersion,
    SectionSizeMismatch,
    UnsupportedTypeForm,
    InvalidImportKind,
    InvalidExportKind,
    InvalidMutability,
    InvalidLimitsFlag,
    UnsupportedTableElemType,
    InvalidConstExpr,
    UnsupportedElemKind,
    UnsupportedDataKind,
    DataCountMismatch,
    NameNotUtf8,
    InvalidValueType,
    InvalidTagAttr,
    /// tag セクションの型インデックスが範囲外、または関数型以外を指す。
    InvalidTypeIndex,
} || reader.Error || std.mem.Allocator.Error;

const MAGIC = "\x00asm";
const WASM_VERSION: u32 = 1;

/// wasm バイナリ → Module へのデコーダ。
///
/// すべての Module メモリは `alloc` から確保する。呼び出し側は
/// arena アロケータを渡し、Module を使い終わったら arena ごと解放する想定。
pub const Decoder = struct {
    alloc: std.mem.Allocator,
    reader: Reader,

    types: std.ArrayList(SubType),
    rec_groups: std.ArrayList(module.RecGroup),
    imports: std.ArrayList(Import),
    funcs: std.ArrayList(u32),
    tables: std.ArrayList(TableType),
    mems: std.ArrayList(MemType),
    globals: std.ArrayList(Global),
    exports: std.ArrayList(Export),
    start: ?u32,
    bodies: std.ArrayList(FunctionBody),
    elems: std.ArrayList(Elem),
    data: std.ArrayList(Data),
    data_count: ?u32 = null,
    tags: std.ArrayList(TagType),

    pub fn init(alloc: std.mem.Allocator, bytes: []const u8) Decoder {
        return .{
            .alloc = alloc,
            .reader = Reader.init(bytes),
            .types = .empty,
            .rec_groups = .empty,
            .imports = .empty,
            .funcs = .empty,
            .tables = .empty,
            .mems = .empty,
            .globals = .empty,
            .exports = .empty,
            .start = null,
            .bodies = .empty,
            .elems = .empty,
            .data = .empty,
            .data_count = null,
            .tags = .empty,
        };
    }

    pub fn decode(self: *Decoder) Error!Module {
        const magic = try self.reader.readBytes(4);
        if (!std.mem.eql(u8, magic, MAGIC)) return error.InvalidMagic;

        const version_bytes = try self.reader.readBytes(4);
        const version = std.mem.readInt(u32, version_bytes[0..4], .little);
        if (version != WASM_VERSION) return error.UnsupportedVersion;

        while (!self.reader.eof()) {
            const id = try self.reader.readByte();
            const size = try self.reader.readUleb32();
            const contents = try self.reader.readBytes(size);
            var sr = Reader.init(contents);
            switch (id) {
                0 => {}, // custom section: ignore
                1 => try self.readTypeSection(&sr),
                2 => try self.readImportSection(&sr),
                3 => try self.readFunctionSection(&sr),
                4 => try self.readTableSection(&sr),
                5 => try self.readMemorySection(&sr),
                6 => try self.readGlobalSection(&sr),
                7 => try self.readExportSection(&sr),
                8 => try self.readStartSection(&sr),
                // data count(12) はメモリ初期化命令のため先読みして保持
                9 => try self.readElemSection(&sr),
                10 => try self.readCodeSection(&sr),
                11 => try self.readDataSection(&sr),
                12 => try self.readDataCountSection(&sr),
                13 => try self.readTagSection(&sr),
                else => {},
            }
        }

        if (self.data_count) |dc| {
            if (dc != self.data.items.len) return error.DataCountMismatch;
        }

        return .{
            .types = try self.types.toOwnedSlice(self.alloc),
            .rec_groups = try self.rec_groups.toOwnedSlice(self.alloc),
            .imports = try self.imports.toOwnedSlice(self.alloc),
            .funcs = try self.funcs.toOwnedSlice(self.alloc),
            .tables = try self.tables.toOwnedSlice(self.alloc),
            .mems = try self.mems.toOwnedSlice(self.alloc),
            .globals = try self.globals.toOwnedSlice(self.alloc),
            .exports = try self.exports.toOwnedSlice(self.alloc),
            .start = self.start,
            .bodies = try self.bodies.toOwnedSlice(self.alloc),
            .elems = try self.elems.toOwnedSlice(self.alloc),
            .data = try self.data.toOwnedSlice(self.alloc),
            .data_count = self.data_count,
            .tags = try self.tags.toOwnedSlice(self.alloc),
        };
    }

    // ---- セクション読み取り ----

    fn readTypeSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const start: u32 = @intCast(self.types.items.len);
            if ((try sr.peekByte()) == 0x4E) {
                // 再帰グループ: 0x4E vec(subtype)
                _ = try sr.readByte();
                const n = try sr.readUleb32();
                for (0..n) |_| {
                    try self.types.append(self.alloc, try self.readSubType(sr));
                }
            } else {
                // 単一の subtype（暗黙の 1 要素再帰グループ）
                try self.types.append(self.alloc, try self.readSubType(sr));
            }
            const end: u32 = @intCast(self.types.items.len);
            if (end > start) {
                try self.rec_groups.append(self.alloc, .{ .start = start, .count = end - start });
            }
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    /// subtype を読む。
    /// 0x4F vec(typeidx) comptype = final sub、0x50 ... = 非 final sub、
    /// comptype 直接 = final sub（supertypes なし）。
    fn readSubType(self: *Decoder, sr: *Reader) Error!SubType {
        const form = try sr.peekByte();
        var final = true;
        var supertypes: []const u32 = &.{};
        if (form == 0x4F or form == 0x50) {
            _ = try sr.readByte();
            final = form == 0x4F;
            const n = try readCount(sr);
            const xs = try self.alloc.alloc(u32, n);
            for (xs) |*x| x.* = try sr.readUleb32();
            supertypes = xs;
        }
        const ct = try self.readCompositeType(sr);
        return .{ .final = final, .supertypes = supertypes, .composite = ct };
    }

    /// 複合型を読む（0x60 func / 0x5E array / 0x5F struct）。
    fn readCompositeType(self: *Decoder, sr: *Reader) Error!CompositeType {
        const form = try sr.readByte();
        return switch (form) {
            0x60 => .{ .func = .{
                .params = try self.readValTypeVec(sr),
                .results = try self.readValTypeVec(sr),
            } },
            0x5E => .{ .array = .{ .field = try readFieldType(sr) } },
            0x5F => blk: {
                const n = try readCount(sr);
                const fields = try self.alloc.alloc(module.FieldType, n);
                for (fields) |*f| f.* = try readFieldType(sr);
                break :blk .{ .struct_ = .{ .fields = fields } };
            },
            else => return error.UnsupportedTypeForm,
        };
    }

    fn readImportSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const mod_name = try self.readName(sr);
            const field_name = try self.readName(sr);
            const kind = try sr.readByte();
            const desc: ImportDesc = switch (kind) {
                0x00 => .{ .func = try sr.readUleb32() },
                0x01 => .{ .table = try readTableType(sr) },
                0x02 => .{ .mem = try readMemType(sr) },
                0x03 => .{ .global = try readGlobalType(sr) },
                0x04 => .{ .tag = try sr.readUleb32() },
                else => return error.InvalidImportKind,
            };
            try self.imports.append(self.alloc, .{ .module = mod_name, .name = field_name, .desc = desc });
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readFunctionSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            try self.funcs.append(self.alloc, try sr.readUleb32());
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readTableSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            try self.tables.append(self.alloc, try readTableType(sr));
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readMemorySection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            try self.mems.append(self.alloc, try readMemType(sr));
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readGlobalSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const gtype = try readGlobalType(sr);
            const init_expr = try self.readConstExpr(sr);
            try self.globals.append(self.alloc, .{ .type = gtype, .init = init_expr });
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readExportSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const name = try self.readName(sr);
            const kind = try sr.readByte();
            const desc: ExportDesc = switch (kind) {
                0x00 => .{ .func = try sr.readUleb32() },
                0x01 => .{ .table = try sr.readUleb32() },
                0x02 => .{ .mem = try sr.readUleb32() },
                0x03 => .{ .global = try sr.readUleb32() },
                0x04 => .{ .tag = try sr.readUleb32() },
                else => return error.InvalidExportKind,
            };
            try self.exports.append(self.alloc, .{ .name = name, .desc = desc });
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readStartSection(self: *Decoder, sr: *Reader) Error!void {
        self.start = try sr.readUleb32();
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readElemSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const flags = try sr.readUleb32();
            // flag 0/4/6（アクティブ）に加え、bulk memory の flag 1（passive funcidx）/
            // flag 2（アクティブ table 指定 funcidx）/flag 3（declarative funcidx）に対応。
            switch (flags) {
                0 => {
                    const offset = try self.readConstExpr(sr);
                    const n = try sr.readUleb32();
                    const funcs = try self.alloc.alloc(u32, n);
                    for (funcs) |*f| {
                        f.* = try sr.readUleb32();
                    }
                    try self.elems.append(self.alloc, .{
                        .mode = .active,
                        .table_idx = 0,
                        .offset = offset,
                        .init = .{ .funcs = funcs },
                    });
                },
                1 => {
                    // passive・reftype・funcidx 列（tableidx/offset 即値は無い）。
                    _ = try readRefType(sr);
                    const n = try sr.readUleb32();
                    const funcs = try self.alloc.alloc(u32, n);
                    for (funcs) |*f| {
                        f.* = try sr.readUleb32();
                    }
                    try self.elems.append(self.alloc, .{
                        .mode = .passive,
                        .table_idx = 0,
                        .offset = &.{},
                        .init = .{ .funcs = funcs },
                    });
                },
                2 => {
                    // アクティブ・table 指定・funcidx 列（tableidx + offset 式 + reftype + funcidx 列）。
                    const table_idx = try sr.readUleb32();
                    const offset = try self.readConstExpr(sr);
                    _ = try readRefType(sr);
                    const n = try sr.readUleb32();
                    const funcs = try self.alloc.alloc(u32, n);
                    for (funcs) |*f| {
                        f.* = try sr.readUleb32();
                    }
                    try self.elems.append(self.alloc, .{
                        .mode = .active,
                        .table_idx = table_idx,
                        .offset = offset,
                        .init = .{ .funcs = funcs },
                    });
                },
                3 => {
                    // declarative・reftype・funcidx 列（tableidx/offset 即値は無い）。
                    _ = try readRefType(sr);
                    const n = try sr.readUleb32();
                    const funcs = try self.alloc.alloc(u32, n);
                    for (funcs) |*f| {
                        f.* = try sr.readUleb32();
                    }
                    try self.elems.append(self.alloc, .{
                        .mode = .declarative,
                        .table_idx = 0,
                        .offset = &.{},
                        .init = .{ .funcs = funcs },
                    });
                },
                4 => {
                    // アクティブ・table 0・funcref・式形式（offset 式 + 式ベクトル。tableidx/reftype 即値は無い）。
                    const offset = try self.readConstExpr(sr);
                    const n = try sr.readUleb32();
                    const exprs = try self.alloc.alloc([]const u8, n);
                    for (exprs) |*e| {
                        e.* = try self.readConstExpr(sr);
                    }
                    try self.elems.append(self.alloc, .{
                        .mode = .active,
                        .table_idx = 0,
                        .offset = offset,
                        .init = .{ .exprs = exprs },
                    });
                },
                6 => {
                    // アクティブ・table 指定・reftype・式形式（tableidx + offset 式 + reftype + 式ベクトル）。
                    const table_idx = try sr.readUleb32();
                    const offset = try self.readConstExpr(sr);
                    // reftype は受理可能な値かだけ検証し、Elem には保持しない。
                    // 実際の型整合（reftype とテーブル要素型の一致）は instantiate 時の
                    // テーブル要素型と式結果の照合で担保される（validator 不在の制約）。
                    _ = try readRefType(sr);
                    const n = try sr.readUleb32();
                    const exprs = try self.alloc.alloc([]const u8, n);
                    for (exprs) |*e| {
                        e.* = try self.readConstExpr(sr);
                    }
                    try self.elems.append(self.alloc, .{
                        .mode = .active,
                        .table_idx = table_idx,
                        .offset = offset,
                        .init = .{ .exprs = exprs },
                    });
                },
                else => return error.UnsupportedElemKind,
            }
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readDataSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const flags = try sr.readUleb32();
            switch (flags) {
                0 => {
                    // アクティブ・memory 0（offset 式 + バイト列）。
                    const offset = try self.readConstExpr(sr);
                    const bytes = try self.alloc.dupe(u8, try sr.readByteVec());
                    try self.data.append(self.alloc, .{ .mode = .active, .mem_idx = 0, .offset = offset, .bytes = bytes });
                },
                1 => {
                    // passive（バイト列のみ）。
                    const bytes = try self.alloc.dupe(u8, try sr.readByteVec());
                    try self.data.append(self.alloc, .{ .mode = .passive, .mem_idx = 0, .offset = &.{}, .bytes = bytes });
                },
                2 => {
                    // アクティブ・memory 指定（memidx + offset 式 + バイト列）。
                    const mem_idx = try sr.readUleb32();
                    const offset = try self.readConstExpr(sr);
                    const bytes = try self.alloc.dupe(u8, try sr.readByteVec());
                    try self.data.append(self.alloc, .{ .mode = .active, .mem_idx = mem_idx, .offset = offset, .bytes = bytes });
                },
                else => return error.UnsupportedDataKind,
            }
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    /// data count セクション（id 12）。data セグメント総数を保持する。
    fn readDataCountSection(self: *Decoder, sr: *Reader) Error!void {
        self.data_count = try sr.readUleb32();
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    /// tag セクション（id 13）。各 tag は「属性 0x00 + 型インデックス」で、
    /// 参照先の関数型の params を専用 TagType として保持する（results は空）。
    fn readTagSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const attr = try sr.readByte();
            if (attr != 0x00) return error.InvalidTagAttr;
            const type_idx = try sr.readUleb32();
            if (type_idx >= self.types.items.len) return error.InvalidTypeIndex;
            const params: []const ValType = switch (self.types.items[type_idx].composite) {
                .func => |ft| ft.params,
                else => return error.InvalidTypeIndex,
            };
            try self.tags.append(self.alloc, .{ .params = params });
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    fn readCodeSection(self: *Decoder, sr: *Reader) Error!void {
        const count = try sr.readUleb32();
        for (0..count) |_| {
            const body_size = try sr.readUleb32();
            const body_bytes = try sr.readBytes(body_size);
            var br = Reader.init(body_bytes);
            const locals = try self.readLocals(&br);
            // 残りは命令列（expr）の生バイト列。コピーして所有する。
            const code = try self.alloc.dupe(u8, br.data[br.pos..]);
            try self.bodies.append(self.alloc, .{ .locals = locals, .code = code });
        }
        if (!sr.eof()) return error.SectionSizeMismatch;
    }

    // ---- 共通の構成要素 ----

    fn readValTypeVec(self: *Decoder, sr: *Reader) Error![]const ValType {
        const count = try readCount(sr);
        const slice = try self.alloc.alloc(ValType, count);
        for (slice) |*s| {
            s.* = try readValType(sr);
        }
        return slice;
    }

    fn readName(self: *Decoder, sr: *Reader) Error![]const u8 {
        const bytes = try sr.readByteVec();
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.NameNotUtf8;
        return self.alloc.dupe(u8, bytes);
    }

    fn readLocals(self: *Decoder, br: *Reader) Error![]const LocalDecl {
        const count = try readCount(br);
        const locals = try self.alloc.alloc(LocalDecl, count);
        for (locals) |*l| {
            l.count = try br.readUleb32();
            l.val_type = try readValType(br);
        }
        return locals;
    }

    /// 定数式（初期化式）を読み、生バイト列（末尾 0x0B 含む）をコピーして返す。
    /// 定数式に現れうる命令のみ対応（完全な命令デコードは Interpreter で行う）。
    fn readConstExpr(self: *Decoder, sr: *Reader) Error![]const u8 {
        const start = sr.pos;
        while (true) {
            const op = try sr.readByte();
            switch (op) {
                0x0B => break, // end
                0x41 => _ = try sr.readSleb32(), // i32.const
                0x42 => _ = try sr.readSleb64(), // i64.const
                0x43 => _ = try sr.readBytes(4), // f32.const
                0x44 => _ = try sr.readBytes(8), // f64.const
                0x23 => _ = try sr.readUleb32(), // global.get
                0x6A, 0x6B, 0x6C => {}, // i32.add/sub/mul（extended const）
                0x7C, 0x7D, 0x7E => {}, // i64.add/sub/mul（extended const）
                0xD0 => _ = try value.readHeapType(sr), // ref.null (heaptype)
                0xD2 => _ = try sr.readUleb32(), // ref.func
                0xFB => { // GC const 演算
                    const sub = try sr.readUleb32();
                    switch (sub) {
                        0x00, 0x01 => _ = try sr.readUleb32(), // struct.new / struct.new_default
                        0x06, 0x07 => _ = try sr.readUleb32(), // array.new / array.new_default
                        0x08 => { // array.new_fixed
                            _ = try sr.readUleb32();
                            _ = try sr.readUleb32();
                        },
                        0x1A, 0x1B, 0x1C => {}, // any/extern convert, ref.i31
                        else => return error.InvalidConstExpr,
                    }
                },
                0xFD => { // v128.const（サブオペコード 0x0C + 16 バイト）
                    const sub = try sr.readUleb32();
                    if (sub != 0x0C) return error.InvalidConstExpr;
                    _ = try sr.readBytes(16);
                },
                else => return error.InvalidConstExpr,
            }
        }
        return self.alloc.dupe(u8, sr.data[start..sr.pos]);
    }
};

// アロケータを使わない自由関数群。

fn readLimits(sr: *Reader) Error!Limits {
    const flag = try sr.readByte();
    // 有効なフラグは bit0 (0x01: max あり) と bit2 (0x04: i64) のみ。
    // bit1 (0x02 shared)、bit3 (0x08 custom page size)、その他は対象外。
    if (flag & ~@as(u8, 0x05) != 0) return error.InvalidLimitsFlag;
    // bit2 (0x04) は memory64/table64（i64 インデックス）を表す。
    const addr_type: AddrType = if (flag & 0x04 != 0) .i64 else .i32;
    return .{
        .min = try sr.readUleb64(),
        .max = if (flag & 0x01 != 0) try sr.readUleb64() else null,
        .addr_type = addr_type,
    };
}

fn readTableType(sr: *Reader) Error!TableType {
    const elem_type = try readRefType(sr);
    return .{ .elem_type = elem_type, .limits = try readLimits(sr) };
}

/// reftype（参照型）を読み、参照型でなければ `UnsupportedTableElemType` にする。
/// 要素数宣言を読む。各要素は少なくとも 1 バイトを消費するので、
/// 残りバイト数を超える宣言は事前に拒否して過大な確保を防ぐ。
fn readCount(sr: *Reader) Error!u32 {
    const n = try sr.readUleb32();
    if (n > sr.remaining()) return error.UnexpectedEnd;
    return n;
}

fn readRefType(sr: *Reader) Error!ValType {
    const vt = readValType(sr) catch |e| switch (e) {
        error.InvalidValueType => return error.UnsupportedTableElemType,
        else => return e,
    };
    if (!vt.isRef()) return error.UnsupportedTableElemType;
    return vt;
}

/// フィールド型（storagetype mut）。storagetype は valtype かパック型
/// （0x78 = i8, 0x77 = i16）。
fn readFieldType(sr: *Reader) Error!module.FieldType {
    const storage: module.StorageType = switch (try sr.peekByte()) {
        0x78 => blk: {
            _ = try sr.readByte();
            break :blk .i8;
        },
        0x77 => blk: {
            _ = try sr.readByte();
            break :blk .i16;
        },
        else => .{ .val = try readValType(sr) },
    };
    const mutable = switch (try sr.readByte()) {
        0x00 => false,
        0x01 => true,
        else => return error.InvalidMutability,
    };
    return .{ .storage = storage, .mutable = mutable };
}

fn readMemType(sr: *Reader) Error!MemType {
    return .{ .limits = try readLimits(sr) };
}

fn readGlobalType(sr: *Reader) Error!GlobalType {
    const vt = try readValType(sr);
    const mut = try sr.readByte();
    const mutable = switch (mut) {
        0x00 => false,
        0x01 => true,
        else => return error.InvalidMutability,
    };
    return .{ .val_type = vt, .mutable = mutable };
}

const testing = std.testing;

const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    module: Module,

    fn deinit(self: *Decoded) void {
        self.arena.deinit();
    }
};

fn decodeWith(bytes: []const u8) !Decoded {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    var dec = Decoder.init(arena.allocator(), bytes);
    const m = try dec.decode();
    return .{ .arena = arena, .module = m };
}

test "decode minimal module with empty function" {
    // (module (func))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, // magic
        0x01, 0x00, 0x00, 0x00, // version 1
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: 1 func () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1 func (type 0)
        0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B, // code: 1 body, size 2, 0 locals, end
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.types.len);
    try testing.expect(m.types[0].isFunc());
    try testing.expectEqual(@as(usize, 0), m.types[0].composite.func.params.len);
    try testing.expectEqual(@as(usize, 0), m.types[0].composite.func.results.len);
    try testing.expectEqual(@as(usize, 1), m.rec_groups.len);
    try testing.expectEqual(module.RecGroup{ .start = 0, .count = 1 }, m.rec_groups[0]);
    try testing.expectEqual(@as(usize, 1), m.funcs.len);
    try testing.expectEqual(@as(u32, 0), m.funcs[0]);
    try testing.expectEqual(@as(usize, 1), m.bodies.len);
    try testing.expectEqual(@as(usize, 0), m.bodies[0].locals.len);
    try testing.expectEqualSlices(u8, &.{0x0B}, m.bodies[0].code);
}

test "decode module with memory, global, and export" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function
        0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1 mem, min 1
        0x06, 0x06, 0x01, 0x7F, 0x00, 0x41, 0x00, 0x0B, // global: i32 const 0, immutable
        0x07, 0x05, 0x01, 0x01, 0x67, 0x03, 0x00, // export "g" global 0
        0x0A, 0x04, 0x01, 0x02, 0x00, 0x0B, // code
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;

    try testing.expectEqual(@as(usize, 1), m.mems.len);
    try testing.expectEqual(@as(u64, 1), m.mems[0].limits.min);
    try testing.expectEqual(@as(?u64, null), m.mems[0].limits.max);

    try testing.expectEqual(@as(usize, 1), m.globals.len);
    try testing.expectEqual(ValType.i32, m.globals[0].type.val_type);
    try testing.expectEqual(false, m.globals[0].type.mutable);
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x00, 0x0B }, m.globals[0].init);

    try testing.expectEqual(@as(usize, 1), m.exports.len);
    try testing.expectEqualStrings("g", m.exports[0].name);
    try testing.expectEqual(ExportDesc{ .global = 0 }, m.exports[0].desc);
}

test "decode memory64 and table64 limits" {
    // (memory i64 1) と (table i64 1 funcref)。flag bit2 (0x04) で i64 を示す。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x05, 0x03, 0x01, 0x04, 0x01, // memory: 1 mem, flag 0x04 (i64), min 1
        0x04, 0x04, 0x01, 0x70, 0x04, 0x01, // table: 1 table, funcref, flag 0x04, min 1
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;

    try testing.expectEqual(@as(usize, 1), m.mems.len);
    try testing.expectEqual(module.AddrType.i64, m.mems[0].limits.addr_type);
    try testing.expectEqual(@as(u64, 1), m.mems[0].limits.min);

    try testing.expectEqual(@as(usize, 1), m.tables.len);
    try testing.expectEqual(module.AddrType.i64, m.tables[0].limits.addr_type);
    try testing.expectEqual(ValType.funcref, m.tables[0].elem_type);
}

test "decode memory64 with large min" {
    // (memory i64 0x1_0000_0000) — min が u32 を超える値。u64 LEB で読めることを確認。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x07, 0x01, 0x04, 0x80, 0x80, 0x80, 0x80, 0x10, // memory: flag 0x04, min = 2^32 (u64 LEB 5 バイト)
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    try testing.expectEqual(module.AddrType.i64, d.module.mems[0].limits.addr_type);
    try testing.expectEqual(@as(u64, 1 << 32), d.module.mems[0].limits.min);
}

test "decode rejects shared and custom-page-size limits flags" {
    // flag bit1 (0x02 shared) と bit3 (0x08 custom page size) は対象外。
    const shared = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x02, 0x01, // memory: flag 0x02 (shared), min 1
    };
    try testing.expectError(error.InvalidLimitsFlag, decodeWith(&shared));

    const custom = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x08, 0x01, // memory: flag 0x08 (custom page size), min 1
    };
    try testing.expectError(error.InvalidLimitsFlag, decodeWith(&custom));
}

test "decode type section with struct, array and rec types" {
    // 型セクション 5 エントリ:
    //   type 0: (func () -> i32)
    //   type 1: (struct (field (mut i32)))
    //   type 2: (array (mut i8))
    //   rec { type 3: (struct (field (ref null 3))), type 4: (array (mut i8)) }
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x16, 0x04, 0x60, 0x00, 0x01, 0x7F, 0x5F,
        0x01, 0x7F, 0x01, 0x5E, 0x78, 0x01, 0x4E, 0x02,
        0x5F, 0x01, 0x63, 0x03, 0x00, 0x5E, 0x78, 0x01,
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;

    try testing.expectEqual(@as(usize, 5), m.types.len);
    try testing.expectEqual(@as(usize, 4), m.rec_groups.len);
    try testing.expectEqual(module.RecGroup{ .start = 0, .count = 1 }, m.rec_groups[0]);
    try testing.expectEqual(module.RecGroup{ .start = 1, .count = 1 }, m.rec_groups[1]);
    try testing.expectEqual(module.RecGroup{ .start = 2, .count = 1 }, m.rec_groups[2]);
    try testing.expectEqual(module.RecGroup{ .start = 3, .count = 2 }, m.rec_groups[3]);

    try testing.expect(m.types[0].isFunc());
    try testing.expectEqual(@as(usize, 1), m.types[0].composite.func.results.len);
    try testing.expect((@as(ValType, .i32)).eql(m.types[0].composite.func.results[0]));

    try testing.expect(std.meta.activeTag(m.types[1].composite) == .struct_);
    try testing.expectEqual(@as(usize, 1), m.types[1].composite.struct_.fields.len);
    const f1 = m.types[1].composite.struct_.fields[0];
    try testing.expect(f1.mutable);
    try testing.expect(std.meta.activeTag(f1.storage) == .val);
    try testing.expect((@as(ValType, .i32)).eql(f1.storage.val));

    try testing.expect(std.meta.activeTag(m.types[2].composite) == .array);
    const a2 = m.types[2].composite.array.field;
    try testing.expect(a2.mutable);
    try testing.expect(std.meta.activeTag(a2.storage) == .i8);

    try testing.expect(std.meta.activeTag(m.types[3].composite) == .struct_);
    const f3 = m.types[3].composite.struct_.fields[0];
    try testing.expect(!f3.mutable);
    const expected_ref = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 3 } } };
    try testing.expect(expected_ref.eql(f3.storage.val));

    try testing.expect(std.meta.activeTag(m.types[4].composite) == .array);
    try testing.expect(std.meta.activeTag(m.types[4].composite.array.field.storage) == .i8);
}

test "decode subtype final flag and supertypes" {
    // type 0: 通常の func、type 1: sub (type 0) func（非 final）。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0A, 0x02, 0x60, 0x00, 0x00, 0x50, 0x01,
        0x00, 0x60, 0x00, 0x00,
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;

    try testing.expectEqual(@as(usize, 2), m.types.len);
    try testing.expect(m.types[0].final);
    try testing.expectEqual(@as(usize, 0), m.types[0].supertypes.len);
    try testing.expect(!m.types[1].final);
    try testing.expectEqualSlices(u32, &.{0}, m.types[1].supertypes);
    try testing.expect(m.types[1].isFunc());
}

test "decode final subtype with supertypes and struct i16 field" {
    // type 0: (func)、type 1: sub final (type 0) (struct (field i16))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0B, 0x02, 0x60, 0x00, 0x00, 0x4F, 0x01,
        0x00, 0x5F, 0x01, 0x77, 0x00,
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;

    try testing.expectEqual(@as(usize, 2), m.types.len);
    try testing.expect(m.types[1].final);
    try testing.expectEqualSlices(u32, &.{0}, m.types[1].supertypes);
    try testing.expect(std.meta.activeTag(m.types[1].composite) == .struct_);
    const f = m.types[1].composite.struct_.fields[0];
    try testing.expect(!f.mutable);
    try testing.expect(std.meta.activeTag(f.storage) == .i16);
}

test "decode typed reference table and global" {
    // (type 0 (func)) (type 1 (struct))
    // (table 2 (ref null 1)) (global (ref null 1) (ref.null 1))
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x02, 0x60, 0x00, 0x00, 0x5F, 0x00, // type section
        0x04, 0x05, 0x01, 0x63, 0x01, 0x00, 0x02, // table: (ref null type 1), min 2
        0x06, 0x07, 0x01, 0x63, 0x01, 0x00, 0xD0, 0x01, 0x0B, // global: (ref null type 1), init ref.null type 1
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;

    const expected = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    try testing.expectEqual(@as(usize, 1), m.tables.len);
    try testing.expect(expected.eql(m.tables[0].elem_type));
    try testing.expectEqual(@as(usize, 1), m.globals.len);
    try testing.expect(expected.eql(m.globals[0].type.val_type));
    try testing.expectEqualSlices(u8, &.{ 0xD0, 0x01, 0x0B }, m.globals[0].init);
}

test "decode rejects unsupported composite type form" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x03, 0x01, 0x5D, 0x00,
    };
    try testing.expectError(error.UnsupportedTypeForm, decodeWith(&bytes));
}

test "decode v128.const global init" {
    // global セクションのみ: v128 グローバル（init = v128.const 0x00..0x0F）。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x06, 0x16, 0x01, 0x7B, 0x00, // global: count=1, v128, immutable
        0xFD, 0x0C, // v128.const
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, // 16 バイトの生ビット
        0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
        0x0B, // end
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;

    try testing.expectEqual(@as(usize, 1), m.globals.len);
    try testing.expectEqual(ValType.v128, m.globals[0].type.val_type);
    const expected = [_]u8{ 0xFD, 0x0C, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x0B };
    try testing.expectEqualSlices(u8, &expected, m.globals[0].init);
}

test "decode rejects non-const v128 in global init" {
    // グローバル init に v128.add（0xFD 0xEE）は許可されない。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x06, 0x06, 0x01, 0x7B, 0x00, 0xFD, 0xEE, 0x0B,
    };
    try testing.expectError(error.InvalidConstExpr, decodeWith(&bytes));
}

test "decode rejects invalid magic" {
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6E, 0x01, 0x00, 0x00, 0x00 };
    try testing.expectError(error.InvalidMagic, decodeWith(&bytes));
}

test "decode rejects unsupported version" {
    const bytes = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x02, 0x00, 0x00, 0x00 };
    try testing.expectError(error.UnsupportedVersion, decodeWith(&bytes));
}

test "decode elem section (active, flag 0)" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01, 0x00, // elem: 1, flag 0, i32.const 0, [0]
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.elems.len);
    try testing.expectEqual(@as(u32, 0), m.elems[0].table_idx);
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x00, 0x0B }, m.elems[0].offset);
    try testing.expect(m.elems[0].init == .funcs);
    try testing.expectEqual(@as(usize, 1), m.elems[0].init.funcs.len);
    try testing.expectEqual(@as(u32, 0), m.elems[0].init.funcs[0]);
}

test "decode elem section (active, flag 4, expr form)" {
    // (module (func) (table 1 funcref) (elem (i32.const 0) funcref (ref.func 0)))
    // flag 4 は tableidx/reftype 即値を含まない（table 0・funcref が暗黙）。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1 funcref min 1
        0x09, 0x09, 0x01, 0x04, 0x41, 0x00, 0x0B, 0x01, 0xD2, 0x00, 0x0B, // elem: flag 4, offset, [ref.func 0]
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.elems.len);
    try testing.expectEqual(@as(u32, 0), m.elems[0].table_idx);
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x00, 0x0B }, m.elems[0].offset);
    try testing.expect(m.elems[0].init == .exprs);
    try testing.expectEqual(@as(usize, 1), m.elems[0].init.exprs.len);
    try testing.expectEqualSlices(u8, &.{ 0xD2, 0x00, 0x0B }, m.elems[0].init.exprs[0]);
}

test "decode elem section (active, flag 6, expr form with table and reftype)" {
    // (module (func) (table 1 funcref) (elem (table 0) (i32.const 0) funcref (ref.func 0)))
    // flag 6 は tableidx と reftype 即値を明示する。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type: () -> ()
        0x03, 0x02, 0x01, 0x00, // function: 1
        0x04, 0x04, 0x01, 0x70, 0x00, 0x01, // table: 1 funcref min 1
        0x09, 0x0B, 0x01, 0x06, 0x00, 0x41, 0x00, 0x0B, 0x70, 0x01, 0xD2, 0x00, 0x0B, // elem: flag 6, table 0, offset, funcref, [ref.func 0]
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.elems.len);
    try testing.expectEqual(@as(u32, 0), m.elems[0].table_idx);
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x00, 0x0B }, m.elems[0].offset);
    try testing.expect(m.elems[0].init == .exprs);
    try testing.expectEqual(@as(usize, 1), m.elems[0].init.exprs.len);
    try testing.expectEqualSlices(u8, &.{ 0xD2, 0x00, 0x0B }, m.elems[0].init.exprs[0]);
}

test "decode rejects unsupported elem kind" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x09, 0x04, 0x01, 0x05, 0x00, 0x00, // elem: 1, flag 5（passive 式形式。本スコープ外）
    };
    try testing.expectError(error.UnsupportedElemKind, decodeWith(&bytes));
}

test "decode data section (active, flag 0)" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0B, 0x0B, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x05, 0x68, 0x65, 0x6C, 0x6C, 0x6F, // data: "hello"
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.data.len);
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x00, 0x0B }, m.data[0].offset);
    try testing.expectEqualSlices(u8, "hello", m.data[0].bytes);
}

test "decode rejects unsupported data kind" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0B, 0x02, 0x01, 0x03, // data: 1, flag 3（未定義）
    };
    try testing.expectError(error.UnsupportedDataKind, decodeWith(&bytes));
}

test "decode elem section (passive funcidx, flag 1)" {
    // (elem funcref (ref.func 0)) 相当。flag 1 は reftype + funcidx 列（tableidx/offset 即値なし）。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x09, 0x05, 0x01, 0x01, 0x70, 0x01, 0x00, // elem: 1, flag 1, reftype 0x70, [0]
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.elems.len);
    try testing.expectEqual(module.SegMode.passive, m.elems[0].mode);
    try testing.expect(m.elems[0].init == .funcs);
    try testing.expectEqual(@as(usize, 1), m.elems[0].init.funcs.len);
    try testing.expectEqual(@as(u32, 0), m.elems[0].init.funcs[0]);
}

test "decode elem section (active table funcidx, flag 2)" {
    // (elem (table 0) (i32.const 0) funcref 0) 相当。flag 2 は tableidx + offset + reftype + funcidx 列。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x09, 0x09, 0x01, 0x02, 0x00, 0x41, 0x00, 0x0B, 0x70, 0x01, 0x00, // elem: flag 2, table 0, offset, reftype, [0]
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.elems.len);
    try testing.expectEqual(module.SegMode.active, m.elems[0].mode);
    try testing.expectEqual(@as(u32, 0), m.elems[0].table_idx);
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x00, 0x0B }, m.elems[0].offset);
    try testing.expect(m.elems[0].init == .funcs);
    try testing.expectEqual(@as(u32, 0), m.elems[0].init.funcs[0]);
}

test "decode elem section (declarative funcidx, flag 3)" {
    // (elem declare funcref 0) 相当。flag 3 は reftype + funcidx 列（tableidx/offset 即値なし）。
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x09, 0x05, 0x01, 0x03, 0x70, 0x01, 0x00, // elem: 1, flag 3, reftype 0x70, [0]
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.elems.len);
    try testing.expectEqual(module.SegMode.declarative, m.elems[0].mode);
    try testing.expect(m.elems[0].init == .funcs);
    try testing.expectEqual(@as(u32, 0), m.elems[0].init.funcs[0]);
}

test "decode data section (passive, flag 1)" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0B, 0x08, 0x01, 0x01, 0x05, 0x68, 0x65, 0x6C, 0x6C, 0x6F, // data: 1, flag 1, "hello"
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.data.len);
    try testing.expectEqual(module.SegMode.passive, m.data[0].mode);
    try testing.expectEqualSlices(u8, "hello", m.data[0].bytes);
}

test "decode data section (active memidx, flag 2)" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0B, 0x0C, 0x01, 0x02, 0x00, 0x41, 0x00, 0x0B, 0x05, 0x68, 0x65, 0x6C, 0x6C, 0x6F, // data: flag 2, mem 0, offset, "hello"
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.data.len);
    try testing.expectEqual(module.SegMode.active, m.data[0].mode);
    try testing.expectEqual(@as(u32, 0), m.data[0].mem_idx);
    try testing.expectEqualSlices(u8, &.{ 0x41, 0x00, 0x0B }, m.data[0].offset);
    try testing.expectEqualSlices(u8, "hello", m.data[0].bytes);
}

test "decode data count section (id 12)" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0C, 0x01, 0x01, // data count: 1
        0x0B, 0x03, 0x01, 0x01, 0x00, // data: 1 passive, empty（カウント一致）
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    try testing.expectEqual(@as(?u32, 1), d.module.data_count);
}

test "decode data count mismatch" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0C, 0x01, 0x02, // data count: 2（data セグメントは 0）
    };
    try testing.expectError(error.DataCountMismatch, decodeWith(&bytes));
}

test "decode tag section (id 13)" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00, // type: 1 func (i32) -> ()
        0x0D, 0x03, 0x01, 0x00, 0x00, // tag: 1 tag (attr 0, type 0)
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.tags.len);
    try testing.expectEqual(@as(usize, 1), m.tags[0].params.len);
    try testing.expectEqual(ValType.i32, m.tags[0].params[0]);
}

test "decode tag import and export (kind 0x04)" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00, // type: 1 func (i32) -> ()
        0x02, 0x07, 0x01, 0x01, 0x6D, 0x01, 0x74, 0x04, 0x00, // import "m"."t" tag type 0
        0x07, 0x05, 0x01, 0x01, 0x74, 0x04, 0x00, // export "t" tag 0
    };
    var d = try decodeWith(&bytes);
    defer d.deinit();
    const m = d.module;
    try testing.expectEqual(@as(usize, 1), m.imports.len);
    try testing.expectEqualStrings("m", m.imports[0].module);
    try testing.expectEqualStrings("t", m.imports[0].name);
    try testing.expectEqual(ImportDesc{ .tag = 0 }, m.imports[0].desc);
    try testing.expectEqual(@as(usize, 1), m.exports.len);
    try testing.expectEqualStrings("t", m.exports[0].name);
    try testing.expectEqual(ExportDesc{ .tag = 0 }, m.exports[0].desc);
}

test "decode rejects invalid tag attribute" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0D, 0x03, 0x01, 0x01, 0x00, // tag: 1 tag, attr 0x01（不正）, type 0
    };
    try testing.expectError(error.InvalidTagAttr, decodeWith(&bytes));
}

test "decode rejects tag type index out of range" {
    const bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x0D, 0x03, 0x01, 0x00, 0x00, // tag: 1 tag (attr 0, type 0)だが型セクションなし
    };
    try testing.expectError(error.InvalidTypeIndex, decodeWith(&bytes));
}

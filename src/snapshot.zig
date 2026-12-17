const std = @import("std");
const store = @import("store.zig");
const module = @import("module.zig");
const value = @import("value.zig");
const instance = @import("instance.zig");
const wasi = @import("wasi.zig");

const Store = store.Store;
const ValType = value.ValType;
const HeapType = value.HeapType;
const Value = value.Value;
const ValueTag = value.ValueTag;
const Module = module.Module;
const Instance = instance.Instance;

/// このエンジンバージョンを表す semver 文字列。snapshot ヘッダに埋め込む。
/// `build.zig.zon` の `.version` と手動で同期する（現段階では注入しない）。
pub const engine_version: []const u8 = "0.0.0";

/// snapshot の識別マジック（4 バイト）。
pub const magic: []const u8 = "wsmp";

/// フォーマット版。payload は固定レイアウトなので、互換性はこの version に
/// 全責任を持たせる。不一致は reject（migration は将来）。
///
/// 履歴:
///   - v1: 初期版（MVP のみ）。
///   - v2: reference types 対応（ValType / Value / Table に funcref/externref、
///         Elem に式形式、TableType に要素型を追加）。
///   - v5: memory64/table64 対応（Limits に addr_type を追加）。
///   - v6: typed references 対応（ValType に nullable + HeapType を追加。
///         型セクションを SubType / CompositeType / 再帰グループ対応にする）。
///         payload 配置が非互換なため、旧バージョンの snapshot は
///         `error.UnsupportedVersion` で明示的に拒否する（互換リーダは持たない）。
pub const format_version: u32 = 6;

/// ヘッダの TLV セクション種別。
const SECTION_ENGINE_VERSION: u8 = 1;

/// Code union のタグ（`wasm` が先、`host` が後）。
const CODE_WASM: u8 = 0;
const CODE_HOST: u8 = 1;

/// ImportDesc / ExportDesc / Extern の union タグ。宣言順と一致させる
/// （roundtrip テストが不一致を検出する）。
const IMPORT_FUNC: u8 = 0;
const IMPORT_TABLE: u8 = 1;
const IMPORT_MEM: u8 = 2;
const IMPORT_GLOBAL: u8 = 3;

const EXPORT_FUNC: u8 = 0;
const EXPORT_TABLE: u8 = 1;
const EXPORT_MEM: u8 = 2;
const EXPORT_GLOBAL: u8 = 3;

const EXTERN_FUNC: u8 = 0;
const EXTERN_MEM: u8 = 1;
const EXTERN_GLOBAL: u8 = 2;
const EXTERN_TABLE: u8 = 3;

/// デシリアライズのエラー。入力は「信用できないバイト列」として扱い、
/// 不正があれば error を返す（panic しない）。
pub const DeserializeError = error{
    OutOfMemory,
    InvalidMagic,
    UnsupportedVersion,
    Truncated,
    InvalidValType,
    InvalidCodeTag,
    InvalidBool,
    InvalidAddrType,
    InvalidImportTag,
    InvalidExportTag,
    InvalidExternTag,
    /// Module.funcs の型インデックスが types の範囲外。
    InvalidTypeIndex,
    /// Module.bodies と funcs の個数が一致しない。
    InvalidBodiesCount,
    /// Instance のマッピング配列長が Module の宣言と矛盾する。
    InvalidMappingLength,
    /// エクスポート値・start が指す Store アドレスが範囲外。
    InvalidAddress,
    /// FuncInst.code.wasm.module が loaded の範囲外。
    InvalidModuleIndex,
    /// FuncInst.code.wasm.func が Module.funcs の範囲外。
    InvalidFunctionIndex,
    /// FuncInst.code.host が host 関数レジストリの範囲外。
    InvalidHostIndex,
    TrailingData,
};

/// 直列化のエラー。`Allocator.Error` に加え、直列化できない値を含む Store を
/// snapshot しようとした場合のエラーを持つ。
pub const SerializeError = error{
    /// externref はプロセス内のホスト不透明ポインタであり、snapshot に
    /// 直列化できない（externref のグローバル値やテーブル要素）。
    ExternRefNotSerializable,
} || std.mem.Allocator.Error;

/// `Store` を snapshot バイト列へ直列化する。返り値は呼び出し側が解放する。
pub fn serializeStore(alloc: std.mem.Allocator, s: *const Store) SerializeError![]u8 {
    const header = try buildHeader(alloc);
    defer alloc.free(header);

    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(alloc);
    var pw = Writer{ .alloc = alloc, .list = &payload };
    try writeStoreBody(&pw, s);

    return assembleSnapshot(alloc, header, payload.items);
}

/// snapshot バイト列から `Store` を復元する。返り値は `Store.deinit` で解放する。
pub fn deserializeStore(alloc: std.mem.Allocator, bytes: []const u8) DeserializeError!Store {
    const parsed = try parseSnapshot(bytes);
    var pr = Reader{ .bytes = parsed.payload };

    var s = Store.init(alloc);
    errdefer s.deinit();
    try readStoreBody(alloc, &pr, &s);
    if (pr.remaining() != 0) return error.TrailingData;

    return s;
}

/// ヘッダ（TLV セクション列）を組み立てる。返り値は呼び出し側が解放する。
fn buildHeader(alloc: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    var header = std.ArrayList(u8).empty;
    errdefer header.deinit(alloc);
    var hw = Writer{ .alloc = alloc, .list = &header };
    try writeSection(&hw, SECTION_ENGINE_VERSION, engine_version);
    return header.toOwnedSlice(alloc);
}

/// マジック + フォーマット版 + ヘッダ + payload を一つのバイト列に組み立てる。
fn assembleSnapshot(alloc: std.mem.Allocator, header: []const u8, payload: []const u8) std.mem.Allocator.Error![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var w = Writer{ .alloc = alloc, .list = &out };

    try w.bytes(magic);
    try w.int(u32, format_version);
    try w.int(u32, @intCast(header.len));
    try w.bytes(header);
    try w.int(u64, @intCast(payload.len));
    try w.bytes(payload);

    return out.toOwnedSlice(alloc);
}

const Parsed = struct {
    header: []const u8,
    payload: []const u8,
};

/// マジック・フォーマット版・ヘッダ・payload を検証して切り分ける。
fn parseSnapshot(bytes: []const u8) DeserializeError!Parsed {
    var r = Reader{ .bytes = bytes };

    const m = try r.take(magic.len);
    if (!std.mem.eql(u8, m, magic)) return error.InvalidMagic;

    const version = try r.int(u32);
    if (version != format_version) return error.UnsupportedVersion;

    const header_size = try r.int(u32);
    const header = try r.take(@intCast(header_size));
    try skipSections(header);

    const payload_len = try r.int(u64);
    const payload_len_usize = std.math.cast(usize, payload_len) orelse return error.Truncated;
    const payload = try r.take(payload_len_usize);
    if (r.remaining() != 0) return error.TrailingData;

    return .{ .header = header, .payload = payload };
}

// ---- 書き込み補助 ---------------------------------------------------------

const Writer = struct {
    alloc: std.mem.Allocator,
    list: *std.ArrayList(u8),

    fn byte(self: *Writer, b: u8) std.mem.Allocator.Error!void {
        try self.list.append(self.alloc, b);
    }

    fn int(self: *Writer, comptime T: type, v: T) std.mem.Allocator.Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try self.list.appendSlice(self.alloc, &buf);
    }

    fn bytes(self: *Writer, b: []const u8) std.mem.Allocator.Error!void {
        try self.list.appendSlice(self.alloc, b);
    }
};

fn writeSection(w: *Writer, stype: u8, data: []const u8) std.mem.Allocator.Error!void {
    try w.byte(stype);
    try w.int(u32, @intCast(data.len));
    try w.bytes(data);
}

fn writeStoreBody(w: *Writer, s: *const Store) SerializeError!void {
    try w.int(u32, @intCast(s.funcs.items.len));
    for (s.funcs.items) |f| try writeFunc(w, f);

    try w.int(u32, @intCast(s.mems.items.len));
    for (s.mems.items) |m| try writeMem(w, m);

    try w.int(u32, @intCast(s.globals.items.len));
    for (s.globals.items) |g| try writeGlobal(w, g);

    try w.int(u32, @intCast(s.tables.items.len));
    for (s.tables.items) |t| try writeTable(w, t);

    try w.int(u32, @intCast(s.datas.items.len));
    for (s.datas.items) |d| try writeData(w, d);

    try w.int(u32, @intCast(s.elems.items.len));
    for (s.elems.items) |e| try writeElem(w, e);
}

fn writeFunc(w: *Writer, f: store.FuncInst) std.mem.Allocator.Error!void {
    try writeFuncType(w, f.type);
    switch (f.code) {
        .wasm => |c| {
            try w.byte(CODE_WASM);
            try w.int(u32, c.module);
            try w.int(u32, c.func);
        },
        .host => |h| {
            try w.byte(CODE_HOST);
            try w.int(u32, h);
        },
    }
}

fn writeFuncType(w: *Writer, ft: module.FuncType) std.mem.Allocator.Error!void {
    try w.int(u32, @intCast(ft.params.len));
    for (ft.params) |p| try writeValType(w, p);
    try w.int(u32, @intCast(ft.results.len));
    for (ft.results) |r| try writeValType(w, r);
}

/// Value / ValType snapshot 符号化のタグ。
/// 0..6 は従来の ValType enum 順（ValueTag の順と一致）。
/// 7 は `(ref null? heap)`。
const VT_I32: u8 = 0;
const VT_I64: u8 = 1;
const VT_F32: u8 = 2;
const VT_F64: u8 = 3;
const VT_FUNCREF: u8 = 4;
const VT_EXTERNREF: u8 = 5;
const VT_V128: u8 = 6;
const VT_REF: u8 = 7;

/// ヒープ型符号化: 0..11 = 抽象ヒープ型（exn, array, struct, i31, eq, any,
/// extern, func, none, noextern, nofunc, noexn）、12 = u32 の type_idx。
const HT_TYPE_IDX: u8 = 12;

fn heapTypeCode(ht: HeapType) ?u8 {
    return switch (ht) {
        .exn => 0,
        .array => 1,
        .struct_ => 2,
        .i31 => 3,
        .eq => 4,
        .any => 5,
        .extern_ => 6,
        .func => 7,
        .none => 8,
        .noextern => 9,
        .nofunc => 10,
        .noexn => 11,
        .type_idx => null,
    };
}

fn heapTypeFromCode(code: u8) DeserializeError!HeapType {
    return switch (code) {
        0 => .exn,
        1 => .array,
        2 => .struct_,
        3 => .i31,
        4 => .eq,
        5 => .any,
        6 => .extern_,
        7 => .func,
        8 => .none,
        9 => .noextern,
        10 => .nofunc,
        11 => .noexn,
        else => error.InvalidValType,
    };
}

fn writeValType(w: *Writer, t: ValType) std.mem.Allocator.Error!void {
    switch (t) {
        .i32 => try w.byte(VT_I32),
        .i64 => try w.byte(VT_I64),
        .f32 => try w.byte(VT_F32),
        .f64 => try w.byte(VT_F64),
        .v128 => try w.byte(VT_V128),
        .ref => |r| {
            // funcref / externref は短縮形で書く。
            if (r.nullable and std.meta.activeTag(r.heap_type) == .func) {
                try w.byte(VT_FUNCREF);
                return;
            }
            if (r.nullable and std.meta.activeTag(r.heap_type) == .extern_) {
                try w.byte(VT_EXTERNREF);
                return;
            }
            try w.byte(VT_REF);
            try w.byte(@intFromBool(r.nullable));
            if (heapTypeCode(r.heap_type)) |code| {
                try w.byte(code);
            } else {
                try w.byte(HT_TYPE_IDX);
                try w.int(u32, r.heap_type.type_idx);
            }
        },
    }
}

fn writeFieldType(w: *Writer, f: module.FieldType) std.mem.Allocator.Error!void {
    switch (f.storage) {
        .i8 => try w.byte(0),
        .i16 => try w.byte(1),
        .val => |vt| {
            try w.byte(2);
            try writeValType(w, vt);
        },
    }
    try w.byte(@intFromBool(f.mutable));
}

fn writeSubType(w: *Writer, st: module.SubType) std.mem.Allocator.Error!void {
    try w.byte(@intFromBool(st.final));
    try writeU32Slice(w, st.supertypes);
    switch (st.composite) {
        .func => |ft| {
            try w.byte(0);
            try writeFuncType(w, ft);
        },
        .struct_ => |s| {
            try w.byte(1);
            try w.int(u32, @intCast(s.fields.len));
            for (s.fields) |f| try writeFieldType(w, f);
        },
        .array => |arr| {
            try w.byte(2);
            try writeFieldType(w, arr.field);
        },
    }
}

fn writeLimits(w: *Writer, l: module.Limits) std.mem.Allocator.Error!void {
    try w.byte(@intFromEnum(l.addr_type));
    try w.int(u64, l.min);
    if (l.max) |mx| {
        try w.byte(1);
        try w.int(u64, mx);
    } else {
        try w.byte(0);
    }
}

fn writeMem(w: *Writer, m: store.MemInst) std.mem.Allocator.Error!void {
    try writeLimits(w, m.type.limits);
    try w.int(u32, @intCast(m.data.len));
    try w.bytes(m.data);
}

fn writeGlobal(w: *Writer, g: store.GlobalInst) SerializeError!void {
    try writeValue(w, g.value);
    try w.byte(@intFromBool(g.mutable));
}

fn writeValue(w: *Writer, v: Value) SerializeError!void {
    // タグは ValueTag の enum 順（i32=0, i64=1, f32=2, f64=3, funcref=4, externref=5, v128=6）。
    // 浮動小数は @bitCast で生ビットを保存（NaN ペイロード・±0 を壊さない）。
    // funcref は null フラグ + 関数アドレス。externref はポインタであり直列化不可。
    try w.byte(@intFromEnum(std.meta.activeTag(v)));
    switch (v) {
        .i32 => |x| try w.int(i32, x),
        .i64 => |x| try w.int(i64, x),
        .f32 => |x| try w.int(u32, @bitCast(x)),
        .f64 => |x| try w.int(u64, @bitCast(x)),
        .funcref => |a| {
            if (a) |addr| {
                try w.byte(1);
                try w.int(u32, addr);
            } else {
                try w.byte(0);
            }
        },
        .externref => return error.ExternRefNotSerializable,
        .v128 => |x| try w.bytes(&x),
    }
}

fn writeTable(w: *Writer, t: store.TableInst) SerializeError!void {
    try writeValType(w, t.type.elem_type);
    try writeLimits(w, t.type.limits);
    try w.int(u32, @intCast(t.len()));
    switch (t.elements) {
        .funcs => |es| {
            for (es) |e| {
                if (e) |addr| {
                    try w.byte(1);
                    try w.int(u32, addr);
                } else {
                    try w.byte(0);
                }
            }
        },
        .externs => return error.ExternRefNotSerializable,
    }
}

fn writeData(w: *Writer, d: store.DataInst) std.mem.Allocator.Error!void {
    try w.byte(@intFromBool(d.dropped));
    try writeBlob(w, d.bytes);
}

fn writeElem(w: *Writer, e: store.ElemInst) std.mem.Allocator.Error!void {
    try w.byte(@intFromBool(e.dropped));
    try writeU32Slice(w, e.funcs);
}

// ---- 読み取り補助 ---------------------------------------------------------

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn remaining(self: *const Reader) usize {
        return self.bytes.len - self.pos;
    }

    fn byte(self: *Reader) DeserializeError!u8 {
        if (self.pos >= self.bytes.len) return error.Truncated;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }

    fn int(self: *Reader, comptime T: type) DeserializeError!T {
        if (self.pos + @sizeOf(T) > self.bytes.len) return error.Truncated;
        const v = std.mem.readInt(T, self.bytes[self.pos..][0..@sizeOf(T)], .little);
        self.pos += @sizeOf(T);
        return v;
    }

    fn take(self: *Reader, n: usize) DeserializeError![]const u8 {
        if (n > self.remaining()) return error.Truncated;
        const s = self.bytes[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    /// リスト要素数（u32）を読む。巨大な count による過剰割り当て（増幅）を
    /// 防ぐため、残りバイト数を超える要素数は拒否する（各要素は 1 バイト以上）。
    fn count(self: *Reader) DeserializeError!usize {
        const n: usize = @intCast(try self.int(u32));
        if (n > self.remaining()) return error.Truncated;
        return n;
    }

    /// バイト長（u64）を読む。
    fn takeLen(self: *Reader) DeserializeError!usize {
        const v = try self.int(u64);
        return std.math.cast(usize, v) orelse return error.Truncated;
    }

    fn boolean(self: *Reader) DeserializeError!bool {
        return switch (try self.byte()) {
            0 => false,
            1 => true,
            else => error.InvalidBool,
        };
    }
};

fn decodeAddrType(b: u8) DeserializeError!module.AddrType {
    return switch (b) {
        @intFromEnum(module.AddrType.i32) => .i32,
        @intFromEnum(module.AddrType.i64) => .i64,
        else => error.InvalidAddrType,
    };
}

fn readValType(r: *Reader) DeserializeError!ValType {
    return switch (try r.byte()) {
        VT_I32 => .i32,
        VT_I64 => .i64,
        VT_F32 => .f32,
        VT_F64 => .f64,
        VT_FUNCREF => ValType.funcref,
        VT_EXTERNREF => ValType.externref,
        VT_V128 => .v128,
        VT_REF => .{ .ref = .{
            .nullable = try r.boolean(),
            .heap_type = try readHeapType(r),
        } },
        else => error.InvalidValType,
    };
}

fn readHeapType(r: *Reader) DeserializeError!HeapType {
    return switch (try r.byte()) {
        HT_TYPE_IDX => .{ .type_idx = try r.int(u32) },
        else => |code| heapTypeFromCode(code),
    };
}

fn decodeSegMode(b: u8) DeserializeError!module.SegMode {
    return switch (b) {
        @intFromEnum(module.SegMode.active) => .active,
        @intFromEnum(module.SegMode.passive) => .passive,
        @intFromEnum(module.SegMode.declarative) => .declarative,
        else => error.InvalidValType,
    };
}

fn skipSections(header: []const u8) DeserializeError!void {
    var hr = Reader{ .bytes = header };
    while (hr.remaining() > 0) {
        _ = try hr.byte(); // セクション種別（未知はスキップ＝前方互換）
        const len = try hr.int(u32);
        _ = try hr.take(@intCast(len));
    }
}

fn readStoreBody(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const funcs_len = try r.int(u32);
    var i: u32 = 0;
    while (i < funcs_len) : (i += 1) {
        // 関数型は Store 所有の type_arena へ直接読む（入力バッファを借用しない）。
        const f = try readFunc(s.type_arena.allocator(), r);
        try s.funcs.append(alloc, .{ .type = f.type, .code = f.code });
    }

    const mems_len = try r.int(u32);
    i = 0;
    while (i < mems_len) : (i += 1) {
        try readMem(alloc, r, s);
    }

    const globals_len = try r.int(u32);
    i = 0;
    while (i < globals_len) : (i += 1) {
        const g = try readGlobal(r);
        try s.globals.append(alloc, g);
    }

    const tables_len = try r.int(u32);
    i = 0;
    while (i < tables_len) : (i += 1) {
        try readTable(alloc, r, s);
    }

    const datas_len = try r.int(u32);
    i = 0;
    while (i < datas_len) : (i += 1) {
        try readData(alloc, r, s);
    }

    const elems_len = try r.int(u32);
    i = 0;
    while (i < elems_len) : (i += 1) {
        try readElem(alloc, r, s);
    }
}

fn readFunc(a: std.mem.Allocator, r: *Reader) DeserializeError!store.FuncInst {
    const ft = try readFuncType(a, r);
    const tag = try r.byte();
    const code = switch (tag) {
        CODE_WASM => store.Code{ .wasm = .{ .module = try r.int(u32), .func = try r.int(u32) } },
        CODE_HOST => store.Code{ .host = try r.int(u32) },
        else => return error.InvalidCodeTag,
    };
    return .{ .type = ft, .code = code };
}

fn readFuncType(a: std.mem.Allocator, r: *Reader) DeserializeError!module.FuncType {
    const params_len = try r.count();
    const params = try a.alloc(ValType, params_len);
    errdefer a.free(params);
    for (params) |*p| p.* = try readValType(r);
    const results_len = try r.count();
    const results = try a.alloc(ValType, results_len);
    errdefer a.free(results);
    for (results) |*p| p.* = try readValType(r);
    return .{ .params = params, .results = results };
}

fn readLimits(r: *Reader) DeserializeError!module.Limits {
    const addr_type = try decodeAddrType(try r.byte());
    const min = try r.int(u64);
    const max = if (try r.boolean()) try r.int(u64) else null;
    return .{ .min = min, .max = max, .addr_type = addr_type };
}

fn readMem(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const limits = try readLimits(r);
    const data_len = try r.int(u32);
    const data = try alloc.dupe(u8, try r.take(@intCast(data_len)));
    errdefer alloc.free(data);
    try s.mems.append(alloc, .{ .type = .{ .limits = limits }, .data = data });
}

fn readGlobal(r: *Reader) DeserializeError!store.GlobalInst {
    return .{ .value = try readValue(r), .mutable = try r.boolean() };
}

fn readValue(r: *Reader) DeserializeError!Value {
    const tag = try r.byte();
    return switch (tag) {
        @intFromEnum(ValueTag.i32) => Value{ .i32 = try r.int(i32) },
        @intFromEnum(ValueTag.i64) => Value{ .i64 = try r.int(i64) },
        @intFromEnum(ValueTag.f32) => Value{ .f32 = @bitCast(try r.int(u32)) },
        @intFromEnum(ValueTag.f64) => Value{ .f64 = @bitCast(try r.int(u64)) },
        @intFromEnum(ValueTag.funcref) => Value{ .funcref = if (try r.boolean()) try r.int(u32) else null },
        // externref は直列化されない（writeValue が error を返す）ため、
        // snapshot 中に externref が現れたら不正入力とみなす。
        @intFromEnum(ValueTag.externref) => error.InvalidValType,
        @intFromEnum(ValueTag.v128) => blk: {
            const bytes = try r.take(16);
            var v: [16]u8 = undefined;
            @memcpy(&v, bytes);
            break :blk Value{ .v128 = v };
        },
        else => error.InvalidValType,
    };
}

fn readTable(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const elem_type = try readValType(r);
    const limits = try readLimits(r);
    const len = try r.count();
    const is_extern_table = switch (elem_type) {
        .ref => |rt| std.meta.activeTag(rt.heap_type) == .extern_ or std.meta.activeTag(rt.heap_type) == .noextern,
        else => true,
    };
    if (!is_extern_table) {
        const elements = try alloc.alloc(?store.FuncAddr, len);
        errdefer alloc.free(elements);
        for (elements) |*e| {
            e.* = if (try r.boolean()) try r.int(u32) else null;
        }
        try s.tables.append(alloc, .{
            .type = .{ .elem_type = elem_type, .limits = limits },
            .elements = .{ .funcs = elements },
        });
    } else {
        // externref テーブルは直列化されない（writeTable が error を返す）。
        return error.InvalidValType;
    }
}

fn readData(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const dropped = try r.boolean();
    const bytes = try readBlob(alloc, r);
    errdefer alloc.free(bytes);
    try s.datas.append(alloc, .{ .bytes = bytes, .dropped = dropped });
}

fn readElem(alloc: std.mem.Allocator, r: *Reader, s: *Store) DeserializeError!void {
    const dropped = try r.boolean();
    const funcs = try readU32Slice(alloc, r);
    errdefer alloc.free(funcs);
    try s.elems.append(alloc, .{ .funcs = funcs, .dropped = dropped });
}

// ---- Module / Instance / WasiCtx の直列化 ---------------------------------

/// 長さ付きバイト列（文字列・生バイト列の両方に使う）。
fn writeBlob(w: *Writer, b: []const u8) std.mem.Allocator.Error!void {
    try w.int(u32, @intCast(b.len));
    try w.bytes(b);
}

/// u32 の列（count + 要素列）。
fn writeU32Slice(w: *Writer, s: []const u32) std.mem.Allocator.Error!void {
    try w.int(u32, @intCast(s.len));
    for (s) |x| try w.int(u32, x);
}

fn writeGlobalType(w: *Writer, g: module.GlobalType) std.mem.Allocator.Error!void {
    try writeValType(w, g.val_type);
    try w.byte(@intFromBool(g.mutable));
}

fn writeImportDesc(w: *Writer, d: module.ImportDesc) std.mem.Allocator.Error!void {
    switch (d) {
        .func => |t| {
            try w.byte(IMPORT_FUNC);
            try w.int(u32, t);
        },
        .table => |tt| {
            try w.byte(IMPORT_TABLE);
            try writeValType(w, tt.elem_type);
            try writeLimits(w, tt.limits);
        },
        .mem => |mt| {
            try w.byte(IMPORT_MEM);
            try writeLimits(w, mt.limits);
        },
        .global => |gt| {
            try w.byte(IMPORT_GLOBAL);
            try writeGlobalType(w, gt);
        },
    }
}

fn writeExportDesc(w: *Writer, d: module.ExportDesc) std.mem.Allocator.Error!void {
    switch (d) {
        .func => |i| {
            try w.byte(EXPORT_FUNC);
            try w.int(u32, i);
        },
        .table => |i| {
            try w.byte(EXPORT_TABLE);
            try w.int(u32, i);
        },
        .mem => |i| {
            try w.byte(EXPORT_MEM);
            try w.int(u32, i);
        },
        .global => |i| {
            try w.byte(EXPORT_GLOBAL);
            try w.int(u32, i);
        },
    }
}

fn writeExtern(w: *Writer, e: instance.Extern) std.mem.Allocator.Error!void {
    switch (e) {
        .func => |a| {
            try w.byte(EXTERN_FUNC);
            try w.int(u32, a);
        },
        .mem => |a| {
            try w.byte(EXTERN_MEM);
            try w.int(u32, a);
        },
        .global => |a| {
            try w.byte(EXTERN_GLOBAL);
            try w.int(u32, a);
        },
        .table => |a| {
            try w.byte(EXTERN_TABLE);
            try w.int(u32, a);
        },
    }
}

fn writeModuleBody(w: *Writer, m: *const Module) std.mem.Allocator.Error!void {
    try w.int(u32, @intCast(m.types.len));
    for (m.types) |t| try writeSubType(w, t);

    try w.int(u32, @intCast(m.rec_groups.len));
    for (m.rec_groups) |g| {
        try w.int(u32, g.start);
        try w.int(u32, g.count);
    }

    try w.int(u32, @intCast(m.imports.len));
    for (m.imports) |im| {
        try writeBlob(w, im.module);
        try writeBlob(w, im.name);
        try writeImportDesc(w, im.desc);
    }

    try writeU32Slice(w, m.funcs);

    try w.int(u32, @intCast(m.tables.len));
    for (m.tables) |t| {
        try writeValType(w, t.elem_type);
        try writeLimits(w, t.limits);
    }

    try w.int(u32, @intCast(m.mems.len));
    for (m.mems) |mt| try writeLimits(w, mt.limits);

    try w.int(u32, @intCast(m.globals.len));
    for (m.globals) |g| {
        try writeGlobalType(w, g.type);
        try writeBlob(w, g.init);
    }

    try w.int(u32, @intCast(m.exports.len));
    for (m.exports) |e| {
        try writeBlob(w, e.name);
        try writeExportDesc(w, e.desc);
    }

    if (m.start) |s| {
        try w.byte(1);
        try w.int(u32, s);
    } else {
        try w.byte(0);
    }

    try w.int(u32, @intCast(m.bodies.len));
    for (m.bodies) |bd| {
        try w.int(u32, @intCast(bd.locals.len));
        for (bd.locals) |ld| {
            try w.int(u32, ld.count);
            try writeValType(w, ld.val_type);
        }
        try writeBlob(w, bd.code);
    }

    try w.int(u32, @intCast(m.elems.len));
    for (m.elems) |e| {
        try w.byte(@intFromEnum(e.mode));
        try w.int(u32, e.table_idx);
        try writeBlob(w, e.offset);
        switch (e.init) {
            .funcs => |fs| {
                try w.byte(0);
                try writeU32Slice(w, fs);
            },
            .exprs => |es| {
                try w.byte(1);
                try w.int(u32, @intCast(es.len));
                for (es) |expr| try writeBlob(w, expr);
            },
        }
    }

    try w.int(u32, @intCast(m.data.len));
    for (m.data) |d| {
        try w.byte(@intFromEnum(d.mode));
        try w.int(u32, d.mem_idx);
        try writeBlob(w, d.offset);
        try writeBlob(w, d.bytes);
    }

    if (m.data_count) |dc| {
        try w.byte(1);
        try w.int(u32, dc);
    } else {
        try w.byte(0);
    }
}

/// Instance の解決済みマッピング・exports・start を書く。
/// エクスポートの name は Module.exports から復元できるため、値のみ書く。
fn writeInstanceBody(w: *Writer, inst: *const Instance) std.mem.Allocator.Error!void {
    try writeU32Slice(w, inst.funcs);
    try writeU32Slice(w, inst.mems);
    try writeU32Slice(w, inst.globals);
    try writeU32Slice(w, inst.tables);
    try writeU32Slice(w, inst.data);
    try writeU32Slice(w, inst.elems);

    try w.int(u32, @intCast(inst.exports.len));
    for (inst.exports) |e| try writeExtern(w, e.value);

    if (inst.start) |s| {
        try w.byte(1);
        try w.int(u32, s);
    } else {
        try w.byte(0);
    }
}

fn writeWasiBody(w: *Writer, ctx: *const wasi.WasiCtx) std.mem.Allocator.Error!void {
    try w.int(u32, @intCast(ctx.args.len));
    for (ctx.args) |a| try writeBlob(w, a);

    try w.int(u32, @intCast(ctx.environ.len));
    for (ctx.environ) |e| try writeBlob(w, e);

    try writeBlob(w, ctx.stdout.items);
    try writeBlob(w, ctx.stderr.items);

    if (ctx.exit_code) |c| {
        try w.byte(1);
        try w.int(u32, c);
    } else {
        try w.byte(0);
    }

    for (ctx.prng.s) |x| try w.int(u64, x);
}

// ---- Module / Instance / WasiCtx の復元 ----------------------------------

/// 長さ付きバイト列を読み、`a` が所有するスライスへ複製する。
fn readBlob(a: std.mem.Allocator, r: *Reader) DeserializeError![]u8 {
    return a.dupe(u8, try r.take(try r.count()));
}

/// u32 の列（count + 要素列）を `a` が所有するスライスとして読む。
fn readU32Slice(a: std.mem.Allocator, r: *Reader) DeserializeError![]u32 {
    const n = try r.count();
    const s = try a.alloc(u32, n);
    errdefer a.free(s);
    for (s) |*x| x.* = try r.int(u32);
    return s;
}

/// 文字列の列（count + 各文字列）を `a` が所有する形で読む。
fn readStrSlice(a: std.mem.Allocator, r: *Reader) DeserializeError![]const []const u8 {
    const n = try r.count();
    const arr = try a.alloc([]const u8, n);
    errdefer a.free(arr);
    for (arr) |*s| s.* = try readBlob(a, r);
    return arr;
}

/// SubType を `a` が所有するスライスとして読む（借用せず複製する）。
fn readSubTypeOwned(a: std.mem.Allocator, r: *Reader) DeserializeError!module.SubType {
    const final = try r.boolean();
    const supertypes = try readU32Slice(a, r);
    const composite: module.CompositeType = switch (try r.byte()) {
        0 => .{ .func = try readFuncType(a, r) },
        1 => blk: {
            const n = try r.count();
            const fields = try a.alloc(module.FieldType, n);
            for (fields) |*f| f.* = try readFieldType(r);
            break :blk .{ .struct_ = .{ .fields = fields } };
        },
        2 => .{ .array = .{ .field = try readFieldType(r) } },
        else => return error.InvalidValType,
    };
    return .{ .final = final, .supertypes = supertypes, .composite = composite };
}

fn readFieldType(r: *Reader) DeserializeError!module.FieldType {
    const storage: module.StorageType = switch (try r.byte()) {
        0 => .i8,
        1 => .i16,
        2 => .{ .val = try readValType(r) },
        else => return error.InvalidValType,
    };
    return .{ .storage = storage, .mutable = try r.boolean() };
}

fn readGlobalType(r: *Reader) DeserializeError!module.GlobalType {
    return .{ .val_type = try readValType(r), .mutable = try r.boolean() };
}

fn readImportDesc(r: *Reader) DeserializeError!module.ImportDesc {
    return switch (try r.byte()) {
        IMPORT_FUNC => .{ .func = try r.int(u32) },
        IMPORT_TABLE => .{ .table = .{
            .elem_type = try readValType(r),
            .limits = try readLimits(r),
        } },
        IMPORT_MEM => .{ .mem = .{ .limits = try readLimits(r) } },
        IMPORT_GLOBAL => .{ .global = try readGlobalType(r) },
        else => error.InvalidImportTag,
    };
}

fn readExportDesc(r: *Reader) DeserializeError!module.ExportDesc {
    return switch (try r.byte()) {
        EXPORT_FUNC => .{ .func = try r.int(u32) },
        EXPORT_TABLE => .{ .table = try r.int(u32) },
        EXPORT_MEM => .{ .mem = try r.int(u32) },
        EXPORT_GLOBAL => .{ .global = try r.int(u32) },
        else => error.InvalidExportTag,
    };
}

fn readExtern(r: *Reader) DeserializeError!instance.Extern {
    return switch (try r.byte()) {
        EXTERN_FUNC => .{ .func = try r.int(u32) },
        EXTERN_MEM => .{ .mem = try r.int(u32) },
        EXTERN_GLOBAL => .{ .global = try r.int(u32) },
        EXTERN_TABLE => .{ .table = try r.int(u32) },
        else => error.InvalidExternTag,
    };
}

/// Module の全スライスを `a`（アリーナ）が所有する形で読む。
fn readModuleBody(a: std.mem.Allocator, r: *Reader) DeserializeError!Module {
    const types = try a.alloc(module.SubType, try r.count());
    for (types) |*t| t.* = try readSubTypeOwned(a, r);

    const rec_group_count = try r.count();
    const rec_groups = try a.alloc(module.RecGroup, rec_group_count);
    for (rec_groups) |*g| {
        g.* = .{ .start = try r.int(u32), .count = try r.int(u32) };
    }

    const imports = try a.alloc(module.Import, try r.count());
    for (imports) |*im| {
        im.module = try readBlob(a, r);
        im.name = try readBlob(a, r);
        im.desc = try readImportDesc(r);
    }

    const funcs = try readU32Slice(a, r);

    const tables = try a.alloc(module.TableType, try r.count());
    for (tables) |*t| {
        t.elem_type = try readValType(r);
        t.limits = try readLimits(r);
    }

    const mems = try a.alloc(module.MemType, try r.count());
    for (mems) |*m| m.limits = try readLimits(r);

    const globals = try a.alloc(module.Global, try r.count());
    for (globals) |*g| {
        g.type = try readGlobalType(r);
        g.init = try readBlob(a, r);
    }

    const exports = try a.alloc(module.Export, try r.count());
    for (exports) |*e| {
        e.name = try readBlob(a, r);
        e.desc = try readExportDesc(r);
    }

    const start = if (try r.boolean()) try r.int(u32) else null;

    const bodies = try a.alloc(module.FunctionBody, try r.count());
    for (bodies) |*bd| {
        const locals = try a.alloc(module.LocalDecl, try r.count());
        for (locals) |*ld| {
            ld.count = try r.int(u32);
            ld.val_type = try readValType(r);
        }
        bd.locals = locals;
        bd.code = try readBlob(a, r);
    }

    const elems = try a.alloc(module.Elem, try r.count());
    for (elems) |*e| {
        e.mode = try decodeSegMode(try r.byte());
        e.table_idx = try r.int(u32);
        e.offset = try readBlob(a, r);
        e.init = switch (try r.byte()) {
            0 => .{ .funcs = try readU32Slice(a, r) },
            1 => blk: {
                const n = try r.count();
                const exprs = try a.alloc([]const u8, n);
                for (exprs) |*expr| expr.* = try readBlob(a, r);
                break :blk .{ .exprs = exprs };
            },
            else => return error.InvalidValType,
        };
    }

    const data = try a.alloc(module.Data, try r.count());
    for (data) |*d| {
        d.mode = try decodeSegMode(try r.byte());
        d.mem_idx = try r.int(u32);
        d.offset = try readBlob(a, r);
        d.bytes = try readBlob(a, r);
    }

    const data_count = if (try r.boolean()) try r.int(u32) else null;

    return .{
        .types = types,
        .rec_groups = rec_groups,
        .imports = imports,
        .funcs = funcs,
        .tables = tables,
        .mems = mems,
        .globals = globals,
        .exports = exports,
        .start = start,
        .bodies = bodies,
        .elems = elems,
        .data = data,
        .data_count = data_count,
    };
}

/// Instance を `alloc` 所有のマッピング配列として読む。
/// エクスポート名は `m.exports` から借用する（instantiate と同じ所有関係）。
fn readInstanceBody(alloc: std.mem.Allocator, r: *Reader, m: *const Module) DeserializeError!Instance {
    const funcs = try readU32Slice(alloc, r);
    errdefer alloc.free(funcs);
    const mems = try readU32Slice(alloc, r);
    errdefer alloc.free(mems);
    const globals = try readU32Slice(alloc, r);
    errdefer alloc.free(globals);
    const tables = try readU32Slice(alloc, r);
    errdefer alloc.free(tables);
    const data = try readU32Slice(alloc, r);
    errdefer alloc.free(data);
    const elems = try readU32Slice(alloc, r);
    errdefer alloc.free(elems);

    const exports = try alloc.alloc(instance.ExportInst, try r.count());
    errdefer alloc.free(exports);
    if (exports.len != m.exports.len) return error.InvalidMappingLength;
    for (exports, m.exports) |*e, me| {
        e.* = .{ .name = me.name, .value = try readExtern(r) };
    }

    const start = if (try r.boolean()) try r.int(u32) else null;

    return .{
        .funcs = funcs,
        .mems = mems,
        .globals = globals,
        .tables = tables,
        .data = data,
        .elems = elems,
        .exports = exports,
        .start = start,
    };
}

/// WasiCtx の復元に必要な状態。args/environ は `resume_arena` が所有し、
/// stdout/stderr は `alloc` が所有する。
const WasiData = struct {
    args: []const []const u8,
    environ: []const []const u8,
    stdout: []u8,
    stderr: []u8,
    exit_code: ?u32,
    prng_s: [4]u64,
};

fn readWasiBody(alloc: std.mem.Allocator, resume_arena: *std.heap.ArenaAllocator, r: *Reader) DeserializeError!WasiData {
    const a = resume_arena.allocator();
    const args = try readStrSlice(a, r);
    const environ = try readStrSlice(a, r);

    const stdout = try readBlob(alloc, r);
    errdefer alloc.free(stdout);
    const stderr = try readBlob(alloc, r);
    errdefer alloc.free(stderr);

    const exit_code = if (try r.boolean()) try r.int(u32) else null;

    var prng_s: [4]u64 = undefined;
    for (&prng_s) |*x| x.* = try r.int(u64);

    return .{
        .args = args,
        .environ = environ,
        .stdout = stdout,
        .stderr = stderr,
        .exit_code = exit_code,
        .prng_s = prng_s,
    };
}

/// 1 モジュール分（module + instance）を読み、所有権ごと返す。
fn readLoaded(alloc: std.mem.Allocator, r: *Reader) DeserializeError!Loaded {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();

    const module_len = try r.takeLen();
    var mr = Reader{ .bytes = try r.take(module_len) };
    const m = try readModuleBody(arena.allocator(), &mr);
    if (mr.remaining() != 0) return error.TrailingData;

    const instance_len = try r.takeLen();
    var ir = Reader{ .bytes = try r.take(instance_len) };
    var inst = try readInstanceBody(alloc, &ir, &m);
    errdefer inst.deinit(alloc);
    if (ir.remaining() != 0) return error.TrailingData;

    return .{ .arena = arena, .module = m, .instance = inst };
}

// ---- Engine レベルの snapshot / resume -----------------------------------

/// 読み込み済みモジュール 1 つ分（デコード結果と解決済みインスタンス）。
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    module: Module,
    instance: Instance,
};

/// `deserializeEngine` の復元結果。全メモリを所有し、`deinit` で解放する。
/// Engine へムーブする際は `deinit` を呼ばないこと（所有権が移る）。
pub const EngineSnapshot = struct {
    alloc: std.mem.Allocator,
    store: Store,
    loaded: std.ArrayList(Loaded),
    /// args/environ を所有するアリーナ。
    resume_arena: std.heap.ArenaAllocator,
    args: []const []const u8,
    environ: []const []const u8,
    stdout: []u8,
    stderr: []u8,
    exit_code: ?u32,
    prng_s: [4]u64,

    pub fn deinit(self: *EngineSnapshot) void {
        for (self.loaded.items) |*l| {
            l.instance.deinit(self.alloc);
            l.arena.deinit();
        }
        self.loaded.deinit(self.alloc);
        self.store.deinit();
        self.resume_arena.deinit();
        self.alloc.free(self.stdout);
        self.alloc.free(self.stderr);
    }
};

/// Engine 全体の状態（Store + loaded 列 + WasiCtx）を snapshot バイト列へ
/// 直列化する。返り値は呼び出し側が解放する。
pub fn serializeEngine(
    alloc: std.mem.Allocator,
    s: *const Store,
    loaded: []const Loaded,
    ctx: *const wasi.WasiCtx,
) SerializeError![]u8 {
    const header = try buildHeader(alloc);
    defer alloc.free(header);

    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(alloc);
    var pw = Writer{ .alloc = alloc, .list = &payload };

    // Store（長さ付き）。
    var store_body = std.ArrayList(u8).empty;
    defer store_body.deinit(alloc);
    var sw = Writer{ .alloc = alloc, .list = &store_body };
    try writeStoreBody(&sw, s);
    try pw.int(u64, @intCast(store_body.items.len));
    try pw.bytes(store_body.items);

    // loaded（各モジュールは module + instance の長さ付き）。
    try pw.int(u32, @intCast(loaded.len));
    for (loaded) |l| {
        var mb = std.ArrayList(u8).empty;
        defer mb.deinit(alloc);
        var mw = Writer{ .alloc = alloc, .list = &mb };
        try writeModuleBody(&mw, &l.module);
        try pw.int(u64, @intCast(mb.items.len));
        try pw.bytes(mb.items);

        var ib = std.ArrayList(u8).empty;
        defer ib.deinit(alloc);
        var iw = Writer{ .alloc = alloc, .list = &ib };
        try writeInstanceBody(&iw, &l.instance);
        try pw.int(u64, @intCast(ib.items.len));
        try pw.bytes(ib.items);
    }

    // WasiCtx（長さ付き）。
    var wb = std.ArrayList(u8).empty;
    defer wb.deinit(alloc);
    var ww = Writer{ .alloc = alloc, .list = &wb };
    try writeWasiBody(&ww, ctx);
    try pw.int(u64, @intCast(wb.items.len));
    try pw.bytes(wb.items);

    return assembleSnapshot(alloc, header, payload.items);
}

/// snapshot バイト列から Engine 全体の状態を復元する。
/// 返り値は `EngineSnapshot.deinit`（または Engine へのムーブ）で解放する。
pub fn deserializeEngine(alloc: std.mem.Allocator, bytes: []const u8) DeserializeError!EngineSnapshot {
    const parsed = try parseSnapshot(bytes);
    var r = Reader{ .bytes = parsed.payload };

    // Store。
    const store_len = try r.takeLen();
    var sr = Reader{ .bytes = try r.take(store_len) };
    var st = Store.init(alloc);
    errdefer st.deinit();
    try readStoreBody(alloc, &sr, &st);
    if (sr.remaining() != 0) return error.TrailingData;

    // loaded 列。
    const loaded_count = try r.count();
    var loaded = std.ArrayList(Loaded).empty;
    errdefer {
        for (loaded.items) |*l| {
            l.instance.deinit(alloc);
            l.arena.deinit();
        }
        loaded.deinit(alloc);
    }
    var i: usize = 0;
    while (i < loaded_count) : (i += 1) {
        try loaded.append(alloc, try readLoaded(alloc, &r));
    }

    // WasiCtx。
    var resume_arena = std.heap.ArenaAllocator.init(alloc);
    errdefer resume_arena.deinit();
    const wasi_len = try r.takeLen();
    var wr = Reader{ .bytes = try r.take(wasi_len) };
    const wd = try readWasiBody(alloc, &resume_arena, &wr);
    errdefer alloc.free(wd.stdout);
    errdefer alloc.free(wd.stderr);
    if (wr.remaining() != 0) return error.TrailingData;

    if (r.remaining() != 0) return error.TrailingData;

    // 相互参照の整合（入力は信用できない）。
    try validateEngine(&st, loaded.items);

    return .{
        .alloc = alloc,
        .store = st,
        .loaded = loaded,
        .resume_arena = resume_arena,
        .args = wd.args,
        .environ = wd.environ,
        .stdout = wd.stdout,
        .stderr = wd.stderr,
        .exit_code = wd.exit_code,
        .prng_s = wd.prng_s,
    };
}

/// 復元後の相互参照を検証する（違反は error、panic しない）。
fn validateEngine(s: *const Store, loaded: []const Loaded) DeserializeError!void {
    for (loaded) |*l| {
        const m = &l.module;
        const inst = &l.instance;

        // bodies と funcs は同数。
        if (m.bodies.len != m.funcs.len) return error.InvalidBodiesCount;

        // 各定義関数の型インデックスが types の範囲内で、関数型を指す。
        for (m.funcs) |ti| {
            if (ti >= m.types.len) return error.InvalidTypeIndex;
            if (!m.types[ti].isFunc()) return error.InvalidTypeIndex;
        }

        // 再帰グループの範囲が types に収まる。
        for (m.rec_groups) |g| {
            if (g.start > m.types.len) return error.InvalidTypeIndex;
            if (g.count > m.types.len - g.start) return error.InvalidTypeIndex;
        }

        // マッピング配列長は「インポート数 + 定義数」と一致する。
        var imported_funcs: usize = 0;
        var imported_mems: usize = 0;
        var imported_globals: usize = 0;
        var imported_tables: usize = 0;
        for (m.imports) |imp| {
            switch (imp.desc) {
                .func => imported_funcs += 1,
                .mem => imported_mems += 1,
                .global => imported_globals += 1,
                .table => imported_tables += 1,
            }
        }
        if (inst.funcs.len != imported_funcs + m.funcs.len) return error.InvalidMappingLength;
        if (inst.mems.len != imported_mems + m.mems.len) return error.InvalidMappingLength;
        if (inst.globals.len != imported_globals + m.globals.len) return error.InvalidMappingLength;
        if (inst.tables.len != imported_tables + m.tables.len) return error.InvalidMappingLength;
        if (inst.data.len != m.data.len) return error.InvalidMappingLength;
        if (inst.elems.len != m.elems.len) return error.InvalidMappingLength;
        if (m.data_count) |dc| {
            if (dc != m.data.len) return error.InvalidMappingLength;
        }

        // マッピング配列の各値（Store アドレス）が範囲内。
        for (inst.funcs) |a| if (a >= s.funcs.items.len) return error.InvalidAddress;
        for (inst.mems) |a| if (a >= s.mems.items.len) return error.InvalidAddress;
        for (inst.globals) |a| if (a >= s.globals.items.len) return error.InvalidAddress;
        for (inst.tables) |a| if (a >= s.tables.items.len) return error.InvalidAddress;
        for (inst.data) |a| if (a >= s.datas.items.len) return error.InvalidAddress;
        for (inst.elems) |a| if (a >= s.elems.items.len) return error.InvalidAddress;

        // 要素セグメントの funcidx がモジュールの関数インデックス空間内。
        for (inst.elems) |a| {
            for (s.elems.items[a].funcs) |fidx| {
                if (fidx >= inst.funcs.len) return error.InvalidAddress;
            }
        }

        // エクスポート値が指す Store アドレスが範囲内。
        for (inst.exports) |e| try validateExtern(s, e.value);

        // start が指す関数アドレスが範囲内。
        if (inst.start) |addr| {
            if (addr >= s.funcs.items.len) return error.InvalidAddress;
        }
    }

    // 各関数のコード参照（wasm: module/func、host: レジストリ添字）。
    for (s.funcs.items) |f| {
        switch (f.code) {
            .wasm => |c| {
                if (c.module >= loaded.len) return error.InvalidModuleIndex;
                if (c.func >= loaded[c.module].module.funcs.len) return error.InvalidFunctionIndex;
            },
            .host => |h| {
                if (h >= std.meta.fields(wasi.Fn).len) return error.InvalidHostIndex;
            },
        }
    }

    // テーブル要素の関数アドレスが範囲内（externref テーブルは直列化対象外）。
    for (s.tables.items) |t| {
        switch (t.elements) {
            .funcs => |es| for (es) |maybe_addr| {
                if (maybe_addr) |a| if (a >= s.funcs.items.len) return error.InvalidAddress;
            },
            .externs => {},
        }
    }

    // グローバルの funcref 値の関数アドレスが範囲内（externref はポインタであり直列化対象外）。
    for (s.globals.items) |g| {
        switch (g.value) {
            .funcref => |maybe_addr| if (maybe_addr) |a| {
                if (a >= s.funcs.items.len) return error.InvalidAddress;
            },
            else => {},
        }
    }

    // メモリの不変条件（data.len はページ境界、min <= pages <= max）。
    for (s.mems.items) |m| {
        const bytes: u64 = @intCast(m.data.len);
        if (bytes % store.PAGE_SIZE != 0) return error.InvalidAddress;
        const pages = bytes / store.PAGE_SIZE;
        if (pages < m.type.limits.min) return error.InvalidAddress;
        if (m.type.limits.max) |max| {
            if (m.type.limits.min > max) return error.InvalidAddress;
            if (pages > max) return error.InvalidAddress;
        }
    }
}

fn validateExtern(s: *const Store, e: instance.Extern) DeserializeError!void {
    switch (e) {
        .func => |a| if (a >= s.funcs.items.len) return error.InvalidAddress,
        .mem => |a| if (a >= s.mems.items.len) return error.InvalidAddress,
        .global => |a| if (a >= s.globals.items.len) return error.InvalidAddress,
        .table => |a| if (a >= s.tables.items.len) return error.InvalidAddress,
    }
}

// ---- テスト ---------------------------------------------------------------

const testing = std.testing;

test "roundtrip store preserves all fields" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const ft0 = module.FuncType{ .params = &.{ .i32, .i64 }, .results = &.{.f32} };
    const ft1 = module.FuncType{ .params = &.{}, .results = &.{.i32} };
    _ = try s.allocateFunc(.{ .type = ft0, .code = .{ .wasm = .{ .module = 0, .func = 2 } } });
    _ = try s.allocateFunc(.{ .type = ft1, .code = .{ .host = 7 } });

    const m = try s.allocateMem(.{ .limits = .{ .min = 1, .max = 2 } });
    s.mem(m).data[0] = 0xAA;
    s.mem(m).data[1] = 0xBB;

    _ = try s.allocateGlobal(.{ .value = .{ .i32 = 42 }, .mutable = true });
    _ = try s.allocateGlobal(.{ .value = .{ .f64 = 1.5 }, .mutable = false });
    _ = try s.allocateGlobal(.{ .value = .{ .i64 = -1 }, .mutable = true });

    const t = try s.allocateTable(.{ .elem_type = .funcref, .limits = .{ .min = 2, .max = null } });
    s.table(t).elements.funcs[1] = 0;

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);

    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expectEqual(s.funcs.items.len, d.funcs.items.len);
    try testing.expect(s.funcs.items[0].type.eql(d.funcs.items[0].type));
    try testing.expect(s.funcs.items[1].type.eql(d.funcs.items[1].type));
    try testing.expectEqual(s.funcs.items[0].code, d.funcs.items[0].code);
    try testing.expectEqual(s.funcs.items[1].code, d.funcs.items[1].code);

    try testing.expectEqual(s.mems.items.len, d.mems.items.len);
    try testing.expectEqual(s.mems.items[0].type, d.mems.items[0].type);
    try testing.expectEqualSlices(u8, s.mems.items[0].data, d.mems.items[0].data);

    try testing.expectEqual(s.globals.items.len, d.globals.items.len);
    for (s.globals.items, d.globals.items) |sg, dg| {
        try testing.expect(sg.value.eql(dg.value));
        try testing.expectEqual(sg.mutable, dg.mutable);
    }

    try testing.expectEqual(s.tables.items.len, d.tables.items.len);
    try testing.expectEqual(s.tables.items[0].type, d.tables.items[0].type);
    try testing.expectEqualSlices(?store.FuncAddr, s.tables.items[0].elements.funcs, d.tables.items[0].elements.funcs);
}

test "roundtrip preserves memory64/table64 addr_type" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const m = try s.allocateMem(.{ .limits = .{ .min = 1, .max = 2, .addr_type = .i64 } });
    s.mem(m).data[0] = 0xAA;

    const t = try s.allocateTable(.{ .elem_type = .funcref, .limits = .{ .min = 2, .max = null, .addr_type = .i64 } });
    s.table(t).elements.funcs[1] = 0;

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);

    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expectEqual(s.mems.items.len, d.mems.items.len);
    try testing.expectEqual(module.AddrType.i64, d.mems.items[0].type.limits.addr_type);
    try testing.expectEqualSlices(u8, s.mems.items[0].data, d.mems.items[0].data);

    try testing.expectEqual(s.tables.items.len, d.tables.items.len);
    try testing.expectEqual(module.AddrType.i64, d.tables.items[0].type.limits.addr_type);
}

test "roundtrip preserves float bits (NaN payload and -0)" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const nan_f32 = std.math.nan(f32);
    const neg_zero_f64 = -0.0;
    _ = try s.allocateGlobal(.{ .value = .{ .f32 = nan_f32 }, .mutable = false });
    _ = try s.allocateGlobal(.{ .value = .{ .f64 = neg_zero_f64 }, .mutable = false });

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);

    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    // Value.eql は NaN != NaN（かつ +0 == -0）なので使えない。生ビットで比較する。
    const s_f32: u32 = @bitCast(s.globals.items[0].value.f32);
    const d_f32: u32 = @bitCast(d.globals.items[0].value.f32);
    try testing.expectEqual(s_f32, d_f32);

    const s_f64: u64 = @bitCast(s.globals.items[1].value.f64);
    const d_f64: u64 = @bitCast(d.globals.items[1].value.f64);
    try testing.expectEqual(s_f64, d_f64);
}

test "roundtrip preserves v128 bits" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const v = [16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 255 };
    _ = try s.allocateGlobal(.{ .value = .{ .v128 = v }, .mutable = false });

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);

    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expectEqualSlices(u8, &v, &d.globals.items[0].value.v128);
}

test "roundtrip preserves funcref global" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    _ = try s.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    _ = try s.allocateGlobal(.{ .value = .{ .funcref = null }, .mutable = false });
    _ = try s.allocateGlobal(.{ .value = .{ .funcref = 0 }, .mutable = false });

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);

    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expectEqual(@as(usize, 2), d.globals.items.len);
    try testing.expect(d.globals.items[0].value.eql(.{ .funcref = null }));
    try testing.expect(d.globals.items[1].value.eql(.{ .funcref = 0 }));
}

test "snapshot rejects externref global" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    _ = try s.allocateGlobal(.{ .value = .{ .externref = null }, .mutable = false });
    try testing.expectError(error.ExternRefNotSerializable, serializeStore(testing.allocator, &s));
}

test "snapshot rejects externref table" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    _ = try s.allocateTable(.{ .elem_type = .externref, .limits = .{ .min = 1, .max = null } });
    try testing.expectError(error.ExternRefNotSerializable, serializeStore(testing.allocator, &s));
}

test "deserialize rejects invalid magic" {
    const bytes = try emptySnapshot();
    defer testing.allocator.free(bytes);

    var corrupted: [magic.len]u8 = undefined;
    @memcpy(&corrupted, bytes[0..magic.len]);
    corrupted[0] = 'X';
    @memcpy(bytes[0..magic.len], &corrupted);

    try testing.expectError(error.InvalidMagic, deserializeStore(testing.allocator, bytes));
}

test "deserialize rejects unsupported version" {
    const bytes = try emptySnapshot();
    defer testing.allocator.free(bytes);

    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, format_version + 1, .little);
    @memcpy(bytes[magic.len .. magic.len + 4], &buf);

    try testing.expectError(error.UnsupportedVersion, deserializeStore(testing.allocator, bytes));

    // 旧 v5（typed references 以前）も拒否する。
    std.mem.writeInt(u32, &buf, 5, .little);
    @memcpy(bytes[magic.len .. magic.len + 4], &buf);
    try testing.expectError(error.UnsupportedVersion, deserializeStore(testing.allocator, bytes));
}

test "deserialize rejects truncation" {
    const bytes = try emptySnapshot();
    defer testing.allocator.free(bytes);

    // マジックのみ（version を読む前に切れる）。
    try testing.expectError(error.Truncated, deserializeStore(testing.allocator, bytes[0..magic.len]));
    // 末尾 1 バイト欠け（payload 全長に満たない）。
    try testing.expectError(error.Truncated, deserializeStore(testing.allocator, bytes[0 .. bytes.len - 1]));
}

test "deserialize rejects trailing data" {
    const bytes = try emptySnapshot();
    defer testing.allocator.free(bytes);

    var extra = std.ArrayList(u8).empty;
    defer extra.deinit(testing.allocator);
    try extra.appendSlice(testing.allocator, bytes);
    try extra.append(testing.allocator, 0);

    try testing.expectError(error.TrailingData, deserializeStore(testing.allocator, extra.items));
}

test "deserialize rejects trailing data inside payload" {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(testing.allocator);
    var w = Writer{ .alloc = testing.allocator, .list = &out };

    try w.bytes(magic);
    try w.int(u32, format_version);
    try w.int(u32, 0); // 空ヘッダ

    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(testing.allocator);
    var pw = Writer{ .alloc = testing.allocator, .list = &payload };
    // 空の store body（6 リストとも長さ 0）+ 余分な 1 バイト。
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.byte(0xEE);

    try w.int(u64, @intCast(payload.items.len));
    try w.bytes(payload.items);

    try testing.expectError(error.TrailingData, deserializeStore(testing.allocator, out.items));
}

test "readStoreBody rejects mid-payload truncation" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    // funcs_len = 1 だが func 本体が無い（payload 途中で切れている）。
    var r = Reader{ .bytes = &.{ 1, 0, 0, 0 } };
    try testing.expectError(error.Truncated, readStoreBody(testing.allocator, &r, &s));
}

test "readLimits rejects invalid bool" {
    // addr_type = 0（i32）+ min = 0（8 バイト）+ 不正な max 存在フラグ（2）。
    var r = Reader{ .bytes = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 2 } };
    try testing.expectError(error.InvalidBool, readLimits(&r));
}

test "unknown TLV section is skipped" {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(testing.allocator);
    var w = Writer{ .alloc = testing.allocator, .list = &out };

    try w.bytes(magic);
    try w.int(u32, format_version);

    var header = std.ArrayList(u8).empty;
    defer header.deinit(testing.allocator);
    var hw = Writer{ .alloc = testing.allocator, .list = &header };
    try writeSection(&hw, SECTION_ENGINE_VERSION, engine_version);
    try writeSection(&hw, 99, "unknown-payload");

    try w.int(u32, @intCast(header.items.len));
    try w.bytes(header.items);

    // 空の Store（6 リストとも長さ 0）。
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(testing.allocator);
    var pw = Writer{ .alloc = testing.allocator, .list = &payload };
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);
    try pw.int(u32, 0);

    try w.int(u64, @intCast(payload.items.len));
    try w.bytes(payload.items);

    var s = try deserializeStore(testing.allocator, out.items);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 0), s.funcs.items.len);
    try testing.expectEqual(@as(usize, 0), s.mems.items.len);
    try testing.expectEqual(@as(usize, 0), s.globals.items.len);
    try testing.expectEqual(@as(usize, 0), s.tables.items.len);
}

test "decodeValType rejects invalid tags" {
    const valid = [_]u8{ VT_I32, VT_I64, VT_F32, VT_F64, VT_FUNCREF, VT_EXTERNREF, VT_V128 };
    const expect = [_]ValType{ .i32, .i64, .f32, .f64, ValType.funcref, ValType.externref, .v128 };
    for (valid, expect) |b, t| {
        var r = Reader{ .bytes = &.{b} };
        try testing.expect(t.eql(try readValType(&r)));
    }
    var r7 = Reader{ .bytes = &.{ VT_REF, 0, 13 } };
    try testing.expectError(error.InvalidValType, readValType(&r7));
    var r8 = Reader{ .bytes = &.{VT_REF} };
    try testing.expectError(error.Truncated, readValType(&r8));
    var r255 = Reader{ .bytes = &.{255} };
    try testing.expectError(error.InvalidValType, readValType(&r255));
}

test "ValType snapshot roundtrip with typed references" {
    const types = [_]ValType{
        .i32,
        ValType.funcref,
        ValType.externref,
        .{ .ref = .{ .nullable = true, .heap_type = .any } },
        .{ .ref = .{ .nullable = false, .heap_type = .struct_ } },
        .{ .ref = .{ .nullable = false, .heap_type = .{ .type_idx = 42 } } },
        .{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 7 } } },
    };
    for (types) |t| {
        var list = std.ArrayList(u8).empty;
        defer list.deinit(testing.allocator);
        var w = Writer{ .alloc = testing.allocator, .list = &list };
        try writeValType(&w, t);
        var r = Reader{ .bytes = list.items };
        const back = try readValType(&r);
        try testing.expect(t.eql(back));
        try testing.expectEqual(@as(usize, 0), r.remaining());
    }
}

test "SubType snapshot roundtrip" {
    const ref_any = ValType{ .ref = .{ .nullable = true, .heap_type = .any } };
    const ref_idx = ValType{ .ref = .{ .nullable = false, .heap_type = .{ .type_idx = 5 } } };
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{ ref_any, .i32 }, .results = &.{ref_idx} } } },
        .{ .final = false, .supertypes = &.{0}, .composite = .{ .struct_ = .{ .fields = &.{
            .{ .storage = .i8, .mutable = true },
            .{ .storage = .i16, .mutable = false },
            .{ .storage = .{ .val = ref_idx }, .mutable = true },
        } } } },
        .{ .composite = .{ .array = .{ .field = .{ .storage = .i16, .mutable = true } } } },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (types) |t| {
        var list = std.ArrayList(u8).empty;
        defer list.deinit(testing.allocator);
        var w = Writer{ .alloc = testing.allocator, .list = &list };
        try writeSubType(&w, t);
        var r = Reader{ .bytes = list.items };
        const back = try readSubTypeOwned(arena.allocator(), &r);
        try testing.expect(t.eql(back));
        try testing.expectEqual(@as(usize, 0), r.remaining());
    }
}

test "roundtrip store preserves typed references" {
    var s = Store.init(testing.allocator);
    defer s.deinit();

    const ref_idx = ValType{ .ref = .{ .nullable = false, .heap_type = .{ .type_idx = 4 } } };
    const ref_any = ValType{ .ref = .{ .nullable = true, .heap_type = .any } };
    const ft = module.FuncType{ .params = &.{ ref_idx, ValType.funcref, ref_any }, .results = &.{ref_idx} };
    _ = try s.allocateFunc(.{ .type = ft, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    const elem_type = ValType{ .ref = .{ .nullable = false, .heap_type = .func } };
    _ = try s.allocateTable(.{ .elem_type = elem_type, .limits = .{ .min = 1, .max = null } });

    const bytes = try serializeStore(testing.allocator, &s);
    defer testing.allocator.free(bytes);
    var d = try deserializeStore(testing.allocator, bytes);
    defer d.deinit();

    try testing.expect(s.funcs.items[0].type.eql(d.funcs.items[0].type));
    try testing.expect(d.tables.items[0].type.elem_type.eql(elem_type));
}

test "module body roundtrip preserves rec groups and typed references" {
    const ref_idx = ValType{ .ref = .{ .nullable = true, .heap_type = .{ .type_idx = 1 } } };
    const types = [_]module.SubType{
        .{ .composite = .{ .func = .{ .params = &.{ref_idx}, .results = &.{} } } },
        .{
            .final = false,
            .supertypes = &.{0},
            .composite = .{ .struct_ = .{ .fields = &.{.{ .storage = .{ .val = ref_idx }, .mutable = false }} } },
        },
        .{ .composite = .{ .array = .{ .field = .{ .storage = .i8, .mutable = true } } } },
    };
    const rec_groups = [_]module.RecGroup{
        .{ .start = 0, .count = 1 },
        .{ .start = 1, .count = 2 },
    };
    const m = Module{
        .types = &types,
        .rec_groups = &rec_groups,
        .imports = &.{},
        .funcs = &.{},
        .tables = &.{},
        .mems = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .bodies = &.{},
        .elems = &.{},
        .data = &.{},
        .data_count = null,
    };

    var list = std.ArrayList(u8).empty;
    defer list.deinit(testing.allocator);
    var w = Writer{ .alloc = testing.allocator, .list = &list };
    try writeModuleBody(&w, &m);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var r = Reader{ .bytes = list.items };
    const back = try readModuleBody(arena.allocator(), &r);

    try testing.expectEqual(@as(usize, 3), back.types.len);
    for (types, back.types) |a, b| try testing.expect(a.eql(b));
    try testing.expectEqual(@as(usize, 2), back.rec_groups.len);
    try testing.expectEqual(rec_groups[0], back.rec_groups[0]);
    try testing.expectEqual(rec_groups[1], back.rec_groups[1]);
    try testing.expectEqual(@as(usize, 0), r.remaining());
}

test "readValue rejects invalid tag" {
    var r = Reader{ .bytes = &.{7} };
    try testing.expectError(error.InvalidValType, readValue(&r));
}

test "readValue rejects externref tag" {
    var r = Reader{ .bytes = &.{@intFromEnum(ValueTag.externref)} };
    try testing.expectError(error.InvalidValType, readValue(&r));
}

test "readFunc rejects invalid code tag" {
    // 空の func type（params_len=0, results_len=0）+ 不正な code タグ。
    var r = Reader{ .bytes = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 2 } };
    try testing.expectError(error.InvalidCodeTag, readFunc(testing.allocator, &r));
}

/// テスト用に「func×2（wasm 1 + host 1）・mem・global・table」を持つ Store と、
/// それらを参照する Module + Instance を組み立てる。
/// Module のスライスはアリーナ、Instance の配列は `alloc` が所有する。
fn buildStoreAndLoaded(alloc: std.mem.Allocator) !struct { store: Store, loaded: Loaded } {
    var s = Store.init(alloc);
    errdefer s.deinit();

    _ = try s.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{.i32} }, .code = .{ .wasm = .{ .module = 0, .func = 0 } } });
    _ = try s.allocateFunc(.{ .type = .{ .params = &.{}, .results = &.{} }, .code = .{ .host = 0 } });
    _ = try s.allocateMem(.{ .limits = .{ .min = 1, .max = null } });
    _ = try s.allocateGlobal(.{ .value = .{ .i32 = 42 }, .mutable = true });
    _ = try s.allocateTable(.{ .elem_type = .funcref, .limits = .{ .min = 1, .max = null } });
    _ = try s.allocateData("hello", false);
    _ = try s.allocateElem(&.{0}, false);

    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    const types = try a.alloc(module.SubType, 1);
    types[0] = .{ .composite = .{ .func = .{ .params = &.{}, .results = &.{.i32} } } };
    const funcs = try a.alloc(u32, 1);
    funcs[0] = 0;
    const tables = try a.alloc(module.TableType, 1);
    tables[0] = .{ .elem_type = .funcref, .limits = .{ .min = 1, .max = null } };
    const mems = try a.alloc(module.MemType, 1);
    mems[0] = .{ .limits = .{ .min = 1, .max = null } };
    const globals = try a.alloc(module.Global, 1);
    globals[0] = .{ .type = .{ .val_type = .i32, .mutable = true }, .init = &.{} };
    const exports = try a.alloc(module.Export, 4);
    exports[0] = .{ .name = "f", .desc = .{ .func = 0 } };
    exports[1] = .{ .name = "t", .desc = .{ .table = 0 } };
    exports[2] = .{ .name = "m", .desc = .{ .mem = 0 } };
    exports[3] = .{ .name = "g", .desc = .{ .global = 0 } };
    const bodies = try a.alloc(module.FunctionBody, 1);
    bodies[0] = .{ .locals = &.{}, .code = &.{0x0B} };
    const elems = try a.alloc(module.Elem, 1);
    elems[0] = .{ .mode = .passive, .table_idx = 0, .offset = &.{}, .init = .{ .funcs = &.{0} } };
    const data = try a.alloc(module.Data, 1);
    data[0] = .{ .mode = .passive, .mem_idx = 0, .offset = &.{}, .bytes = "hello" };

    const m = Module{
        .types = types,
        .imports = &.{},
        .funcs = funcs,
        .tables = tables,
        .mems = mems,
        .globals = globals,
        .exports = exports,
        .start = null,
        .bodies = bodies,
        .elems = elems,
        .data = data,
        .data_count = 1,
    };

    const ifuncs = try alloc.alloc(u32, 1);
    ifuncs[0] = 0;
    const imems = try alloc.alloc(u32, 1);
    imems[0] = 0;
    const iglobals = try alloc.alloc(u32, 1);
    iglobals[0] = 0;
    const itables = try alloc.alloc(u32, 1);
    itables[0] = 0;
    const idata = try alloc.alloc(u32, 1);
    idata[0] = 0;
    const ielems = try alloc.alloc(u32, 1);
    ielems[0] = 0;
    const iexports = try alloc.alloc(instance.ExportInst, 4);
    iexports[0] = .{ .name = "f", .value = .{ .func = 0 } };
    iexports[1] = .{ .name = "t", .value = .{ .table = 0 } };
    iexports[2] = .{ .name = "m", .value = .{ .mem = 0 } };
    iexports[3] = .{ .name = "g", .value = .{ .global = 0 } };

    const inst = Instance{
        .funcs = ifuncs,
        .mems = imems,
        .globals = iglobals,
        .tables = itables,
        .data = idata,
        .elems = ielems,
        .exports = iexports,
        .start = null,
    };

    return .{ .store = s, .loaded = .{ .arena = arena, .module = m, .instance = inst } };
}

test "roundtrip engine snapshot" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var wctx = wasi.WasiCtx.init(alloc, &.{ "prog", "arg1" }, &.{"KEY=VAL"});
    defer wctx.deinit();
    try wctx.stdout.appendSlice(alloc, "out\n");
    try wctx.stderr.appendSlice(alloc, "err\n");
    wctx.exit_code = 7;
    wctx.prng.s = .{ 1, 2, 3, 4 };

    const loaded = [_]Loaded{sample.loaded};
    const bytes = try serializeEngine(alloc, &sample.store, &loaded, &wctx);
    defer alloc.free(bytes);

    var d = try deserializeEngine(alloc, bytes);
    defer d.deinit();

    // Store。
    try testing.expectEqual(@as(usize, 2), d.store.funcs.items.len);
    try testing.expectEqual(sample.store.funcs.items[0].code, d.store.funcs.items[0].code);
    try testing.expectEqual(sample.store.funcs.items[1].code, d.store.funcs.items[1].code);
    try testing.expect(sample.store.funcs.items[0].type.eql(d.store.funcs.items[0].type));
    try testing.expectEqual(@as(usize, 1), d.store.mems.items.len);
    try testing.expectEqualSlices(u8, sample.store.mems.items[0].data, d.store.mems.items[0].data);
    try testing.expectEqual(@as(usize, 1), d.store.globals.items.len);
    try testing.expect(sample.store.globals.items[0].value.eql(d.store.globals.items[0].value));
    try testing.expectEqual(@as(usize, 1), d.store.tables.items.len);
    try testing.expectEqual(@as(usize, 1), d.store.datas.items.len);
    try testing.expectEqualSlices(u8, "hello", d.store.datas.items[0].bytes);
    try testing.expectEqual(false, d.store.datas.items[0].dropped);
    try testing.expectEqual(@as(usize, 1), d.store.elems.items.len);
    try testing.expectEqualSlices(u32, &.{0}, d.store.elems.items[0].funcs);
    try testing.expectEqual(false, d.store.elems.items[0].dropped);

    // loaded。
    try testing.expectEqual(@as(usize, 1), d.loaded.items.len);
    const m = &d.loaded.items[0].module;
    const inst = &d.loaded.items[0].instance;
    try testing.expectEqual(@as(usize, 1), m.types.len);
    try testing.expect(sample.loaded.module.types[0].eql(m.types[0]));
    try testing.expectEqualSlices(u32, sample.loaded.module.funcs, m.funcs);
    try testing.expectEqual(@as(usize, 1), m.tables.len);
    try testing.expectEqual(@as(usize, 1), m.mems.len);
    try testing.expectEqual(@as(usize, 1), m.globals.len);
    try testing.expectEqual(@as(usize, 4), m.exports.len);
    try testing.expectEqualStrings("f", m.exports[0].name);
    try testing.expectEqual(@as(usize, 1), m.bodies.len);
    try testing.expectEqual(@as(usize, 1), inst.funcs.len);
    try testing.expectEqual(@as(u32, 0), inst.funcs[0]);
    try testing.expectEqual(@as(usize, 1), inst.mems.len);
    try testing.expectEqual(@as(usize, 1), inst.globals.len);
    try testing.expectEqual(@as(usize, 1), inst.tables.len);
    try testing.expectEqual(@as(usize, 1), m.elems.len);
    try testing.expectEqual(module.SegMode.passive, m.elems[0].mode);
    try testing.expectEqualSlices(u32, &.{0}, m.elems[0].init.funcs);
    try testing.expectEqual(@as(usize, 1), m.data.len);
    try testing.expectEqual(module.SegMode.passive, m.data[0].mode);
    try testing.expectEqualSlices(u8, "hello", m.data[0].bytes);
    try testing.expectEqual(@as(?u32, 1), m.data_count);
    try testing.expectEqual(@as(usize, 1), inst.data.len);
    try testing.expectEqual(@as(u32, 0), inst.data[0]);
    try testing.expectEqual(@as(usize, 1), inst.elems.len);
    try testing.expectEqual(@as(u32, 0), inst.elems[0]);
    try testing.expectEqual(@as(usize, 4), inst.exports.len);
    try testing.expectEqualStrings("g", inst.exports[3].name);
    try testing.expectEqual(@as(?u32, null), inst.start);

    // WasiCtx。
    try testing.expectEqual(@as(usize, 2), d.args.len);
    try testing.expectEqualStrings("prog", d.args[0]);
    try testing.expectEqualStrings("arg1", d.args[1]);
    try testing.expectEqualStrings("KEY=VAL", d.environ[0]);
    try testing.expectEqualStrings("out\n", d.stdout);
    try testing.expectEqualStrings("err\n", d.stderr);
    try testing.expectEqual(@as(?u32, 7), d.exit_code);
    try testing.expectEqual(@as([4]u64, .{ 1, 2, 3, 4 }), d.prng_s);
}

test "validateEngine rejects out-of-range code references" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    const loaded = [_]Loaded{sample.loaded};
    try validateEngine(&sample.store, &loaded);

    sample.store.funcs.items[0].code = .{ .wasm = .{ .module = 1, .func = 0 } };
    try testing.expectError(error.InvalidModuleIndex, validateEngine(&sample.store, &loaded));

    sample.store.funcs.items[0].code = .{ .wasm = .{ .module = 0, .func = 1 } };
    try testing.expectError(error.InvalidFunctionIndex, validateEngine(&sample.store, &loaded));
    sample.store.funcs.items[0].code = .{ .wasm = .{ .module = 0, .func = 0 } };

    sample.store.funcs.items[1].code = .{ .host = std.math.maxInt(u32) };
    try testing.expectError(error.InvalidHostIndex, validateEngine(&sample.store, &loaded));
}

test "validateEngine rejects invalid addresses and counts" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};

    // start のアドレスが範囲外。
    loaded[0].instance.start = std.math.maxInt(u32);
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
    loaded[0].instance.start = null;

    // マッピング配列長の不一致（funcs を空に）。
    const orig_funcs = loaded[0].instance.funcs;
    loaded[0].instance.funcs = &.{};
    try testing.expectError(error.InvalidMappingLength, validateEngine(&sample.store, &loaded));
    loaded[0].instance.funcs = orig_funcs;

    // 定義関数の型インデックスが範囲外。
    loaded[0].module.funcs = &[_]u32{1};
    try testing.expectError(error.InvalidTypeIndex, validateEngine(&sample.store, &loaded));
    loaded[0].module.funcs = &[_]u32{0};

    // bodies と funcs の個数不一致。
    loaded[0].module.bodies = &.{};
    try testing.expectError(error.InvalidBodiesCount, validateEngine(&sample.store, &loaded));
}

test "validateEngine rejects out-of-range mapping values, table elements, and memory invariants" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};

    // マッピング配列の値（Store アドレス）が範囲外。
    loaded[0].instance.funcs = &[_]u32{std.math.maxInt(u32)};
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
    loaded[0].instance.funcs = &[_]u32{0};

    loaded[0].instance.mems = &[_]u32{std.math.maxInt(u32)};
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
    loaded[0].instance.mems = &[_]u32{0};

    loaded[0].instance.globals = &[_]u32{std.math.maxInt(u32)};
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
    loaded[0].instance.globals = &[_]u32{0};

    loaded[0].instance.tables = &[_]u32{std.math.maxInt(u32)};
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
    loaded[0].instance.tables = &[_]u32{0};

    // テーブル要素の関数アドレスが範囲外。
    sample.store.tables.items[0].elements.funcs[0] = std.math.maxInt(u32);
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
    sample.store.tables.items[0].elements.funcs[0] = null;

    // メモリ不変条件の破れ（min と data.len の不一致）。
    sample.store.mems.items[0].type.limits.min = 2;
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
    sample.store.mems.items[0].type.limits.min = 1;

    // メモリ不変条件の破れ（min > max）。
    sample.store.mems.items[0].type.limits.max = 0;
    try testing.expectError(error.InvalidAddress, validateEngine(&sample.store, &loaded));
}

test "validateEngine accepts a grown memory" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    const loaded = [_]Loaded{sample.loaded};
    // memory.grow 後は data.len > min * PAGE_SIZE となる。これは合法。
    _ = try sample.store.growMem(0, 1);
    try validateEngine(&sample.store, &loaded);
}

test "validateEngine rejects non-function type index and invalid rec groups" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var loaded = [_]Loaded{sample.loaded};
    const orig_types = loaded[0].module.types;

    // 定義関数の型インデックスが struct 型を指す。
    const struct_types = [_]module.SubType{.{ .composite = .{ .struct_ = .{ .fields = &.{} } } }};
    loaded[0].module.types = &struct_types;
    try testing.expectError(error.InvalidTypeIndex, validateEngine(&sample.store, &loaded));
    loaded[0].module.types = orig_types;

    // 再帰グループの範囲が types.len を超える。
    const bad_start = [_]module.RecGroup{.{ .start = 1, .count = 1 }};
    loaded[0].module.rec_groups = &bad_start;
    try testing.expectError(error.InvalidTypeIndex, validateEngine(&sample.store, &loaded));

    const bad_count = [_]module.RecGroup{.{ .start = 0, .count = 2 }};
    loaded[0].module.rec_groups = &bad_count;
    try testing.expectError(error.InvalidTypeIndex, validateEngine(&sample.store, &loaded));
}

test "validateExtern rejects out-of-range addresses" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    try testing.expectError(error.InvalidAddress, validateExtern(&sample.store, .{ .func = std.math.maxInt(u32) }));
    try testing.expectError(error.InvalidAddress, validateExtern(&sample.store, .{ .mem = std.math.maxInt(u32) }));
    try testing.expectError(error.InvalidAddress, validateExtern(&sample.store, .{ .global = std.math.maxInt(u32) }));
    try testing.expectError(error.InvalidAddress, validateExtern(&sample.store, .{ .table = std.math.maxInt(u32) }));

    // 正常系。
    try validateExtern(&sample.store, .{ .func = 0 });
    try validateExtern(&sample.store, .{ .mem = 0 });
    try validateExtern(&sample.store, .{ .global = 0 });
    try validateExtern(&sample.store, .{ .table = 0 });
}

test "deserializeEngine rejects truncation" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var wctx = wasi.WasiCtx.init(alloc, &.{}, &.{});
    defer wctx.deinit();

    const loaded = [_]Loaded{sample.loaded};
    const bytes = try serializeEngine(alloc, &sample.store, &loaded, &wctx);
    defer alloc.free(bytes);

    // マジックのみ。
    try testing.expectError(error.Truncated, deserializeEngine(alloc, bytes[0..magic.len]));
    // payload 全長に満たない。
    try testing.expectError(error.Truncated, deserializeEngine(alloc, bytes[0 .. bytes.len - 1]));
}

test "deserializeEngine rejects trailing data" {
    const alloc = testing.allocator;
    var sample = try buildStoreAndLoaded(alloc);
    defer sample.loaded.instance.deinit(alloc);
    defer sample.loaded.arena.deinit();
    defer sample.store.deinit();

    var wctx = wasi.WasiCtx.init(alloc, &.{}, &.{});
    defer wctx.deinit();

    const loaded = [_]Loaded{sample.loaded};
    const bytes = try serializeEngine(alloc, &sample.store, &loaded, &wctx);
    defer alloc.free(bytes);

    var extra = std.ArrayList(u8).empty;
    defer extra.deinit(alloc);
    try extra.appendSlice(alloc, bytes);
    try extra.append(alloc, 0);

    try testing.expectError(error.TrailingData, deserializeEngine(alloc, extra.items));
}

fn emptySnapshot() ![]u8 {
    var es = Store.init(testing.allocator);
    defer es.deinit();
    return serializeStore(testing.allocator, &es);
}
